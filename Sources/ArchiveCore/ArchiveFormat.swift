import Foundation

public enum CompressionFormat: String, CaseIterable, Identifiable, Sendable, Codable {
    case zip = "ZIP"
    case tarGz = "TAR.GZ"
    case tarZst = "TAR.ZST"
    case tarXz = "TAR.XZ"
    case tarBz2 = "TAR.BZ2"
    case tar = "TAR"
    case sevenZ = "7Z"
    case rar = "RAR"
    case cpgz = "CPGZ"
    case dmg = "DMG"

    public var id: String { rawValue }

    public var fileExtension: String {
        switch self {
        case .zip: return "zip"
        case .tarGz: return "tar.gz"
        case .tarZst: return "tar.zst"
        case .tarXz: return "tar.xz"
        case .tarBz2: return "tar.bz2"
        case .tar: return "tar"
        case .sevenZ: return "7z"
        case .rar: return "rar"
        case .cpgz: return "cpgz"
        case .dmg: return "dmg"
        }
    }

    public var supportsPassword: Bool {
        switch self {
        case .zip, .sevenZ, .rar, .dmg:
            return true
        case .tar, .tarGz, .tarBz2, .tarXz, .tarZst, .cpgz:
            return false
        }
    }

    public var supportsSplitVolumes: Bool {
        switch self {
        case .zip, .sevenZ, .rar:
            return true
        case .tar, .tarGz, .tarBz2, .tarXz, .tarZst, .cpgz, .dmg:
            return false
        }
    }

    public var supportsRecoveryRecord: Bool {
        self == .rar
    }

    public var supportsCompressionLevel: Bool {
        switch self {
        case .zip, .tarGz, .tarZst, .tarXz, .tarBz2, .sevenZ, .rar:
            return true
        case .tar, .cpgz, .dmg:
            return false
        }
    }

    public var subtitle: String {
        switch self {
        case .zip: return "Universal compatibility"
        case .tarGz: return "Standard Unix compressed"
        case .tarZst: return "Fast & high ratio (Zstandard)"
        case .tarXz: return "High compression ratio (LZMA2)"
        case .tarBz2: return "Classic bzip2 tarball"
        case .tar: return "Uncompressed container"
        case .sevenZ: return "7-Zip (AES-256 & high ratio)"
        case .rar: return "RAR (supports recovery records)"
        case .cpgz: return "macOS CPIO GZip"
        case .dmg: return "macOS Disk Image (UDZO)"
        }
    }
}

public enum CompressionLevel: String, CaseIterable, Identifiable, Sendable, Codable {
    case store = "Store"
    case fast = "Fast"
    case normal = "Normal"
    case maximum = "Maximum"

    public var id: String { rawValue }

    public var numericLevel: Int {
        switch self {
        case .store: return 0
        case .fast: return 1
        case .normal: return 6
        case .maximum: return 9
        }
    }
}

public enum ConflictPolicy: String, CaseIterable, Identifiable, Sendable, Codable {
    case rename = "Rename"
    case overwrite = "Overwrite"
    case skip = "Skip"

    public var id: String { rawValue }
}

public enum SplitVolumePreset: String, CaseIterable, Identifiable, Sendable, Codable {
    case none = "Single File"
    case mb10 = "10 MB"
    case mb100 = "100 MB"
    case mb500 = "500 MB"
    case gb1 = "1 GB"
    case gb2 = "2 GB"

    public var id: String { rawValue }

    public var megabytes: Int? {
        switch self {
        case .none: return nil
        case .mb10: return 10
        case .mb100: return 100
        case .mb500: return 500
        case .gb1: return 1024
        case .gb2: return 2048
        }
    }
}

public struct CompressOptions: Sendable {
    public var format: CompressionFormat
    public var level: CompressionLevel
    public var password: String?
    public var splitVolumeMB: Int?
    public var recoveryRecordPercent: Int?
    public var excludeMacMetadata: Bool
    public var deleteSourceAfterCompression: Bool

    public init(
        format: CompressionFormat = .zip,
        level: CompressionLevel = .normal,
        password: String? = nil,
        splitVolumeMB: Int? = nil,
        recoveryRecordPercent: Int? = nil,
        excludeMacMetadata: Bool = true,
        deleteSourceAfterCompression: Bool = false
    ) {
        self.format = format
        self.level = level
        self.password = password
        self.splitVolumeMB = splitVolumeMB
        self.recoveryRecordPercent = recoveryRecordPercent
        self.excludeMacMetadata = excludeMacMetadata
        self.deleteSourceAfterCompression = deleteSourceAfterCompression
    }
}

public struct DecompressOptions: Sendable {
    public var conflictPolicy: ConflictPolicy
    public var createSubfolderWhenMultiple: Bool
    public var revealInFinder: Bool
    public var deleteArchiveAfterExtraction: Bool
    public var selectedEntryPaths: [String]?

