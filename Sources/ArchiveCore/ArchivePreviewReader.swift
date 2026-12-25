import Foundation

/// Lightweight, non-extracting archive reader shared with the Quick Look extension.
public enum ArchivePreviewReader {
    public enum PreviewError: LocalizedError, Sendable {
        case fileNotFound
        case passwordRequired
        case unsupportedOrMissingTool(String)

        public var errorDescription: String? {
            switch self {
            case .fileNotFound:
                return "Archive file could not be found."
            case .passwordRequired:
                return "This archive is encrypted."
            case .unsupportedOrMissingTool(let msg):
                return msg
            }
        }
    }

    public static func inspect(url: URL, password: String? = nil) throws -> ArchiveInspection {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw PreviewError.fileNotFound
        }

        let lower = url.lastPathComponent.lowercased()
        let savedPassword = password ?? KeychainPasswordStore.password(for: url)

        // 1. Fast native pure-Swift ZIP central directory parser (no subprocess needed).
        if lower.hasSuffix(".zip") {
            if let zipInspection = try? parseZipCentralDirectory(url: url) {
                return zipInspection
            }
        }

        // 2. Fast native pure-Swift RAR4 / RAR5 parser (works inside App Sandbox).
        if lower.hasSuffix(".rar") {
            if let rarInspection = try? parseRarHeaders(url: url) {
                return rarInspection
            }
        }

        // 3. .tar.zst / .tzst via tar --zstd -tvf (streams in memory, never writes extracted files).
        if lower.hasSuffix(".tar.zst") || lower.hasSuffix(".tzst") {
            if let tarInspection = try? inspectTarZst(url: url) {
                return tarInspection
            }
        }

        // 4. In-process libarchive (/usr/lib/libarchive.2.dylib) — works inside App Sandbox for 7z, tar, iso, etc.
        if !lower.hasSuffix(".tar.zst") && !lower.hasSuffix(".tzst"),
           let libarchiveInspection = inspectWithLibarchive(url: url, defaultFormatName: url.pathExtension.uppercased()) {
            return libarchiveInspection
        }

        // 5. lsar -json (handles encrypted headers, RAR5, 7z, tar.zst, etc.).
        if let lsarURL = findExecutable("lsar") {
            return try inspectWithLsar(lsarURL: lsarURL, archiveURL: url, password: savedPassword)
        }

        // 4. Fallbacks when lsar is not installed.
        if lower.hasSuffix(".zip"), let unzip = findExecutable("unzip") {
            return try inspectWithUnzip(unzipURL: unzip, archiveURL: url)
        }

        if lower.hasSuffix(".7z"), let sevenZip = findExecutable("7zz") ?? findExecutable("7z") {
            return try inspectWithSevenZip(sevenZipURL: sevenZip, archiveURL: url, password: savedPassword)
        }

        if lower.hasSuffix(".7z"), FileManager.default.isExecutableFile(atPath: "/usr/bin/bsdtar") {
            if let bsdtarInspection = try? inspectWithBsdtar(archiveURL: url, formatName: "7-Zip Archive") {
                return bsdtarInspection
            }
        }

        if lower.hasSuffix(".rar"), FileManager.default.isExecutableFile(atPath: "/usr/bin/bsdtar") {
            if let bsdtarInspection = try? inspectWithBsdtar(archiveURL: url, formatName: "RAR") {
                return bsdtarInspection
            }
        }

