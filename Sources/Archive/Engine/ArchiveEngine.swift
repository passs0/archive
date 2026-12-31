import ArchiveCore
import Foundation

public enum ArchiveError: LocalizedError, Sendable, Equatable {
    case toolMissing(String)
    case invalidInput(String)
    case passwordRequired
    case wrongPassword
    case unsupportedPasswordFormat(CompressionFormat)
    case commandFailed(tool: String, code: Int32, details: String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .toolMissing(let message):
            return message
        case .invalidInput(let message):
            return message
        case .passwordRequired:
            return "This archive is encrypted and requires a password."
        case .wrongPassword:
            return "The password provided is incorrect."
        case .unsupportedPasswordFormat(let format):
            return "\(format.rawValue) does not support password encryption. Use ZIP, 7Z, or DMG."
        case .commandFailed(let tool, let code, let details):
            let trimmed = details.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return "\(tool) exited with status \(code)."
            }
            return "\(tool) failed (\(code)): \(trimmed)"
        case .cancelled:
            return "Operation was cancelled."
        }
    }
}

public struct ProcessOutput: Sendable {
    public let exitCode: Int32
    public let stdout: Data
    public let stderr: Data

    public var stdoutString: String {
        String(data: stdout, encoding: .utf8) ?? ""
    }

    public var stderrString: String {
        String(data: stderr, encoding: .utf8) ?? ""
    }
}

