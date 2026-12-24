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
    }

    func testArchiveFileDetectorAndMultiVolume() {
        XCTAssertTrue(ArchiveFileDetector.isArchive(URL(fileURLWithPath: "/tmp/bundle.tar.gz")))
        XCTAssertTrue(ArchiveFileDetector.isArchive(URL(fileURLWithPath: "/tmp/game.7z")))
        XCTAssertFalse(ArchiveFileDetector.isArchive(URL(fileURLWithPath: "/tmp/readme.txt")))

        XCTAssertEqual(ArchiveFileDetector.strippedArchiveName(for: URL(fileURLWithPath: "/tmp/foo.tar.zst")), "foo")
        XCTAssertEqual(ArchiveFileDetector.strippedArchiveName(for: URL(fileURLWithPath: "/tmp/bar.zip")), "bar")

        let parts = [
            URL(fileURLWithPath: "/tmp/backup.z01"),
            URL(fileURLWithPath: "/tmp/backup.zip"),
            URL(fileURLWithPath: "/tmp/data.001"),
            URL(fileURLWithPath: "/tmp/data.002"),
        ]
        let primary = ArchiveFileDetector.primaryVolumes(from: parts).map(\.lastPathComponent)
        XCTAssertEqual(primary, ["backup.zip", "data.001"])
    }
}