        throw PreviewError.unsupportedOrMissingTool(
            "Install unar (or open Archive.app → Settings → Tools → Download Engine) to preview this format."
        )
    }

    // MARK: - Pure Swift ZIP Central Directory Reader

    private static func parseZipCentralDirectory(url: URL) throws -> ArchiveInspection? {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        let fileSize = try handle.seekToEnd()
        guard fileSize >= 22 else { return nil }

        let tailSize = min(fileSize, 65_557)
        try handle.seek(toOffset: fileSize - tailSize)
        let tailData = handle.readData(ofLength: Int(tailSize))

        // Search backwards for End of Central Directory signature: PK\x05\x06 (0x06054b50)
        guard let eocdOffsetInTail = findEOCDOffset(in: tailData) else {
            return nil
        }

        var entryCount = UInt64(readUInt16LE(tailData, at: eocdOffsetInTail + 10))
        var cdSize = UInt64(readUInt32LE(tailData, at: eocdOffsetInTail + 12))
        var cdOffset = UInt64(readUInt32LE(tailData, at: eocdOffsetInTail + 16))

        // Check ZIP64 EOCD Locator (PK\x06\x07) 20 bytes before EOCD
        if (entryCount == 0xFFFF || cdSize == 0xFFFFFFFF || cdOffset == 0xFFFFFFFF),
           eocdOffsetInTail >= 20 {
            let locOffset = eocdOffsetInTail - 20
            if readUInt32LE(tailData, at: locOffset) == 0x07064b50 {
                let zip64EOCDOffset = readUInt64LE(tailData, at: locOffset + 8)
                if zip64EOCDOffset + 56 <= fileSize {
                    try handle.seek(toOffset: zip64EOCDOffset)
                    let z64 = handle.readData(ofLength: 56)
                    if z64.count == 56, readUInt32LE(z64, at: 0) == 0x06064b50 {
                        entryCount = readUInt64LE(z64, at: 32)
                        cdSize = readUInt64LE(z64, at: 40)
                        cdOffset = readUInt64LE(z64, at: 48)
                    }
                }
            }
        }

        guard cdOffset + cdSize <= fileSize, cdSize <= 64 * 1024 * 1024 else {
            return nil
        }

        try handle.seek(toOffset: cdOffset)
        let cdData = handle.readData(ofLength: Int(cdSize))
        guard cdData.count == Int(cdSize) else { return nil }

        var entries: [ArchiveEntry] = []
        entries.reserveCapacity(min(Int(entryCount), 10_000))
        var totalSize: Int64 = 0
        var anyEncrypted = false

        var cursor = 0
        while cursor + 46 <= cdData.count {
            guard readUInt32LE(cdData, at: cursor) == 0x02014b50 else { break }
            let flags = readUInt16LE(cdData, at: cursor + 8)
            let isEncrypted = (flags & 0x0001) != 0
            if isEncrypted { anyEncrypted = true }

            let rawUncompressed = readUInt32LE(cdData, at: cursor + 24)
            let nameLen = Int(readUInt16LE(cdData, at: cursor + 28))
            let extraLen = Int(readUInt16LE(cdData, at: cursor + 30))
            let commentLen = Int(readUInt16LE(cdData, at: cursor + 32))

            let nameStart = cursor + 46
            let nameEnd = nameStart + nameLen
            guard nameEnd + extraLen + commentLen <= cdData.count else { break }

            let nameData = cdData.subdata(in: nameStart..<nameEnd)
            let path = String(data: nameData, encoding: .utf8)
                ?? String(data: nameData, encoding: .macOSRoman)
                ?? ""

            var size = Int64(rawUncompressed)
            if rawUncompressed == 0xFFFFFFFF && extraLen >= 4 {
                let extraData = cdData.subdata(in: nameEnd..<(nameEnd + extraLen))
                if let z64Size = parseZip64UncompressedSize(extraData: extraData) {
                    size = Int64(clamping: z64Size)
                }
            }

            let isDir = path.hasSuffix("/")
            if !isDir {
                totalSize += size
            }
            if !path.isEmpty && !path.hasPrefix("__MACOSX/") {
                entries.append(ArchiveEntry(path: path, size: size, isDirectory: isDir, isEncrypted: isEncrypted))
            }

            cursor = nameEnd + extraLen + commentLen
        }

        return ArchiveInspection(
            formatName: "ZIP Archive",
            isEncrypted: anyEncrypted,
            entryCount: entries.count,
            totalUncompressedSize: totalSize,
            entries: entries
        )
    }

    private static func findEOCDOffset(in data: Data) -> Int? {
        guard data.count >= 22 else { return nil }
        for i in stride(from: data.count - 22, through: 0, by: -1) {
            if data[i] == 0x50 && data[i + 1] == 0x4b && data[i + 2] == 0x05 && data[i + 3] == 0x06 {
                let commentLen = Int(readUInt16LE(data, at: i + 20))
                if i + 22 + commentLen == data.count {
                    return i
                }
            }
        }
        return nil
    }

    private static func parseZip64UncompressedSize(extraData: Data) -> UInt64? {
        var idx = 0
        while idx + 4 <= extraData.count {
            let headerID = readUInt16LE(extraData, at: idx)
            let dataSize = Int(readUInt16LE(extraData, at: idx + 2))
            if headerID == 0x0001 && idx + 4 + dataSize <= extraData.count && dataSize >= 8 {
                return readUInt64LE(extraData, at: idx + 4)
            }
            idx += 4 + dataSize
        }
        return nil
    }

    private static func readUInt16LE(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private static func readUInt64LE(_ data: Data, at offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for shift in 0..<8 {
            value |= UInt64(data[offset + shift]) << (shift * 8)
        }
        return value
    }

    // MARK: - Pure Swift RAR4 & RAR5 Header Reader

    private static func parseRarHeaders(url: URL) throws -> ArchiveInspection? {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        let sig = handle.readData(ofLength: 8)
        let rar4Sig = Data([0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x00])
        let rar5Sig = Data([0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x01, 0x00])

        if sig.starts(with: rar5Sig) {
            try handle.seek(toOffset: 8)
            return parseRar5(handle: handle)
        } else if sig.starts(with: rar4Sig) {
            try handle.seek(toOffset: 7)
            return parseRar4(handle: handle)
        }
        return nil
    }

    private static func parseRar4(handle: FileHandle) -> ArchiveInspection? {
        var entries: [ArchiveEntry] = []
        var totalSize: Int64 = 0
        var anyEncrypted = false

        while true {
            let baseHeader = handle.readData(ofLength: 7)
            guard baseHeader.count == 7 else { break }

            let headerType = baseHeader[2]
            let flags = readUInt16LE(baseHeader, at: 3)
            let headerSize = Int(readUInt16LE(baseHeader, at: 5))
            guard headerSize >= 7 else { break }

            if headerType == 0x7B { break } // ENDARC

            // Archive header with encrypted headers flag (0x0080)
            if headerType == 0x73 && (flags & 0x0080) != 0 {
                return ArchiveInspection(
                    formatName: "RAR Archive",
                    isEncrypted: true,
                    entryCount: 0,
                    totalUncompressedSize: 0,
                    entries: []
                )
            }

            let remainingHeaderLen = headerSize - 7
            let restHeader = remainingHeaderLen > 0 ? handle.readData(ofLength: remainingHeaderLen) : Data()
            guard restHeader.count == remainingHeaderLen else { break }

            var addSize: UInt64 = 0
            if (flags & 0x8000) != 0 || headerType == 0x74 {
                if restHeader.count >= 4 {
                    addSize = UInt64(readUInt32LE(restHeader, at: 0))
                }
            }

            if headerType == 0x74 && restHeader.count >= 25 {
                let isEncrypted = (flags & 0x0004) != 0
                if isEncrypted { anyEncrypted = true }
                let isDir = (flags & 0x00E0) == 0x00E0

                var unpackedSize = UInt64(readUInt32LE(restHeader, at: 4))
                let nameSize = Int(readUInt16LE(restHeader, at: 19))
                var cursor = 25

                if (flags & 0x0100) != 0 && restHeader.count >= cursor + 8 {
                    let highPack = UInt64(readUInt32LE(restHeader, at: cursor))
                    let highUnp = UInt64(readUInt32LE(restHeader, at: cursor + 4))
                    addSize |= (highPack << 32)
                    unpackedSize |= (highUnp << 32)
                    cursor += 8
                }

                if cursor + nameSize <= restHeader.count {
                    let nameData = restHeader.subdata(in: cursor..<(cursor + nameSize))
                    let rawName: String
                    if (flags & 0x0200) != 0, let nullIdx = nameData.firstIndex(of: 0) {
                        let utf8Part = nameData.subdata(in: 0..<nullIdx)
                        rawName = String(data: utf8Part, encoding: .utf8)
                            ?? String(data: utf8Part, encoding: .macOSRoman) ?? ""
                    } else {
                        rawName = String(data: nameData, encoding: .utf8)
                            ?? String(data: nameData, encoding: .macOSRoman) ?? ""
                    }
                    let normalized = rawName.replacingOccurrences(of: "\\", with: "/")
                    let size = Int64(clamping: unpackedSize)
                    if !isDir { totalSize += size }
                    if !normalized.isEmpty {
                        entries.append(ArchiveEntry(path: normalized, size: size, isDirectory: isDir, isEncrypted: isEncrypted))
                    }
                }
            }

            if addSize > 0 {
                let current = (try? handle.offset()) ?? 0
                try? handle.seek(toOffset: current + addSize)
            }
        }

        guard !entries.isEmpty || anyEncrypted else { return nil }
        return ArchiveInspection(
            formatName: "RAR Archive",
            isEncrypted: anyEncrypted,
            entryCount: entries.count,
            totalUncompressedSize: totalSize,
            entries: entries
        )
    }

    private static func parseRar5(handle: FileHandle) -> ArchiveInspection? {
        var entries: [ArchiveEntry] = []
        var totalSize: Int64 = 0

        while true {
            let prefix = handle.readData(ofLength: 12)
            guard prefix.count >= 6 else { break }
            // 4 bytes CRC32, then vint headerSize
            var idx = 4
            guard let (headerSize, nextIdx) = readVInt(prefix, at: idx) else { break }
            idx = nextIdx
            guard headerSize > 0, headerSize < 16 * 1024 * 1024 else { break }

            let alreadyReadBody = prefix.count - idx
            let needed = Int(headerSize) - alreadyReadBody
            var headerBody = prefix.subdata(in: idx..<prefix.count)
            if needed > 0 {
                let more = handle.readData(ofLength: needed)
                guard more.count == needed else { break }
                headerBody.append(more)
            } else if needed < 0 {
                let current = (try? handle.offset()) ?? 0
                try? handle.seek(toOffset: current - UInt64(-needed))
                headerBody = Data(headerBody.prefix(Int(headerSize)))
            }

            var c = 0
            guard let (headerType, c1) = readVInt(headerBody, at: c) else { break }
            c = c1
            guard let (headerFlags, c2) = readVInt(headerBody, at: c) else { break }
            c = c2

            if headerType == 5 { break } // ENDARC
            if headerType == 4 { // ENCRYPT
                return ArchiveInspection(
                    formatName: "RAR5 Archive",
                    isEncrypted: true,
                    entryCount: 0,
                    totalUncompressedSize: 0,
                    entries: []
                )
            }

            var dataSize: UInt64 = 0
            if (headerFlags & 0x0001) != 0 {
                guard let (_, c3) = readVInt(headerBody, at: c) else { break }
                c = c3
            }
            if (headerFlags & 0x0002) != 0 {
                guard let (ds, c4) = readVInt(headerBody, at: c) else { break }
                dataSize = ds
                c = c4
            }

            if headerType == 2 { // FILE
                guard let (fileFlags, f1) = readVInt(headerBody, at: c),
                      let (unpackedSize, f2) = readVInt(headerBody, at: f1),
                      let (_, f3) = readVInt(headerBody, at: f2) else { break } // attributes
                c = f3
                if (fileFlags & 0x0002) != 0 { c += 4 } // mtime
                if (fileFlags & 0x0004) != 0 { c += 4 } // crc32
                guard let (_, f4) = readVInt(headerBody, at: c), // compression
                      let (_, f5) = readVInt(headerBody, at: f4), // hostOS
                      let (nameLen, f6) = readVInt(headerBody, at: f5) else { break }
                c = f6

                let len = Int(nameLen)
                if c + len <= headerBody.count {
                    let nameData = headerBody.subdata(in: c..<(c + len))
                    let path = (String(data: nameData, encoding: .utf8) ?? "")
                        .replacingOccurrences(of: "\\", with: "/")
                    let isDir = (fileFlags & 0x0001) != 0
                    let size = Int64(clamping: unpackedSize)
                    if !isDir { totalSize += size }
                    if !path.isEmpty {
                        entries.append(ArchiveEntry(path: path, size: size, isDirectory: isDir, isEncrypted: false))
                    }
                }
            }

            if dataSize > 0 {
                let current = (try? handle.offset()) ?? 0
                try? handle.seek(toOffset: current + dataSize)
            }
        }

        guard !entries.isEmpty else { return nil }
        return ArchiveInspection(
            formatName: "RAR5 Archive",
            isEncrypted: false,
            entryCount: entries.count,
            totalUncompressedSize: totalSize,
            entries: entries
        )
    }

    private static func readVInt(_ data: Data, at offset: Int) -> (UInt64, Int)? {
        var result: UInt64 = 0
        var shift = 0
        var idx = offset
        while idx < data.count && shift < 64 {
            let byte = data[idx]
            idx += 1
            result |= UInt64(byte & 0x7F) << shift
            if (byte & 0x80) == 0 {
                return (result, idx)
            }
            shift += 7
        }
        return nil
    }

    // MARK: - In-Process libarchive Reader

    private static func inspectWithLibarchive(url: URL, defaultFormatName: String) -> ArchiveInspection? {
        guard let handle = dlopen("/usr/lib/libarchive.2.dylib", RTLD_LAZY) else { return nil }

        typealias NewFn = @convention(c) () -> OpaquePointer?
        typealias SupportFn = @convention(c) (OpaquePointer?) -> Int32
        typealias OpenFileFn = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?, Int) -> Int32
        typealias NextHeaderFn = @convention(c) (OpaquePointer?, UnsafeMutablePointer<OpaquePointer?>?) -> Int32
        typealias FreeFn = @convention(c) (OpaquePointer?) -> Int32
        typealias EntryPathnameFn = @convention(c) (OpaquePointer?) -> UnsafePointer<CChar>?
        typealias EntrySizeFn = @convention(c) (OpaquePointer?) -> Int64
        typealias EntryFiletypeFn = @convention(c) (OpaquePointer?) -> UInt16
        typealias EntryIsEncryptedFn = @convention(c) (OpaquePointer?) -> Int32
        typealias FormatNameFn = @convention(c) (OpaquePointer?) -> UnsafePointer<CChar>?

        guard let pNew = dlsym(handle, "archive_read_new"),
              let pFilterAll = dlsym(handle, "archive_read_support_filter_all"),
              let pFormatAll = dlsym(handle, "archive_read_support_format_all"),
              let pOpen = dlsym(handle, "archive_read_open_filename"),
              let pNext = dlsym(handle, "archive_read_next_header"),
              let pFree = dlsym(handle, "archive_read_free"),
              let pPathname = dlsym(handle, "archive_entry_pathname"),
              let pSize = dlsym(handle, "archive_entry_size"),
              let pFiletype = dlsym(handle, "archive_entry_filetype") else {
            return nil
        }

        let archiveNew = unsafeBitCast(pNew, to: NewFn.self)
        let supportFilterAll = unsafeBitCast(pFilterAll, to: SupportFn.self)
        let supportFormatAll = unsafeBitCast(pFormatAll, to: SupportFn.self)
        let openFilename = unsafeBitCast(pOpen, to: OpenFileFn.self)
        let nextHeader = unsafeBitCast(pNext, to: NextHeaderFn.self)
        let archiveFree = unsafeBitCast(pFree, to: FreeFn.self)
        let entryPathname = unsafeBitCast(pPathname, to: EntryPathnameFn.self)
        let entrySize = unsafeBitCast(pSize, to: EntrySizeFn.self)
        let entryFiletype = unsafeBitCast(pFiletype, to: EntryFiletypeFn.self)
        let entryIsEncrypted = dlsym(handle, "archive_entry_is_encrypted").map {
            unsafeBitCast($0, to: EntryIsEncryptedFn.self)
        }
        let formatNameFn = dlsym(handle, "archive_format_name").map {
            unsafeBitCast($0, to: FormatNameFn.self)
        }

        guard let archive = archiveNew() else { return nil }
        defer { _ = archiveFree(archive) }

        _ = supportFilterAll(archive)
        _ = supportFormatAll(archive)

        guard openFilename(archive, url.path, 65536) == 0 else { return nil }

        var entries: [ArchiveEntry] = []
        var totalSize: Int64 = 0
        var anyEncrypted = false
        var detectedFormat = defaultFormatName
        var entryPtr: OpaquePointer?

        while nextHeader(archive, &entryPtr) == 0 {
            guard let entry = entryPtr, let cPath = entryPathname(entry) else { continue }
            if let fn = formatNameFn, let cFmt = fn(archive) {
                let fmt = String(cString: cFmt)
                if !fmt.isEmpty { detectedFormat = fmt }
            }
            let path = String(cString: cPath)
            let isDir = (entryFiletype(entry) & 0o170000) == 0o040000
            let size = entrySize(entry)
            let isEnc = (entryIsEncrypted?(entry) ?? 0) != 0
            if isEnc { anyEncrypted = true }
            if !isDir && size > 0 { totalSize += size }
            if !path.isEmpty {
                entries.append(ArchiveEntry(path: path, size: size, isDirectory: isDir, isEncrypted: isEnc))
            }
        }

        guard !entries.isEmpty else { return nil }
        return ArchiveInspection(
            formatName: detectedFormat,
            isEncrypted: anyEncrypted,
            entryCount: entries.count,
            totalUncompressedSize: totalSize,
            entries: entries
        )
    }

    // MARK: - Subprocess Readers

    private static func inspectTarZst(url: URL) throws -> ArchiveInspection? {
        guard let tarURL = findExecutable("tar"), findExecutable("zstd") != nil else {
            return nil
        }
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin")
        let res = runSync(executable: tarURL, arguments: ["--zstd", "-tvf", url.path], environment: env)
        guard res.exitCode == 0 else { return nil }
        return parseTarVerboseListing(res.stdoutString, formatName: "TAR.ZST Archive")
    }

    private static func inspectWithBsdtar(archiveURL: URL, formatName: String) throws -> ArchiveInspection? {
        let bsdtar = URL(fileURLWithPath: "/usr/bin/bsdtar")
        let res = runSync(executable: bsdtar, arguments: ["-tvf", archiveURL.path])
        guard res.exitCode == 0 else { return nil }
        return parseTarVerboseListing(res.stdoutString, formatName: formatName)
    }

    private static func parseTarVerboseListing(_ output: String, formatName: String) -> ArchiveInspection {
        var entries: [ArchiveEntry] = []
        var totalSize: Int64 = 0

        for line in output.split(whereSeparator: \.isNewline) {
            let text = String(line)
            let isDir = text.hasPrefix("d")
            // Format: drwxr-xr-x  0 user group  12345 Dec 25 14:00 path/to/file
            let parts = text.split(separator: " ", maxSplits: 8, omittingEmptySubsequences: true)
            guard parts.count >= 9 else { continue }
            let size = Int64(parts[4])
            let path = String(parts[8])
            if let size, !isDir {
                totalSize += size
            }
            if !path.isEmpty {
                entries.append(ArchiveEntry(path: path, size: size, isDirectory: isDir, isEncrypted: false))
            }
        }

        return ArchiveInspection(
            formatName: formatName,
            isEncrypted: false,
            entryCount: entries.count,
            totalUncompressedSize: totalSize,
            entries: entries
        )
    }

    private static func inspectWithLsar(lsarURL: URL, archiveURL: URL, password: String?) throws -> ArchiveInspection {
        var args = ["-json"]
        if let password, !password.isEmpty {
            args.append(contentsOf: ["-password", password])
        } else {
            args.append(contentsOf: ["-password", ""])
        }
        args.append(archiveURL.path)

        let res = runSync(executable: lsarURL, arguments: args)
        let combined = (res.stdoutString + "\n" + res.stderrString).lowercased()

        if res.exitCode != 0 {
            if combined.contains("password") || combined.contains("encrypted") || combined.contains("passphrase") {
                throw PreviewError.passwordRequired
            }
            let msg = res.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
            throw PreviewError.unsupportedOrMissingTool(msg.isEmpty ? "Unable to inspect archive." : msg)
        }

        guard let data = res.stdoutString.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ArchiveInspection(
                formatName: archiveURL.pathExtension.uppercased(),
                isEncrypted: false,
                entryCount: 0,
                totalUncompressedSize: 0,
                entries: []
            )
        }

        let formatName = (json["lsarFormatName"] as? String) ?? archiveURL.pathExtension.uppercased()
        let rawContents = (json["lsarContents"] as? [[String: Any]]) ?? []

        var entries: [ArchiveEntry] = []
        entries.reserveCapacity(rawContents.count)
        var totalSize: Int64 = 0
        var anyEncrypted = false

        for item in rawContents {
            let path = (item["XADFileName"] as? String) ?? ""
            let size = (item["XADFileSize"] as? NSNumber)?.int64Value
            let isDir = (item["XADIsDirectory"] as? Bool) ?? false
            let isEnc = (item["XADIsEncrypted"] as? Bool) ?? false
            if isEnc { anyEncrypted = true }
            if let size, !isDir { totalSize += size }
            if !path.isEmpty {
                entries.append(ArchiveEntry(path: path, size: size, isDirectory: isDir, isEncrypted: isEnc))
            }
        }

        return ArchiveInspection(
            formatName: formatName,
            isEncrypted: anyEncrypted,
            entryCount: entries.count,
            totalUncompressedSize: totalSize,
            entries: entries
        )
    }

    private static func inspectWithUnzip(unzipURL: URL, archiveURL: URL) throws -> ArchiveInspection {
        let res = runSync(executable: unzipURL, arguments: ["-l", archiveURL.path])
        guard res.exitCode == 0 else {
            throw PreviewError.unsupportedOrMissingTool("Unable to list ZIP contents.")
        }
        return ArchiveInspection(formatName: "ZIP Archive", isEncrypted: false, entryCount: 0, totalUncompressedSize: 0, entries: [])
    }

    private static func inspectWithSevenZip(sevenZipURL: URL, archiveURL: URL, password: String?) throws -> ArchiveInspection {
        var args = ["l", "-slt"]
        if let password, !password.isEmpty {
            args.append("-p\(password)")
        } else {
            args.append("-p")
        }
        args.append(archiveURL.path)

        let res = runSync(executable: sevenZipURL, arguments: args)
        let combined = (res.stdoutString + "\n" + res.stderrString).lowercased()
        if res.exitCode != 0 {
            if combined.contains("password") || combined.contains("encrypted") || combined.contains("wrong password") {
                throw PreviewError.passwordRequired
            }
            throw PreviewError.unsupportedOrMissingTool("Unable to inspect 7Z archive.")
        }

        var entries: [ArchiveEntry] = []
        var totalSize: Int64 = 0
        var anyEncrypted = false

        var currentPath: String?
        var currentSize: Int64?
        var currentIsDir = false
        var currentEncrypted = false

        func flushEntry() {
            if let path = currentPath, !path.isEmpty {
                if !currentIsDir, let s = currentSize { totalSize += s }
                if currentEncrypted { anyEncrypted = true }
                entries.append(ArchiveEntry(path: path, size: currentSize, isDirectory: currentIsDir, isEncrypted: currentEncrypted))
            }
            currentPath = nil
            currentSize = nil
            currentIsDir = false
            currentEncrypted = false
        }

        for rawLine in res.stdoutString.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            if line.hasPrefix("Path = ") {
                flushEntry()
                currentPath = String(line.dropFirst(7))
            } else if line.hasPrefix("Size = ") {
                currentSize = Int64(line.dropFirst(7))
            } else if line.hasPrefix("Folder = ") {
                currentIsDir = line.dropFirst(9) == "+"
            } else if line.hasPrefix("Encrypted = ") {
                currentEncrypted = line.dropFirst(12) == "+"
            }
        }
        flushEntry()

        // First Path = ... in 7z -slt is the archive itself; drop it if it matches the filename.
        if let first = entries.first, first.path == archiveURL.path || first.path == archiveURL.lastPathComponent {
            entries.removeFirst()
        }

        return ArchiveInspection(
            formatName: "7-Zip Archive",
            isEncrypted: anyEncrypted,
            entryCount: entries.count,
            totalUncompressedSize: totalSize,
            entries: entries
        )
    }

    // MARK: - Tool Discovery & Process Runner

    private static func findExecutable(_ name: String) -> URL? {
        var dirs: [String] = []
        let appHelpers = "/Applications/Archive.app/Contents/Helpers"
        dirs.append(appHelpers)
        if let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            dirs.append(appSupport.appendingPathComponent("Archive/bin").path)
        }
        dirs.append(contentsOf: ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"])

        let fm = FileManager.default
        for dir in dirs {
            let path = "\(dir)/\(name)"
            if fm.isExecutableFile(atPath: path) {
                return URL(fileURLWithPath: path)
            }
        }
        return nil
    }

    private struct SyncResult {
        let exitCode: Int32
        let stdoutString: String
        let stderrString: String
    }

    private static func runSync(
        executable: URL,
        arguments: [String],
        environment: [String: String]? = nil
    ) -> SyncResult {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        if let environment {
            process.environment = environment
        }
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.standardInput = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return SyncResult(exitCode: -1, stdoutString: "", stderrString: error.localizedDescription)
        }

        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        return SyncResult(
            exitCode: process.terminationStatus,
            stdoutString: String(data: outData, encoding: .utf8) ?? "",
            stderrString: String(data: errData, encoding: .utf8) ?? ""
        )
    }
}
