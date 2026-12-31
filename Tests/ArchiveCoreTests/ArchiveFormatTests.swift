import XCTest
@testable import ArchiveCore

final class ArchiveFormatTests: XCTestCase {
    func testFileExtensions() {
        XCTAssertEqual(CompressionFormat.zip.fileExtension, "zip")
        XCTAssertEqual(CompressionFormat.tarGz.fileExtension, "tar.gz")
        XCTAssertEqual(CompressionFormat.sevenZ.fileExtension, "7z")
        XCTAssertEqual(CompressionFormat.rar.fileExtension, "rar")
    }

    func testCapabilities() {
        XCTAssertTrue(CompressionFormat.zip.supportsPassword)
        XCTAssertFalse(CompressionFormat.tar.supportsPassword)
        XCTAssertTrue(CompressionFormat.sevenZ.supportsSplitVolumes)
        XCTAssertFalse(CompressionFormat.dmg.supportsSplitVolumes)
        XCTAssertTrue(CompressionFormat.rar.supportsRecoveryRecord)
        XCTAssertFalse(CompressionFormat.zip.supportsRecoveryRecord)
        XCTAssertNil(SplitVolumePreset.custom.megabytes)
        XCTAssertEqual(SplitVolumePreset.mb50.megabytes, 50)
    }

    func testArchiveFileDetectorAndMultiVolume() {
        XCTAssertTrue(ArchiveFileDetector.isArchive(URL(fileURLWithPath: "/tmp/bundle.tar.gz")))
        XCTAssertTrue(ArchiveFileDetector.isArchive(URL(fileURLWithPath: "/tmp/game.7z")))
        XCTAssertFalse(ArchiveFileDetector.isArchive(URL(fileURLWithPath: "/tmp/readme.txt")))

        XCTAssertEqual(ArchiveFileDetector.strippedArchiveName(for: URL(fileURLWithPath: "/tmp/foo.tar.zst")), "foo")
        XCTAssertEqual(ArchiveFileDetector.strippedArchiveName(for: URL(fileURLWithPath: "/tmp/bar.zip")), "bar")
        XCTAssertEqual(ArchiveFileDetector.strippedArchiveName(for: URL(fileURLWithPath: "/tmp/backup.7z.001")), "backup")
        XCTAssertEqual(ArchiveFileDetector.strippedArchiveName(for: URL(fileURLWithPath: "/tmp/movie.part01.rar")), "movie")

        let parts = [
            URL(fileURLWithPath: "/tmp/backup.z01"),
            URL(fileURLWithPath: "/tmp/backup.zip"),
            URL(fileURLWithPath: "/tmp/data.001"),
            URL(fileURLWithPath: "/tmp/data.002"),
        ]
        let primary = ArchiveFileDetector.primaryVolumes(from: parts).map(\.lastPathComponent)
        XCTAssertEqual(primary, ["backup.zip", "data.001"])
    }

    func testMissingSplitVolumesDetection() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("ArchiveSplitTest-\(UUID().uuidString)")
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let part1 = tempDir.appendingPathComponent("set.7z.001")
        let part3 = tempDir.appendingPathComponent("set.7z.003")
        try Data("a".utf8).write(to: part1)
        try Data("c".utf8).write(to: part3)

        XCTAssertEqual(ArchiveFileDetector.missingSplitVolumes(for: part1), ["set.7z.002"])

        let part2 = tempDir.appendingPathComponent("set.7z.002")
        try Data("b".utf8).write(to: part2)
        XCTAssertEqual(ArchiveFileDetector.missingSplitVolumes(for: part1), [])
    }

    func testZipPreviewReaderWithoutExtracting() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("ArchivePreviewTest-\(UUID().uuidString)")
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let sampleFile = tempDir.appendingPathComponent("hello.txt")
        try Data("Hello Archive Quick Look".utf8).write(to: sampleFile)

        let zipURL = tempDir.appendingPathComponent("sample.zip")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        proc.arguments = ["-q", zipURL.path, "hello.txt"]
        proc.currentDirectoryURL = tempDir
        try proc.run()
        proc.waitUntilExit()
        XCTAssertEqual(proc.terminationStatus, 0)

        let inspection = try ArchivePreviewReader.inspect(url: zipURL)
        XCTAssertEqual(inspection.formatName, "ZIP Archive")
        XCTAssertEqual(inspection.entryCount, 1)
        XCTAssertEqual(inspection.entries.first?.path, "hello.txt")
        XCTAssertEqual(inspection.entries.first?.size, 24)
        XCTAssertFalse(inspection.isEncrypted)
    }

    func testKeychainPasswordStoreRoundTrip() {
        let testService = "com.archive.macos.passwords.tests.\(UUID().uuidString)"
        defer { KeychainPasswordStore.clearAll(service: testService) }

        let archiveURL = URL(fileURLWithPath: "/tmp/secret-backup.7z")
        XCTAssertTrue(KeychainPasswordStore.savePassword("s3cr3t!", for: archiveURL, service: testService))
        XCTAssertEqual(KeychainPasswordStore.password(for: archiveURL, service: testService), "s3cr3t!")

        // Filename fallback when moved to another folder
        let movedURL = URL(fileURLWithPath: "/var/tmp/secret-backup.7z")
        XCTAssertEqual(KeychainPasswordStore.password(for: movedURL, service: testService), "s3cr3t!")

        let entries = KeychainPasswordStore.listSavedEntries(service: testService)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.archiveName, "secret-backup.7z")

        XCTAssertTrue(KeychainPasswordStore.deletePassword(forAccount: archiveURL.standardizedFileURL.path, service: testService))
        XCTAssertNil(KeychainPasswordStore.password(for: archiveURL, service: testService))
    }

    func testReadOnlyDirectoriesMadeWritableForMoveAndCleanup() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("ArchiveFileSystemTests-\(UUID().uuidString)")
        let staging = root.appendingPathComponent("staging")
        let outer = staging.appendingPathComponent("RUNE")
        let inner = outer.appendingPathComponent("Steam")
        let file = inner.appendingPathComponent("emu.ini")
        let dest = root.appendingPathComponent("RUNE")

        defer { ArchiveFileSystem.removeItemEnsuringWritable(at: root) }

        try fm.createDirectory(at: inner, withIntermediateDirectories: true)
        try Data("ok".utf8).write(to: file)
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: inner.path)
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: outer.path)

        ArchiveFileSystem.ensureDirectoriesWritable(under: staging)
        try fm.moveItem(at: outer, to: dest)
        XCTAssertTrue(fm.fileExists(atPath: dest.appendingPathComponent("Steam/emu.ini").path))

        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dest.appendingPathComponent("Steam").path)
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dest.path)
        ArchiveFileSystem.removeItemEnsuringWritable(at: dest)
        XCTAssertFalse(fm.fileExists(atPath: dest.path))
    }
}
