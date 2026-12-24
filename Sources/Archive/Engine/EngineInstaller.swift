import Foundation

public enum EngineInstallerError: LocalizedError, Sendable {
    case unsupportedDownload
    case extractionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedDownload:
            return "Could not download the unar engine from GitHub."
        case .extractionFailed(let details):
            return "Failed to install engine: \(details)"
        }
    }
}

public enum EngineInstaller {
    public static let releaseAssetURL = URL(
        string: "https://github.com/passs0/archive/releases/download/v1.0.0/unar-lsar-arm64.zip"
    )!

    public static func installDirectory() throws -> URL {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw EngineInstallerError.extractionFailed("Application Support directory unavailable.")
        }
        let binDir = appSupport.appendingPathComponent("Archive/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        return binDir
    }

    public static func downloadAndInstallUnar() async throws -> URL {
        let (downloadedURL, response) = try await URLSession.shared.download(from: releaseAssetURL)
        defer { try? FileManager.default.removeItem(at: downloadedURL) }

        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw EngineInstallerError.unsupportedDownload
        }

        let binDir = try installDirectory()
        let unzipURL = ToolLocator.findExecutable("unzip") ?? URL(fileURLWithPath: "/usr/bin/unzip")

        let process = Process()
        process.executableURL = unzipURL
        process.arguments = ["-o", "-q", downloadedURL.path, "-d", binDir.path]
        let errPipe = Pipe()
        process.standardError = errPipe

        try process.run()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw EngineInstallerError.extractionFailed(errText)
        }

        let fm = FileManager.default
        for name in ["unar", "lsar"] {
            let binary = binDir.appendingPathComponent(name)
            if fm.fileExists(atPath: binary.path) {
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
            }
        }

        return binDir
    }
}
