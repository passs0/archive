import ArchiveCore
import Foundation

public struct ToolInventory: Sendable {
    public let unar: URL?
    public let lsar: URL?
    public let sevenZip: URL?
    public let rar: URL?
    public let zip: URL?
    public let unzip: URL?
    public let tar: URL?
    public let ditto: URL?
    public let hdiutil: URL?
    public let pkgutil: URL?
    public let innoextract: URL?
    public let gzip: URL?
    public let bzip2: URL?
    public let xz: URL?
    public let zstd: URL?

    public var hasCoreExtractor: Bool {
        unar != nil || sevenZip != nil || unzip != nil
    }

    public var usesAES256ForZip: Bool {
        sevenZip != nil
    }

    public func isBundled(_ url: URL?) -> Bool {
        guard let url else { return false }
        let helpersPath = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers").path
        return url.path.hasPrefix(helpersPath)
    }

    public func isCompressionSupported(for format: CompressionFormat) -> Bool {
        switch format {
        case .zip:
            return zip != nil || sevenZip != nil
        case .sevenZ:
            return sevenZip != nil
        case .rar:
            return rar != nil
        case .tar:
            return tar != nil
        case .tarGz:
            return tar != nil
        case .tarBz2:
            return tar != nil
        case .tarXz:
            return tar != nil && xz != nil
        case .tarZst:
            return tar != nil && zstd != nil
        case .cpgz:
            return ditto != nil
        case .dmg:
            return hdiutil != nil
        }
    }

    public func missingRequirementNote(for format: CompressionFormat) -> String? {
        guard !isCompressionSupported(for: format) else { return nil }
        switch format {
        case .sevenZ:
            return "Requires 7zz/7z (brew install sevenzip)"
        case .rar:
            return "Requires rar (brew install --cask rar or rarlab.com)"
        case .tarXz:
            return "Requires xz (brew install xz)"
        case .tarZst:
            return "Requires zstd (brew install zstd)"
        case .zip:
            return "Requires zip"
        case .tar, .tarGz, .tarBz2:
            return "Requires tar"
        case .cpgz:
            return "Requires ditto"
        case .dmg:
            return "Requires hdiutil"
        }
    }
}

public enum ToolLocator {
    private static var searchDirectories: [String] {
        var dirs: [String] = []
        let bundledHelpers = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers").path
        dirs.append(bundledHelpers)
        if let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            dirs.append(appSupport.appendingPathComponent("Archive/bin").path)
        }
        dirs.append(contentsOf: [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
            "/usr/sbin"
        ])
        return dirs
    }

    public static func discover() -> ToolInventory {
        ToolInventory(
            unar: findExecutable("unar"),
            lsar: findExecutable("lsar"),
            sevenZip: findExecutable("7zz") ?? findExecutable("7z"),
            rar: findExecutable("rar"),
            zip: findExecutable("zip"),
            unzip: findExecutable("unzip"),
            tar: findExecutable("tar"),
            ditto: findExecutable("ditto"),
            hdiutil: findExecutable("hdiutil"),
            pkgutil: findExecutable("pkgutil"),
            innoextract: findExecutable("innoextract"),
            gzip: findExecutable("gzip"),
            bzip2: findExecutable("bzip2"),
            xz: findExecutable("xz"),
            zstd: findExecutable("zstd")
        )
    }

    public static func findExecutable(_ name: String) -> URL? {
        let fm = FileManager.default
        for dir in searchDirectories {
            let candidate = "\(dir)/\(name)"
            if fm.isExecutableFile(atPath: candidate) {
                return URL(fileURLWithPath: candidate)
            }
        }
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":").map(String.init) {
                let candidate = "\(dir)/\(name)"
                if fm.isExecutableFile(atPath: candidate) {
                    return URL(fileURLWithPath: candidate)
                }
            }
        }
        return nil
    }
}