public actor ArchiveEngine {
    public let tools: ToolInventory

    public init(tools: ToolInventory = ToolLocator.discover()) {
        self.tools = tools
    }

    // MARK: - Inspection

    public func inspect(archiveURL: URL, password: String? = nil) async throws -> ArchiveInspection {
        guard FileManager.default.fileExists(atPath: archiveURL.path) else {
            throw ArchiveError.invalidInput("File not found: \(archiveURL.lastPathComponent)")
        }

        if let lsar = tools.lsar {
            do {
                return try await inspectWithLsar(lsar: lsar, archiveURL: archiveURL, password: password)
            } catch ArchiveError.commandFailed(let tool, let code, let details) {
                if archiveURL.pathExtension.lowercased() == "exe",
                   details.lowercased().contains("recognize") || details.lowercased().contains("unsupported"),
                   let inno = tools.innoextract {
                    return try await inspectWithInnoextract(innoextract: inno, archiveURL: archiveURL)
                }
                throw ArchiveError.commandFailed(tool: tool, code: code, details: details)
            }
        }

        if archiveURL.pathExtension.lowercased() == "zip", let unzip = tools.unzip {
            return try await inspectWithUnzip(unzip: unzip, archiveURL: archiveURL)
        }

        throw ArchiveError.toolMissing("lsar is not installed. Install with: brew install unar")
    }

    private func inspectWithLsar(lsar: URL, archiveURL: URL, password: String?) async throws -> ArchiveInspection {
        var args = ["-json"]
        if let password, !password.isEmpty {
            args.append(contentsOf: ["-password", password])
        }
        args.append(archiveURL.path)

        let result = try await runProcess(executable: lsar, arguments: args)
        let combined = (result.stdoutString + "\n" + result.stderrString).lowercased()

        if result.exitCode != 0 {
            if isPasswordError(combined) {
                throw (password?.isEmpty == false) ? ArchiveError.wrongPassword : ArchiveError.passwordRequired
            }
            throw ArchiveError.commandFailed(
                tool: "lsar",
                code: result.exitCode,
                details: result.stderrString.isEmpty ? result.stdoutString : result.stderrString
            )
        }

        guard let json = try? JSONSerialization.jsonObject(with: result.stdout) as? [String: Any] else {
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
            if let size, !isDir {
                totalSize += size
            }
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

    private func inspectWithUnzip(unzip: URL, archiveURL: URL) async throws -> ArchiveInspection {
        let result = try await runProcess(executable: unzip, arguments: ["-l", archiveURL.path])
        guard result.exitCode == 0 else {
            throw ArchiveError.commandFailed(tool: "unzip", code: result.exitCode, details: result.stderrString)
        }
        return ArchiveInspection(
            formatName: "Zip",
            isEncrypted: false,
            entryCount: 0,
            totalUncompressedSize: 0,
            entries: []
        )
    }

    private func inspectWithInnoextract(innoextract: URL, archiveURL: URL) async throws -> ArchiveInspection {
        let result = try await runProcess(
            executable: innoextract,
            arguments: ["--list", "--quiet", archiveURL.path]
        )
        guard result.exitCode == 0 else {
            throw ArchiveError.commandFailed(tool: "innoextract", code: result.exitCode, details: result.stderrString)
        }
        let lines = result.stdoutString
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let entries = lines.map { ArchiveEntry(path: $0, size: nil, isDirectory: false, isEncrypted: false) }
        return ArchiveInspection(
            formatName: "Inno Setup Installer",
            isEncrypted: false,
            entryCount: entries.count,
            totalUncompressedSize: 0,
            entries: entries
        )
    }

    // MARK: - Decompression

    /// Extracts next to the archive (or into `destinationDirectory`) the way Archive Utility does:
    /// one top-level item is extracted as-is, several go into a folder named after the archive,
    /// and name collisions get a numeric suffix ("name 2"). Returns the item to reveal.
    public func decompress(
        archiveURL: URL,
        destinationDirectory: URL? = nil,
        password: String? = nil,
        options: DecompressOptions = DecompressOptions(),
        expectedEntryCount: Int = 0,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> URL {
        let fm = FileManager.default
        guard fm.fileExists(atPath: archiveURL.path) else {
            throw ArchiveError.invalidInput("Archive not found: \(archiveURL.lastPathComponent)")
        }

        let targetDir = destinationDirectory ?? archiveURL.deletingLastPathComponent()
        try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)

        if let selected = options.selectedEntryPaths, !selected.isEmpty {
            return try await extract(
                archiveURL: archiveURL, targetDir: targetDir, staged: false, password: password,
                options: options, expectedEntryCount: expectedEntryCount, onProgress: onProgress
            )
        }

        let staging = targetDir.appendingPathComponent(".Archive-\(UUID().uuidString)")
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { ArchiveFileSystem.removeItemEnsuringWritable(at: staging) }

        _ = try await extract(
            archiveURL: archiveURL, targetDir: staging, staged: true, password: password,
            options: options, expectedEntryCount: expectedEntryCount, onProgress: onProgress
        )
        ArchiveFileSystem.ensureDirectoriesWritable(under: staging)
        return try place(
            stagedItemsIn: staging,
            into: targetDir,
            baseName: ArchiveFileDetector.strippedArchiveName(for: archiveURL),
            options: options
        )
    }

    private func place(
        stagedItemsIn staging: URL,
        into targetDir: URL,
        baseName: String,
        options: DecompressOptions
    ) throws -> URL {
        let fm = FileManager.default
        let macMetadata = staging.appendingPathComponent("__MACOSX")
        if fm.fileExists(atPath: macMetadata.path) {
            try? fm.removeItem(at: macMetadata)
        }
        let items = try fm.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil, options: [])
        guard !items.isEmpty else {
            throw ArchiveError.invalidInput("The archive is empty.")
        }

        var container = targetDir
        if items.count > 1 && options.createSubfolderWhenMultiple {
            guard let folder = try resolveDestination(
                targetDir.appendingPathComponent(baseName, isDirectory: true), policy: options.conflictPolicy
            ) else { return targetDir }
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            container = folder
        }

        var placed: [URL] = []
        for item in items {
            guard let dest = try resolveDestination(
                container.appendingPathComponent(item.lastPathComponent), policy: options.conflictPolicy
            ) else { continue }
            try fm.moveItem(at: item, to: dest)
            placed.append(dest)
        }
        return container != targetDir ? container : (placed.first ?? targetDir)
    }

    /// Applies the conflict policy; returns nil when the item should be skipped.
    private func resolveDestination(_ url: URL, policy: ConflictPolicy) throws -> URL? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return url }
        switch policy {
        case .skip:
            return nil
        case .overwrite:
            try fm.trashItem(at: url, resultingItemURL: nil)
            return url
        case .rename:
            let dir = url.deletingLastPathComponent()
            var isDir: ObjCBool = false
            fm.fileExists(atPath: url.path, isDirectory: &isDir)
            let ext = isDir.boolValue ? "" : url.pathExtension
            let stem = isDir.boolValue ? url.lastPathComponent : url.deletingPathExtension().lastPathComponent
            var counter = 2
            while true {
                let name = ext.isEmpty ? "\(stem) \(counter)" : "\(stem) \(counter).\(ext)"
                let candidate = dir.appendingPathComponent(name)
                if !fm.fileExists(atPath: candidate.path) { return candidate }
                counter += 1
            }
        }
    }

    private static let multiVolumeRegex = try? NSRegularExpression(pattern: #"\.part\d+\.rar$"#)

    private static let libarchiveSuffixes = [
        ".zip", ".7z", ".rar", ".tar", ".tar.gz", ".tgz", ".tar.bz2", ".tbz2", ".tbz",
        ".tar.xz", ".txz", ".tar.zst", ".tzst", ".tar.lzma", ".iso", ".cab", ".lha", ".lzh",
        ".xar", ".cpio", ".cpgz"
    ]

    /// Formats the system `bsdtar` (libarchive) reads reliably, excluding split volumes.
    private func libarchiveCanExtract(_ archiveURL: URL) -> Bool {
        let name = archiveURL.lastPathComponent.lowercased()
        guard Self.libarchiveSuffixes.contains(where: name.hasSuffix) else { return false }
        if let regex = Self.multiVolumeRegex,
           regex.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil {
            return false
        }
        let stem = archiveURL.deletingPathExtension()
        let fm = FileManager.default
        if name.hasSuffix(".rar"), fm.fileExists(atPath: stem.appendingPathExtension("r00").path) { return false }
        if name.hasSuffix(".zip"), fm.fileExists(atPath: stem.appendingPathExtension("z01").path) { return false }
        return true
    }

    private static let bsdtarURL = URL(fileURLWithPath: "/usr/bin/bsdtar")

    /// Tries the built-in libarchive extractor. Returns false (leaving `staging` empty) so callers can fall back.
    private func extractWithLibarchive(archiveURL: URL, staging: URL) async throws -> Bool {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: Self.bsdtarURL.path), libarchiveCanExtract(archiveURL) else { return false }

        // Legacy-encoded filenames (e.g. Shift-JIS zips) need unar's charset detection.
        let name = archiveURL.lastPathComponent.lowercased()
        let tarFamily = name.contains(".tar") || name.hasSuffix(".tgz") || name.hasSuffix(".txz")
            || name.hasSuffix(".tbz2") || name.hasSuffix(".tbz") || name.hasSuffix(".tzst")
        if !tarFamily, tools.unar != nil {
            let listing = try await runProcess(executable: Self.bsdtarURL, arguments: ["-tf", archiveURL.path])
            guard listing.exitCode == 0, String(data: listing.stdout, encoding: .utf8) != nil else { return false }
        }

        let result = try await runProcess(
            executable: Self.bsdtarURL,
            arguments: ["-xf", archiveURL.path, "-C", staging.path]
        )
        if result.exitCode == 0 { return true }
        for item in (try? fm.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil, options: [])) ?? [] {
            ArchiveFileSystem.removeItemEnsuringWritable(at: item)
        }
        return false
    }

    private func extract(
        archiveURL: URL,
        targetDir: URL,
        staged: Bool,
        password: String?,
        options: DecompressOptions,
        expectedEntryCount: Int,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws -> URL {
        let lowerName = archiveURL.lastPathComponent.lowercased()

        if staged, password?.isEmpty != false,
           try await extractWithLibarchive(archiveURL: archiveURL, staging: targetDir) {
            onProgress?(1.0)
            return targetDir
        }
        if (lowerName.hasSuffix(".tar.zst") || lowerName.hasSuffix(".tzst")),
           let tar = tools.tar {
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin")
            let res = try await runProcess(
                executable: tar,
                arguments: ["--zstd", "-xf", archiveURL.path, "-C", targetDir.path],
                environment: env
            )
            if res.exitCode != 0 {
                throw ArchiveError.commandFailed(tool: "tar", code: res.exitCode, details: res.stderrString)
            }
            return targetDir
        }

        if lowerName.hasSuffix(".zst"), let zstd = tools.zstd {
            let outName = ArchiveFileDetector.strippedArchiveName(for: archiveURL)
            let outFile = targetDir.appendingPathComponent(outName)
            let res = try await runProcess(
                executable: zstd,
                arguments: ["-d", "-f", archiveURL.path, "-o", outFile.path]
            )
            if res.exitCode != 0 {
                throw ArchiveError.commandFailed(tool: "zstd", code: res.exitCode, details: res.stderrString)
            }
            return targetDir
        }

        if lowerName.hasSuffix(".pkg"),
           options.selectedEntryPaths == nil,
           let pkgutil = tools.pkgutil {
            let baseName = ArchiveFileDetector.strippedArchiveName(for: archiveURL)
            var expandTarget = targetDir.appendingPathComponent(baseName)
            let fm = FileManager.default
            if fm.fileExists(atPath: expandTarget.path) {
                switch options.conflictPolicy {
                case .overwrite:
                    try fm.removeItem(at: expandTarget)
                case .skip:
                    onProgress?(1.0)
                    return targetDir
                case .rename:
                    var idx = 2
                    while fm.fileExists(atPath: expandTarget.path) {
                        expandTarget = targetDir.appendingPathComponent("\(baseName)-\(idx)")
                        idx += 1
                    }
                }
            }
            let res = try await runProcess(
                executable: pkgutil,
                arguments: ["--expand-full", archiveURL.path, expandTarget.path]
            )
            if res.exitCode == 0 {
                onProgress?(1.0)
                return targetDir
            }
            // Fall through to unar if pkgutil cannot expand (e.g. legacy bundle pkg).
        }

        if let unar = tools.unar {
            do {
                try await decompressWithUnar(
                    unar: unar,
                    archiveURL: archiveURL,
                    targetDir: targetDir,
                    password: password,
                    options: options,
                    expectedEntryCount: expectedEntryCount,
                    noEnclosingDirectory: staged,
                    onProgress: onProgress
                )
                return targetDir
            } catch ArchiveError.commandFailed(_, _, let details) {
                let lowerDetails = details.lowercased()
                let isUnrecognized = lowerDetails.contains("recognize") || lowerDetails.contains("unsupported")
                if isUnrecognized, lowerName.hasSuffix(".exe"), let inno = tools.innoextract {
                    try await decompressWithInnoextract(
                        innoextract: inno,
                        archiveURL: archiveURL,
                        targetDir: targetDir,
                        password: password,
                        options: options,
                        onProgress: onProgress
                    )
                    return targetDir
                }
                if isUnrecognized, let sevenZip = tools.sevenZip {
                    try await decompressWithSevenZip(
                        sevenZip: sevenZip,
                        archiveURL: archiveURL,
                        targetDir: targetDir,
                        password: password,
                        options: options,
                        onProgress: onProgress
                    )
                    return targetDir
                }
                throw ArchiveError.commandFailed(tool: "unar", code: 1, details: details)
            }
        }

        if lowerName.hasSuffix(".exe"), let inno = tools.innoextract {
            try await decompressWithInnoextract(
                innoextract: inno,
                archiveURL: archiveURL,
                targetDir: targetDir,
                password: password,
                options: options,
                onProgress: onProgress
            )
            return targetDir
        }

        if let sevenZip = tools.sevenZip {
            try await decompressWithSevenZip(
                sevenZip: sevenZip,
                archiveURL: archiveURL,
                targetDir: targetDir,
                password: password,
                options: options,
                onProgress: onProgress
            )
            return targetDir
        }

        let ext = archiveURL.pathExtension.lowercased()
        if ext == "zip", let unzip = tools.unzip {
            var args: [String] = []
            switch options.conflictPolicy {
            case .overwrite: args.append("-o")
            case .skip: args.append("-n")
            case .rename: break
            }
            if let password, !password.isEmpty {
                args.append(contentsOf: ["-P", password])
            }
            args.append(contentsOf: [archiveURL.path, "-d", targetDir.path])
            let res = try await runProcess(executable: unzip, arguments: args)
            if res.exitCode != 0 {
                let msg = (res.stderrString + "\n" + res.stdoutString).lowercased()
                if isPasswordError(msg) {
                    throw (password?.isEmpty == false) ? ArchiveError.wrongPassword : ArchiveError.passwordRequired
                }
                throw ArchiveError.commandFailed(tool: "unzip", code: res.exitCode, details: res.stderrString)
            }
            return targetDir
        }

        if (lowerName.hasSuffix(".tar") || lowerName.hasSuffix(".tar.gz") || lowerName.hasSuffix(".tgz")
            || lowerName.hasSuffix(".tar.bz2") || lowerName.hasSuffix(".tbz2") || lowerName.hasSuffix(".tbz")),
           let tar = tools.tar {
            var args = ["-xf", archiveURL.path, "-C", targetDir.path]
            if let selected = options.selectedEntryPaths, !selected.isEmpty {
                args.append(contentsOf: selected)
            }
            let res = try await runProcess(executable: tar, arguments: args)
            if res.exitCode != 0 {
                throw ArchiveError.commandFailed(tool: "tar", code: res.exitCode, details: res.stderrString)
            }
            onProgress?(1.0)
            return targetDir
        }

        throw ArchiveError.toolMissing("unar is not installed. Install with: brew install unar")
    }

    private func decompressWithUnar(
        unar: URL,
        archiveURL: URL,
        targetDir: URL,
        password: String?,
        options: DecompressOptions,
        expectedEntryCount: Int,
        noEnclosingDirectory: Bool,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws {
        var args = ["-o", targetDir.path]

        switch options.conflictPolicy {
        case .overwrite:
            args.append("-f")
        case .rename:
            args.append("-r")
        case .skip:
            args.append("-s")
        }

        if noEnclosingDirectory || !options.createSubfolderWhenMultiple {
            args.append("-D")
        }

        if let password, !password.isEmpty {
            args.append(contentsOf: ["-password", password])
        } else {
            // Ensure unar never blocks waiting for interactive stdin password input.
            args.append(contentsOf: ["-password", ""])
        }

        args.append(archiveURL.path)
        if let selected = options.selectedEntryPaths, !selected.isEmpty {
            args.append(contentsOf: selected)
        }

        let total = max(1, options.selectedEntryPaths?.count ?? expectedEntryCount)
        let counter = ProgressCounter(total: total)

        let result = try await runProcess(executable: unar, arguments: args) { chunk in
            guard let onProgress else { return }
            let completed = chunk.components(separatedBy: "... OK.").count - 1
            if completed > 0 {
                onProgress(counter.advance(by: completed))
            }
        }
        let combined = (result.stdoutString + "\n" + result.stderrString).lowercased()

        if result.exitCode != 0 {
            if isPasswordError(combined) {
                throw (password?.isEmpty == false) ? ArchiveError.wrongPassword : ArchiveError.passwordRequired
            }
            let details = result.stderrString.isEmpty ? result.stdoutString : result.stderrString
            throw ArchiveError.commandFailed(tool: "unar", code: result.exitCode, details: details)
        }
        onProgress?(1.0)
    }

    private func decompressWithSevenZip(
        sevenZip: URL,
        archiveURL: URL,
        targetDir: URL,
        password: String?,
        options: DecompressOptions,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws {
        var args = ["x", "-y", "-bsp1"]
        switch options.conflictPolicy {
        case .overwrite: args.append("-aoa")
        case .rename: args.append("-aou")
        case .skip: args.append("-aos")
        }
        if let password, !password.isEmpty {
            args.append("-p\(password)")
        } else {
            args.append("-p")
        }
        args.append("-o\(targetDir.path)")
        args.append(archiveURL.path)
        if let selected = options.selectedEntryPaths, !selected.isEmpty {
            args.append(contentsOf: selected)
        }

        let res = try await runProcess(executable: sevenZip, arguments: args) { chunk in
            if let onProgress, let pct = Self.parseSevenZipPercent(chunk) {
                onProgress(pct)
            }
        }
        let combined = (res.stdoutString + "\n" + res.stderrString).lowercased()
        if res.exitCode != 0 {
            if isPasswordError(combined) {
                throw (password?.isEmpty == false) ? ArchiveError.wrongPassword : ArchiveError.passwordRequired
            }
            throw ArchiveError.commandFailed(tool: sevenZip.lastPathComponent, code: res.exitCode, details: res.stderrString)
        }
        onProgress?(1.0)
    }

    private func decompressWithInnoextract(
        innoextract: URL,
        archiveURL: URL,
        targetDir: URL,
        password: String?,
        options: DecompressOptions,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws {
        var args = ["--extract", "--output-dir", targetDir.path]
        if options.conflictPolicy == .skip {
            args.append("--collisions=rename")
        }
        if let password, !password.isEmpty {
            args.append(contentsOf: ["--password", password])
        }
        args.append(archiveURL.path)

        let res = try await runProcess(executable: innoextract, arguments: args)
        let combined = (res.stdoutString + "\n" + res.stderrString).lowercased()
        if res.exitCode != 0 {
            if isPasswordError(combined) {
                throw (password?.isEmpty == false) ? ArchiveError.wrongPassword : ArchiveError.passwordRequired
            }
            throw ArchiveError.commandFailed(tool: "innoextract", code: res.exitCode, details: res.stderrString)
        }
        onProgress?(1.0)
    }

    // MARK: - Compression

    public func compress(
        inputs: [URL],
        outputURL: URL,
        options: CompressOptions = CompressOptions(),
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> URL {
        guard !inputs.isEmpty else {
            throw ArchiveError.invalidInput("Select at least one file or folder to compress.")
        }

        let cleanPassword = (options.password?.isEmpty == false) ? options.password : nil
        if cleanPassword != nil && !options.format.supportsPassword {
            throw ArchiveError.unsupportedPasswordFormat(options.format)
        }

        guard tools.isCompressionSupported(for: options.format) else {
            let note = tools.missingRequirementNote(for: options.format) ?? "Required CLI tool is not installed."
            throw ArchiveError.toolMissing(note)
        }

        let fm = FileManager.default
        if fm.fileExists(atPath: outputURL.path) {
            try fm.removeItem(at: outputURL)
        }

        let staging = try prepareWorkingDirectory(for: inputs)
        defer {
            if let tempDir = staging.temporaryDirectory {
                try? fm.removeItem(at: tempDir)
            }
        }

        var env = ProcessInfo.processInfo.environment
        if options.excludeMacMetadata {
            env["COPYFILE_DISABLE"] = "1"
        }

        switch options.format {
        case .zip:
            try await compressZip(
                workingDir: staging.workingDirectory,
                relativeNames: staging.relativeNames,
                outputURL: outputURL,
                level: options.level,
                password: cleanPassword,
                splitVolumeMB: options.splitVolumeMB,
                excludeMacMetadata: options.excludeMacMetadata,
                onProgress: onProgress
            )

        case .sevenZ:
            try await compressSevenZ(
                workingDir: staging.workingDirectory,
                relativeNames: staging.relativeNames,
                outputURL: outputURL,
                level: options.level,
                password: cleanPassword,
                splitVolumeMB: options.splitVolumeMB,
                excludeMacMetadata: options.excludeMacMetadata,
                onProgress: onProgress
            )

        case .rar:
            try await compressRar(
                workingDir: staging.workingDirectory,
                relativeNames: staging.relativeNames,
                outputURL: outputURL,
                level: options.level,
                password: cleanPassword,
                splitVolumeMB: options.splitVolumeMB,
                recoveryRecordPercent: options.recoveryRecordPercent,
                excludeMacMetadata: options.excludeMacMetadata
            )

        case .tar, .tarGz, .tarBz2, .tarXz, .tarZst:
            try await compressTar(
                format: options.format,
                workingDir: staging.workingDirectory,
                relativeNames: staging.relativeNames,
                outputURL: outputURL,
                level: options.level,
                excludeMacMetadata: options.excludeMacMetadata,
                environment: env
            )

        case .cpgz:
            try await compressCpgz(
                inputs: inputs,
                workingDir: staging.workingDirectory,
                relativeNames: staging.relativeNames,
                outputURL: outputURL,
                excludeMacMetadata: options.excludeMacMetadata,
                environment: env
            )

        case .dmg:
            try await compressDmg(
                inputs: inputs,
                outputURL: outputURL,
                password: cleanPassword
            )
        }

        return resolveCreatedOutputURL(expected: outputURL)
    }

    private func resolveCreatedOutputURL(expected: URL) -> URL {
        let fm = FileManager.default
        if fm.fileExists(atPath: expected.path) {
            return expected
        }
        let dot001 = URL(fileURLWithPath: expected.path + ".001")
        if fm.fileExists(atPath: dot001.path) {
            return dot001
        }
        let dir = expected.deletingLastPathComponent()
        let stem = expected.deletingPathExtension().lastPathComponent
        for candidateName in ["\(stem).part1.rar", "\(stem).part01.rar", "\(stem).part001.rar"] {
            let candidate = dir.appendingPathComponent(candidateName)
            if fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return expected
    }

    private func compressZip(
        workingDir: URL,
        relativeNames: [String],
        outputURL: URL,
        level: CompressionLevel,
        password: String?,
        splitVolumeMB: Int?,
        excludeMacMetadata: Bool,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws {
        // Prefer 7zz when encrypting (AES-256) or when zip is unavailable.
        if let sevenZip = tools.sevenZip, (password != nil || tools.zip == nil) {
            var args = ["a", "-tzip", "-bsp1", "-mx=\(level.numericLevel)"]
            if let password {
                args.append("-p\(password)")
                args.append("-mem=AES256")
            }
            if let splitVolumeMB, splitVolumeMB > 0 {
                args.append("-v\(splitVolumeMB)m")
            }
            if excludeMacMetadata {
                args.append(contentsOf: ["-xr!*.DS_Store", "-xr!__MACOSX"])
            }
            args.append(outputURL.path)
            args.append(contentsOf: relativeNames)
            let res = try await runProcess(executable: sevenZip, arguments: args, currentDirectory: workingDir) { chunk in
                if let onProgress, let pct = Self.parseSevenZipPercent(chunk) {
                    onProgress(pct)
                }
            }
            if res.exitCode != 0 {
                throw ArchiveError.commandFailed(tool: sevenZip.lastPathComponent, code: res.exitCode, details: res.stderrString)
            }
            onProgress?(1.0)
            return
        }

        if let zip = tools.zip {
            var args = ["-r", "-q", "-\(level.numericLevel)"]
            if let password {
                args.append(contentsOf: ["-P", password])
            }
            if let splitVolumeMB, splitVolumeMB > 0 {
                args.append(contentsOf: ["-s", "\(splitVolumeMB)m"])
            }
            args.append(outputURL.path)
            args.append(contentsOf: relativeNames)
            if excludeMacMetadata {
                args.append(contentsOf: ["-x", "*.DS_Store", "*/.DS_Store", "__MACOSX/*"])
            }

            let res = try await runProcess(executable: zip, arguments: args, currentDirectory: workingDir)
            if res.exitCode != 0 {
                throw ArchiveError.commandFailed(tool: "zip", code: res.exitCode, details: res.stderrString)
            }
            onProgress?(1.0)
            return
        }

        throw ArchiveError.toolMissing("zip is not installed.")
    }

    private func compressSevenZ(
        workingDir: URL,
        relativeNames: [String],
        outputURL: URL,
        level: CompressionLevel,
        password: String?,
        splitVolumeMB: Int?,
        excludeMacMetadata: Bool,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws {
        guard let sevenZip = tools.sevenZip else {
            throw ArchiveError.toolMissing("7zz/7z is not installed. Install with: brew install sevenzip")
        }

        var args = ["a", "-t7z", "-bsp1", "-mx=\(level.numericLevel)"]
        if let password {
            args.append("-p\(password)")
            args.append("-mhe=on")
        }
        if let splitVolumeMB, splitVolumeMB > 0 {
            args.append("-v\(splitVolumeMB)m")
        }
        if excludeMacMetadata {
            args.append(contentsOf: ["-xr!*.DS_Store", "-xr!__MACOSX"])
        }
        args.append(outputURL.path)
        args.append(contentsOf: relativeNames)

        let res = try await runProcess(executable: sevenZip, arguments: args, currentDirectory: workingDir) { chunk in
            if let onProgress, let pct = Self.parseSevenZipPercent(chunk) {
                onProgress(pct)
            }
        }
        if res.exitCode != 0 {
            throw ArchiveError.commandFailed(tool: sevenZip.lastPathComponent, code: res.exitCode, details: res.stderrString)
        }
        onProgress?(1.0)
    }

    private func compressRar(
        workingDir: URL,
        relativeNames: [String],
        outputURL: URL,
        level: CompressionLevel,
        password: String?,
        splitVolumeMB: Int?,
        recoveryRecordPercent: Int?,
        excludeMacMetadata: Bool
    ) async throws {
        guard let rar = tools.rar else {
            throw ArchiveError.toolMissing("rar is not installed. Install via brew install --cask rar or rarlab.com")
        }

        let rarLevel = max(0, min(5, level.numericLevel * 5 / 9))
        var args = ["a", "-r", "-ep1", "-m\(rarLevel)"]
        if let password {
            args.append("-hp\(password)")
        }
        if let splitVolumeMB, splitVolumeMB > 0 {
            args.append("-v\(splitVolumeMB)m")
        }
        if let recoveryRecordPercent, recoveryRecordPercent > 0 {
            args.append("-rr\(recoveryRecordPercent)p")
        }
        if excludeMacMetadata {
            args.append(contentsOf: ["-x*.DS_Store", "-x*/.DS_Store", "-x__MACOSX"])
        }
        args.append(outputURL.path)
        args.append(contentsOf: relativeNames)

        let res = try await runProcess(executable: rar, arguments: args, currentDirectory: workingDir)
        if res.exitCode != 0 {
            throw ArchiveError.commandFailed(tool: "rar", code: res.exitCode, details: res.stderrString)
        }
    }

    private func compressTar(
        format: CompressionFormat,
        workingDir: URL,
        relativeNames: [String],
        outputURL: URL,
        level: CompressionLevel,
        excludeMacMetadata: Bool,
        environment: [String: String]
    ) async throws {
        guard let tar = tools.tar else {
            throw ArchiveError.toolMissing("tar is not installed.")
        }

        var env = environment
        let clampedLevel = max(1, min(9, level.numericLevel == 0 ? 1 : level.numericLevel))
        var args: [String] = []

        if excludeMacMetadata {
            args.append(contentsOf: ["--exclude=.DS_Store", "--exclude=._*"])
        }

        switch format {
        case .tar:
            args.append(contentsOf: ["-cf", outputURL.path])
        case .tarGz:
            env["GZIP"] = "-\(clampedLevel)"
            args.append(contentsOf: ["-czf", outputURL.path])
        case .tarBz2:
            env["BZIP2"] = "-\(clampedLevel)"
            args.append(contentsOf: ["-cjf", outputURL.path])
        case .tarXz:
            guard tools.xz != nil else {
                throw ArchiveError.toolMissing("xz is not installed. Install with: brew install xz")
            }
            env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin")
            env["XZ_OPT"] = "-\(clampedLevel)"
            args.append(contentsOf: ["--xz", "-cf", outputURL.path])
        case .tarZst:
            guard tools.zstd != nil else {
                throw ArchiveError.toolMissing("zstd is not installed. Install with: brew install zstd")
            }
            env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin")
            env["ZSTD_CLEVEL"] = "\(clampedLevel)"
            args.append(contentsOf: ["--zstd", "-cf", outputURL.path])
        default:
            break
        }

        // Dereference staging symlinks only if we created a staging directory.
        if workingDir.path.contains("com.archive.macos.stage-") {
            args.insert("-h", at: 0)
        }

        args.append(contentsOf: relativeNames)

        let res = try await runProcess(
            executable: tar,
            arguments: args,
            currentDirectory: workingDir,
            environment: env
        )
        if res.exitCode != 0 {
            throw ArchiveError.commandFailed(tool: "tar", code: res.exitCode, details: res.stderrString)
        }
    }

    private func compressCpgz(
        inputs: [URL],
        workingDir: URL,
        relativeNames: [String],
        outputURL: URL,
        excludeMacMetadata: Bool,
        environment: [String: String]
    ) async throws {
        guard let ditto = tools.ditto else {
            throw ArchiveError.toolMissing("ditto is not installed.")
        }

        let fm = FileManager.default
        let tempFolder = fm.temporaryDirectory.appendingPathComponent("com.archive.macos.cpgz-\(UUID().uuidString)")
        try fm.createDirectory(at: tempFolder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempFolder) }

        let sourceFolder: URL
        if inputs.count == 1, (try? inputs[0].resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            sourceFolder = inputs[0]
        } else {
            for input in inputs {
                let dest = tempFolder.appendingPathComponent(input.lastPathComponent)
                try fm.copyItem(at: input, to: dest)
            }
            sourceFolder = tempFolder
        }

        var args = ["-c", "-z"]
        if excludeMacMetadata {
            args.append("--norsrc")
        } else {
            args.append("--sequesterRsrc")
        }
        args.append(contentsOf: [sourceFolder.path, outputURL.path])

        let res = try await runProcess(executable: ditto, arguments: args, environment: environment)
        if res.exitCode != 0 {
            throw ArchiveError.commandFailed(tool: "ditto", code: res.exitCode, details: res.stderrString)
        }
    }

    private func compressDmg(
        inputs: [URL],
        outputURL: URL,
        password: String?
    ) async throws {
        guard let hdiutil = tools.hdiutil else {
            throw ArchiveError.toolMissing("hdiutil is not installed.")
        }

        let fm = FileManager.default
        let tempFolder = fm.temporaryDirectory.appendingPathComponent("com.archive.macos.dmg-\(UUID().uuidString)")
        try fm.createDirectory(at: tempFolder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempFolder) }

        let sourceFolder: URL
        if inputs.count == 1, (try? inputs[0].resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            sourceFolder = inputs[0]
        } else {
            for input in inputs {
                let dest = tempFolder.appendingPathComponent(input.lastPathComponent)
                try fm.copyItem(at: input, to: dest)
            }
            sourceFolder = tempFolder
        }

        let volumeName = outputURL.deletingPathExtension().lastPathComponent
        var args = [
            "create",
            "-volname", volumeName,
            "-srcfolder", sourceFolder.path,
            "-ov",
            "-format", "UDZO"
        ]

        var stdinData: Data?
        if let password {
            args.append(contentsOf: ["-encryption", "AES-256", "-stdinpass"])
            stdinData = Data((password + "\n").utf8)
        }

        args.append(outputURL.path)

        let res = try await runProcess(executable: hdiutil, arguments: args, stdinData: stdinData)
        if res.exitCode != 0 {
            throw ArchiveError.commandFailed(tool: "hdiutil", code: res.exitCode, details: res.stderrString)
        }
    }

    // MARK: - Integrity Verification

    public func verifyIntegrity(
        archiveURL: URL,
        password: String? = nil
    ) async throws -> ArchiveVerificationResult {
        let fm = FileManager.default
        guard fm.fileExists(atPath: archiveURL.path) else {
            throw ArchiveError.invalidInput("Archive not found: \(archiveURL.lastPathComponent)")
        }

        let missing = ArchiveFileDetector.missingSplitVolumes(for: archiveURL)
        if !missing.isEmpty {
            return ArchiveVerificationResult(
                isValid: false,
                formatName: archiveURL.pathExtension.uppercased(),
                checkedEntries: 0,
                details: "Missing split volume(s): \(missing.joined(separator: ", "))",
                missingVolumes: missing
            )
        }

        let lower = archiveURL.lastPathComponent.lowercased()
        let activePassword = (password?.isEmpty == false) ? password : nil

        // 1. DMG
        if lower.hasSuffix(".dmg"), let hdiutil = tools.hdiutil {
            let res = try await runProcess(executable: hdiutil, arguments: ["verify", archiveURL.path])
            if res.exitCode == 0 {
                return ArchiveVerificationResult(isValid: true, formatName: "DMG", details: "Disk image checksum verified.")
            }
            let detail = res.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
            return ArchiveVerificationResult(isValid: false, formatName: "DMG", details: detail.isEmpty ? "Disk image verification failed." : detail)
        }

        // 2. TAR.ZST / TZST / ZST
        if lower.hasSuffix(".tar.zst") || lower.hasSuffix(".tzst") || lower.hasSuffix(".zst") {
            if let zstd = tools.zstd {
                let zstdRes = try await runProcess(executable: zstd, arguments: ["-t", archiveURL.path])
                if zstdRes.exitCode != 0 {
                    let detail = zstdRes.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
                    return ArchiveVerificationResult(isValid: false, formatName: "Zstandard", details: detail.isEmpty ? "Zstandard frame checksum failed." : detail)
                }
            }
            if (lower.hasSuffix(".tar.zst") || lower.hasSuffix(".tzst")), let tar = tools.tar {
                var env = ProcessInfo.processInfo.environment
                env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin")
                let tarRes = try await runProcess(
                    executable: tar,
                    arguments: ["--zstd", "-tf", archiveURL.path],
                    environment: env
                )
                if tarRes.exitCode == 0 {
                    let count = tarRes.stdoutString.split(whereSeparator: \.isNewline).count
                    return ArchiveVerificationResult(isValid: true, formatName: "TAR.ZST", checkedEntries: count, details: "Zstandard stream and TAR headers verified (\(count) entries).")
                }
                let detail = tarRes.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
                return ArchiveVerificationResult(isValid: false, formatName: "TAR.ZST", details: detail.isEmpty ? "TAR stream verification failed." : detail)
            }
            if tools.zstd != nil {
                return ArchiveVerificationResult(isValid: true, formatName: "ZST", checkedEntries: 1, details: "Zstandard frame checksum verified.")
            }
        }

        // 3. 7zz / 7z (handles 7z, zip, rar, split .001, cab, iso, tar, etc.)
        if let sevenZip = tools.sevenZip {
            var args = ["t", "-y"]
            if let activePassword {
                args.append("-p\(activePassword)")
            } else {
                args.append("-p")
            }
            args.append(archiveURL.path)
            let res = try await runProcess(executable: sevenZip, arguments: args)
            let combined = res.stdoutString + "\n" + res.stderrString
            let lowerCombined = combined.lowercased()
            if res.exitCode == 0 {
                let count = Self.parseSevenZipEntryCount(res.stdoutString)
                return ArchiveVerificationResult(
                    isValid: true,
                    formatName: archiveURL.pathExtension.uppercased(),
                    checkedEntries: count,
                    details: count > 0 ? "All \(count) entries verified (Everything is Ok)." : "Archive integrity verified."
                )
            }
            if isPasswordError(lowerCombined) {
                throw activePassword != nil ? ArchiveError.wrongPassword : ArchiveError.passwordRequired
            }
            let detail = res.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
            return ArchiveVerificationResult(
                isValid: false,
                formatName: archiveURL.pathExtension.uppercased(),
                details: detail.isEmpty ? "Integrity check failed (exit \(res.exitCode))." : detail
            )
        }

        // 4. Built-in unzip -t for ZIP
        if lower.hasSuffix(".zip"), let unzip = tools.unzip {
            var args = ["-t"]
            if let activePassword {
                args.append(contentsOf: ["-P", activePassword])
            }
            args.append(archiveURL.path)
            let res = try await runProcess(executable: unzip, arguments: args)
            let combined = (res.stdoutString + "\n" + res.stderrString).lowercased()
            if res.exitCode == 0 {
                let count = res.stdoutString.components(separatedBy: "testing:").count - 1
                return ArchiveVerificationResult(
                    isValid: true,
                    formatName: "ZIP",
                    checkedEntries: max(0, count),
                    details: count > 0 ? "All \(count) ZIP entries passed CRC check." : "ZIP integrity verified."
                )
            }
            if isPasswordError(combined) {
                throw activePassword != nil ? ArchiveError.wrongPassword : ArchiveError.passwordRequired
            }
            let detail = res.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
            return ArchiveVerificationResult(
                isValid: false,
                formatName: "ZIP",
                details: detail.isEmpty ? "ZIP CRC check failed." : detail
            )
        }

        // 5. RAR tool
        if lower.hasSuffix(".rar"), let rar = tools.rar {
            var args = ["t"]
            if let activePassword {
                args.append("-p\(activePassword)")
            } else {
                args.append("-p-")
            }
            args.append(archiveURL.path)
            let res = try await runProcess(executable: rar, arguments: args)
            let combined = (res.stdoutString + "\n" + res.stderrString).lowercased()
            if res.exitCode == 0 {
                return ArchiveVerificationResult(isValid: true, formatName: "RAR", details: "RAR archive and recovery data verified.")
            }
            if isPasswordError(combined) {
                throw activePassword != nil ? ArchiveError.wrongPassword : ArchiveError.passwordRequired
            }
            let detail = res.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
            return ArchiveVerificationResult(isValid: false, formatName: "RAR", details: detail.isEmpty ? "RAR verification failed." : detail)
        }

        // 6. Standard TAR / GZ / BZ2 / XZ
        if (lower.hasSuffix(".tar") || lower.hasSuffix(".tar.gz") || lower.hasSuffix(".tgz")
            || lower.hasSuffix(".tar.bz2") || lower.hasSuffix(".tbz2") || lower.hasSuffix(".tbz")
            || lower.hasSuffix(".tar.xz") || lower.hasSuffix(".txz")),
           let tar = tools.tar {
            let res = try await runProcess(executable: tar, arguments: ["-tf", archiveURL.path])
            if res.exitCode == 0 {
                let count = res.stdoutString.split(whereSeparator: \.isNewline).count
                return ArchiveVerificationResult(isValid: true, formatName: "TAR", checkedEntries: count, details: "Verified \(count) entries in TAR stream.")
            }
            let detail = res.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
            return ArchiveVerificationResult(isValid: false, formatName: "TAR", details: detail.isEmpty ? "TAR stream verification failed." : detail)
        }

        // 7. Fallback: unar test into temporary staging directory (deleted immediately)
        if let unar = tools.unar {
            let staging = fm.temporaryDirectory.appendingPathComponent("com.archive.macos.verify-\(UUID().uuidString)")
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            defer { ArchiveFileSystem.removeItemEnsuringWritable(at: staging) }

            let info = try? await inspect(archiveURL: archiveURL, password: activePassword)
            do {
                try await decompressWithUnar(
                    unar: unar,
                    archiveURL: archiveURL,
                    targetDir: staging,
                    password: activePassword,
                    options: DecompressOptions(conflictPolicy: .overwrite, createSubfolderWhenMultiple: false),
                    expectedEntryCount: info?.entryCount ?? 0,
                    noEnclosingDirectory: true,
                    onProgress: nil
                )
                let count = info?.entryCount ?? 0
                return ArchiveVerificationResult(
                    isValid: true,
                    formatName: info?.formatName ?? archiveURL.pathExtension.uppercased(),
                    checkedEntries: count,
                    details: count > 0 ? "All \(count) entries verified cleanly." : "Archive integrity verified."
                )
            } catch ArchiveError.passwordRequired {
                throw ArchiveError.passwordRequired
            } catch ArchiveError.wrongPassword {
                throw ArchiveError.wrongPassword
            } catch {
                return ArchiveVerificationResult(
                    isValid: false,
                    formatName: info?.formatName ?? archiveURL.pathExtension.uppercased(),
                    details: error.localizedDescription
                )
            }
        }

        throw ArchiveError.toolMissing("No compatible verification tool found for \(archiveURL.lastPathComponent).")
    }

    private static let sevenZipFilesRegex = try? NSRegularExpression(pattern: #"Files:\s*(\d+)"#)
    private static func parseSevenZipEntryCount(_ output: String) -> Int {
        guard let regex = sevenZipFilesRegex else { return 0 }
        let range = NSRange(output.startIndex..., in: output)
        guard let match = regex.firstMatch(in: output, range: range),
              let numRange = Range(match.range(at: 1), in: output),
              let count = Int(output[numRange]) else {
            return 0
        }
        return count
    }

    // MARK: - Repair

    public func repairArchive(
        archiveURL: URL,
        outputURL: URL,
        password: String? = nil
    ) async throws -> URL {
        let fm = FileManager.default
        guard fm.fileExists(atPath: archiveURL.path) else {
            throw ArchiveError.invalidInput("Archive not found: \(archiveURL.lastPathComponent)")
        }

        if fm.fileExists(atPath: outputURL.path) {
            try fm.removeItem(at: outputURL)
        }

        // 1. For ZIP, try native central-directory reconstruction first (zip -FF).
        if archiveURL.pathExtension.lowercased() == "zip", let zip = tools.zip {
            let res = try await runProcess(
                executable: zip,
                arguments: ["-FF", archiveURL.path, "--out", outputURL.path],
                stdinData: Data("y\n".utf8)
            )
            if res.exitCode == 0, fm.fileExists(atPath: outputURL.path) {
                return outputURL
            }
            try? fm.removeItem(at: outputURL)
        }

        // 2. For all formats (7Z, RAR, TAR.*, ISO, CAB, EXE, or severely damaged ZIP):
        // salvage all intact entries into a staging folder and repackage cleanly.
        let salvageDir = fm.temporaryDirectory.appendingPathComponent("com.archive.macos.repair-\(UUID().uuidString)")
        try fm.createDirectory(at: salvageDir, withIntermediateDirectories: true)
        defer { ArchiveFileSystem.removeItemEnsuringWritable(at: salvageDir) }

        if let unar = tools.unar {
            var args = ["-o", salvageDir.path, "-f"]
            if let password, !password.isEmpty {
                args.append(contentsOf: ["-password", password])
            } else {
                args.append(contentsOf: ["-password", ""])
            }
            args.append(archiveURL.path)
            _ = try? await runProcess(executable: unar, arguments: args)
        }

        var recovered = (try? fm.contentsOfDirectory(
            at: salvageDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []

        if recovered.isEmpty, let sevenZip = tools.sevenZip {
            var args = ["x", "-y", "-aoa"]
            if let password, !password.isEmpty {
                args.append("-p\(password)")
            } else {
                args.append("-p")
            }
            args.append("-o\(salvageDir.path)")
            args.append(archiveURL.path)
            _ = try? await runProcess(executable: sevenZip, arguments: args)

            recovered = (try? fm.contentsOfDirectory(
                at: salvageDir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )) ?? []
        }

        if recovered.isEmpty,
           archiveURL.lastPathComponent.lowercased().contains(".tar"),
           let tar = tools.tar {
            _ = try? await runProcess(
                executable: tar,
                arguments: ["-xf", archiveURL.path, "-C", salvageDir.path]
            )
            recovered = (try? fm.contentsOfDirectory(
                at: salvageDir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )) ?? []
        }

        guard !recovered.isEmpty else {
            throw ArchiveError.invalidInput("No intact files could be salvaged from \(archiveURL.lastPathComponent).")
        }

        let targetFormat = inferredCompressionFormat(for: outputURL) ?? .zip
        return try await compress(
            inputs: recovered,
            outputURL: outputURL,
            options: CompressOptions(format: targetFormat, level: .normal, password: password)
        )
    }

    private func inferredCompressionFormat(for url: URL) -> CompressionFormat? {
        let lower = url.lastPathComponent.lowercased()
        if lower.hasSuffix(".tar.gz") || lower.hasSuffix(".tgz") { return .tarGz }
        if lower.hasSuffix(".tar.zst") || lower.hasSuffix(".tzst") { return .tarZst }
        if lower.hasSuffix(".tar.xz") || lower.hasSuffix(".txz") { return .tarXz }
        if lower.hasSuffix(".tar.bz2") || lower.hasSuffix(".tbz2") { return .tarBz2 }
        if lower.hasSuffix(".tar") { return .tar }
        if lower.hasSuffix(".7z") { return .sevenZ }
        if lower.hasSuffix(".cpgz") { return .cpgz }
        if lower.hasSuffix(".dmg") { return .dmg }
        return .zip
    }

    // MARK: - Helpers

    private struct StagingContext {
        let workingDirectory: URL
        let relativeNames: [String]
        let temporaryDirectory: URL?
    }

    private func prepareWorkingDirectory(for inputs: [URL]) throws -> StagingContext {
        let standardized = inputs.map { $0.standardizedFileURL }
        let parents = Set(standardized.map { $0.deletingLastPathComponent().path })
        if parents.count == 1, let singleParent = standardized.first?.deletingLastPathComponent() {
            return StagingContext(
                workingDirectory: singleParent,
                relativeNames: standardized.map { $0.lastPathComponent },
                temporaryDirectory: nil
            )
        }

        let fm = FileManager.default
        let stageDir = fm.temporaryDirectory.appendingPathComponent("com.archive.macos.stage-\(UUID().uuidString)")
        try fm.createDirectory(at: stageDir, withIntermediateDirectories: true)

        var names: [String] = []
        for input in standardized {
            var candidateName = input.lastPathComponent
            var dest = stageDir.appendingPathComponent(candidateName)
            var counter = 2
            while fm.fileExists(atPath: dest.path) {
                candidateName = "\(input.deletingPathExtension().lastPathComponent)-\(counter).\(input.pathExtension)"
                dest = stageDir.appendingPathComponent(candidateName)
                counter += 1
            }
            try fm.createSymbolicLink(at: dest, withDestinationURL: input)
            names.append(candidateName)
        }

        return StagingContext(
            workingDirectory: stageDir,
            relativeNames: names,
            temporaryDirectory: stageDir
        )
    }

    private func isPasswordError(_ text: String) -> Bool {
        text.contains("password")
            || text.contains("encrypted")
            || text.contains("passphrase")
            || text.contains("wrong key")
    }

    private static let sevenZipPercentRegex: NSRegularExpression? = {
        try? NSRegularExpression(pattern: #"(?:^|\s)(\d{1,3})%"#)
    }()

    private static func parseSevenZipPercent(_ text: String) -> Double? {
        guard let regex = sevenZipPercentRegex else { return nil }
        let nsRange = NSRange(text.startIndex..., in: text)
        let matches = regex.matches(in: text, range: nsRange)
        guard let last = matches.last,
              let range = Range(last.range(at: 1), in: text),
              let value = Double(text[range]) else {
            return nil
        }
        return min(1.0, max(0.0, value / 100.0))
    }

    private func runProcess(
        executable: URL,
        arguments: [String],
        currentDirectory: URL? = nil,
        environment: [String: String]? = nil,
        stdinData: Data? = nil,
        onStdoutChunk: (@Sendable (String) -> Void)? = nil
    ) async throws -> ProcessOutput {
        try Task.checkCancellation()

        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        if let currentDirectory {
            process.currentDirectoryURL = currentDirectory
        }
        if let environment {
            process.environment = environment
        }

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let stdinPipe = Pipe()
        process.standardInput = stdinPipe

        // Drain both pipes while the process runs so large output can never fill the pipe and stall it.
        let outBuffer = LockedDataBuffer()
        let errBuffer = LockedDataBuffer()
        let wasCancelled = CancellationFlag()
        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else { return }
            outBuffer.append(chunk)
            if let onStdoutChunk, let str = String(data: chunk, encoding: .utf8), !str.isEmpty {
                onStdoutChunk(str)
            }
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            errBuffer.append(handle.availableData)
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                process.terminationHandler = { proc in
                    stdoutPipe.fileHandleForReading.readabilityHandler = nil
                    stderrPipe.fileHandleForReading.readabilityHandler = nil
                    let remainingOut = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                    outBuffer.append(remainingOut)
                    if let onStdoutChunk,
                       !remainingOut.isEmpty,
                       let str = String(data: remainingOut, encoding: .utf8), !str.isEmpty {
                        onStdoutChunk(str)
                    }
                    errBuffer.append(stderrPipe.fileHandleForReading.readDataToEndOfFile())
                    if proc.terminationReason == .uncaughtSignal && wasCancelled.isSet {
                        continuation.resume(throwing: ArchiveError.cancelled)
                    } else {
                        continuation.resume(returning: ProcessOutput(
                            exitCode: proc.terminationStatus,
                            stdout: outBuffer.snapshot(),
                            stderr: errBuffer.snapshot()
                        ))
                    }
                }

                do {
                    try process.run()
                    if let stdinData {
                        stdinPipe.fileHandleForWriting.write(stdinData)
                    }
                    try? stdinPipe.fileHandleForWriting.close()
                } catch {
                    stdoutPipe.fileHandleForReading.readabilityHandler = nil
                    stderrPipe.fileHandleForReading.readabilityHandler = nil
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            wasCancelled.set()
            if process.isRunning {
                process.terminate()
            }
        }
    }
}

private final class CancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }
}

private final class LockedDataBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        lock.lock()
        data.append(chunk)
        lock.unlock()
    }

    func snapshot() -> Data {
        lock.lock()
        let copy = data
        lock.unlock()
        return copy
    }
}

private final class ProgressCounter: @unchecked Sendable {
    private let lock = NSLock()
    private let total: Int
    private var completed = 0

    init(total: Int) {
        self.total = max(1, total)
    }

    func advance(by delta: Int) -> Double {
        lock.lock()
        completed = min(total, completed + delta)
        let fraction = Double(completed) / Double(total)
        lock.unlock()
        return fraction
    }
}
