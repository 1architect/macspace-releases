import Darwin
import Foundation
import MacSpacePlatform
import XCTest
@testable import MacSpaceApp

final class UserDataScannerTests: XCTestCase {
    func testScanPublishesMeasuredBytesBeforeItFinishes() throws {
        let root = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let contents = Data(repeating: 7, count: 4096)
        for index in 0..<256 { try contents.write(to: root.appendingPathComponent("file-\(index)")) }

        var partialBytes: [UInt64] = []
        let finished = try FileTreeMap.scan(root.path) { partial in
            partialBytes.append(partial.items.reduce(0) { $0 + $1.bytes })
        }
        let finalBytes = finished.items.reduce(UInt64(0)) { $0 + $1.bytes }
        let first = try XCTUnwrap(partialBytes.first)
        XCTAssertGreaterThan(first, 0)
        XCTAssertLessThan(first, finalBytes)
        XCTAssertEqual(partialBytes, partialBytes.sorted())
    }
    func testGroupsNestedFilesWithoutFollowingLinksAndCountsHardLinksOnce() throws {
        let root = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("file")
        try Data(repeating: 7, count: 16_384).write(to: file)
        try FileManager.default.linkItem(at: file, to: folder.appendingPathComponent("hardlink"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: folder)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("empty"), withIntermediateDirectories: true)

        let scan = try UserDataScanner.scan(root.path)
        XCTAssertEqual(Set(scan.items.map(\.name)), ["folder", "empty"])
        let bytes = try XCTUnwrap(scan.items.first(where: { $0.name == "folder" })?.bytes)
        XCTAssertGreaterThan(bytes, 0)
        XCTAssertEqual(scan.bytes, bytes)
        XCTAssertEqual(try UserDataScanner.scan(folder.path).bytes, bytes)
        XCTAssertFalse(scan.incomplete)
    }

    func testMissingOrLinkedRootIsIncomplete() throws {
        let root = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)
        XCTAssertTrue(try UserDataScanner.scan(link.path).incomplete)
        XCTAssertTrue(try UserDataScanner.scan(root.appendingPathComponent("missing").path).incomplete)
    }

    func testUnreadableFolderIsNotReportedAsComplete() throws {
        let root = try Fixtures.temporaryDirectory()
        defer { _ = chmod(root.path, 0o700); try? FileManager.default.removeItem(at: root) }
        XCTAssertEqual(chmod(root.path, 0), 0)
        XCTAssertTrue(try UserDataScanner.scan(root.path).incomplete)
    }

    func testAPFSClonesAreNotCountedTwice() throws {
        let root = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("original")
        let clone = root.appendingPathComponent("clone")
        try Data(repeating: 7, count: 1_048_576).write(to: original)
        let before = try UserDataScanner.scan(root.path).bytes
        guard clonefile(original.path, clone.path, 0) == 0 else { throw XCTSkip("The temporary volume does not support APFS clones") }
        let after = try UserDataScanner.scan(root.path).bytes
        XCTAssertEqual(after, before, "Cloned blocks are shared, not additional disk usage")
    }
}