    public init(
        conflictPolicy: ConflictPolicy = .rename,
        createSubfolderWhenMultiple: Bool = true,
        revealInFinder: Bool = true,
        deleteArchiveAfterExtraction: Bool = false,
        selectedEntryPaths: [String]? = nil
    ) {
        self.conflictPolicy = conflictPolicy
        self.createSubfolderWhenMultiple = createSubfolderWhenMultiple
        self.revealInFinder = revealInFinder
        self.deleteArchiveAfterExtraction = deleteArchiveAfterExtraction
        self.selectedEntryPaths = selectedEntryPaths
    }
}

public struct ArchiveEntry: Identifiable, Sendable, Hashable {
    public let id: String
    public let path: String
    public let size: Int64?
    public let isDirectory: Bool
    public let isEncrypted: Bool

    public init(path: String, size: Int64?, isDirectory: Bool, isEncrypted: Bool) {
        self.id = path
        self.path = path
        self.size = size
        self.isDirectory = isDirectory
        self.isEncrypted = isEncrypted
    }
}

public struct ArchiveInspection: Sendable {
    public let formatName: String
    public let isEncrypted: Bool
    public let entryCount: Int
    public let totalUncompressedSize: Int64
    public let entries: [ArchiveEntry]

    public init(
        formatName: String,
        isEncrypted: Bool,
        entryCount: Int,
        totalUncompressedSize: Int64,
        entries: [ArchiveEntry]
    ) {
        self.formatName = formatName
        self.isEncrypted = isEncrypted
        self.entryCount = entryCount
        self.totalUncompressedSize = totalUncompressedSize
        self.entries = entries
    }
}

public enum ArchiveFileDetector {
    public static let supportedExtensions: Set<String> = [
        "zip", "z01", "7z", "001", "rar", "r00", "tar", "gz", "tgz", "bz2", "tbz2", "tbz",
        "xz", "txz", "zst", "tzst", "lzma", "tlz", "lz", "lz4", "br",
        "iso", "udf", "cab", "lha", "lzh", "arj", "cpio", "cpgz", "xar", "pkg", "dmg", "pax",
        "sit", "sitx", "ace", "arc", "pak", "zoo", "rpm", "deb",
        "war", "jar", "ear", "apk", "ipa", "xpi", "crx",
        "exe", "msi", "wim", "esd", "swm", "chm", "nsis", "squashfs",
        "vhd", "vhdx", "vmdk", "qcow2"
    ]

    public static func isArchive(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if supportedExtensions.contains(ext) {
            return true
        }
        let name = url.lastPathComponent.lowercased()
        return name.hasSuffix(".tar.gz")
            || name.hasSuffix(".tar.bz2")
            || name.hasSuffix(".tar.xz")
            || name.hasSuffix(".tar.zst")
            || name.hasSuffix(".tar.lzma")
    }

    /// Collapses multi-volume parts (e.g. .z01+.zip, .7z.001+.7z.002, .part1.rar+.part2.rar, .r00+.rar)
    /// into the single primary entry volume so the archive is extracted once as a whole.
    public static func primaryVolumes(from urls: [URL]) -> [URL] {
        guard urls.count > 1 else { return urls }
        let paths = Set(urls.map { $0.path.lowercased() })
        let filtered = urls.filter { url in
            let lower = url.lastPathComponent.lowercased()
            let dir = url.deletingLastPathComponent().path.lowercased()

            // .z01, .z02 ... when .zip exists
            if lower.range(of: #"\.z\d{2,}$"#, options: .regularExpression) != nil {
                let stem = url.deletingPathExtension().lastPathComponent.lowercased()
                if paths.contains("\(dir)/\(stem).zip") { return false }
            }
            // .r00, .r01 ... when .rar exists
            if lower.range(of: #"\.r\d{2,}$"#, options: .regularExpression) != nil {
                let stem = url.deletingPathExtension().lastPathComponent.lowercased()
                if paths.contains("\(dir)/\(stem).rar") { return false }
            }
            // .002, .003 ... when .001 exists
            if let match = lower.range(of: #"\.(\d{3,})$"#, options: .regularExpression) {
                let num = String(lower[match].dropFirst())
                if num != "001" {
                    let prefix = String(lower[..<match.lowerBound])
                    if paths.contains("\(dir)/\(prefix).001") { return false }
                }
            }
            // .part2.rar, .part02.rar ... when .part1.rar / .part01.rar exists
            if let match = lower.range(of: #"\.part0*([2-9]\d*)\.rar$"#, options: .regularExpression) {
                let prefix = String(lower[..<match.lowerBound])
                if paths.contains("\(dir)/\(prefix).part1.rar")
                    || paths.contains("\(dir)/\(prefix).part01.rar")
                    || paths.contains("\(dir)/\(prefix).part001.rar") {
                    return false
                }
            }
            return true
        }
        return filtered.isEmpty ? urls : filtered
    }

    public static func strippedArchiveName(for url: URL) -> String {
        let filename = url.lastPathComponent
        let lower = filename.lowercased()
        let compoundSuffixes = [".tar.gz", ".tar.bz2", ".tar.xz", ".tar.zst", ".tar.lzma"]
        for suffix in compoundSuffixes where lower.hasSuffix(suffix) {
            return String(filename.dropLast(suffix.count))
        }
        let ext = url.pathExtension
        if !ext.isEmpty {
            return String(filename.dropLast(ext.count + 1))
        }
        return filename
    }
}
