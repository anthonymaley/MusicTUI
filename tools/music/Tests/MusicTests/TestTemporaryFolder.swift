import Foundation
import XCTest

/// One temporary folder for a whole test run, removed when the run ends.
///
/// The tests used to leave their files in the user's shared temporary folder:
/// hundreds of thousands of them on one Mac by 2026-12-25, which every other
/// program using that folder pays for.
enum TestTemporaryFolder {
    static let url = URL(fileURLWithPath: path, isDirectory: true)

    /// Ends in "/", like Foundation's own.
    static let path: String = {
        let path = Foundation.NSTemporaryDirectory()
            + "musictui-tests-\(getpid())-\(UUID().uuidString.prefix(8))/"
        do {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            fatalError("no temporary folder for the tests: \(error)")
        }
        atexit { TestTemporaryFolder.remove() }
        return path
    }()

    private static func remove() {
        let files = FileManager.default
        if (try? files.removeItem(atPath: path)) != nil { return }
        // A test may have left a folder it made unwritable on purpose.
        for case let item as String in files.enumerator(atPath: path) ?? .init() {
            var isFolder: ObjCBool = false
            let full = path + item
            if (try? files.destinationOfSymbolicLink(atPath: full)) == nil,
               files.fileExists(atPath: full, isDirectory: &isFolder), isFolder.boolValue {
                chmod(full, 0o700)
            }
        }
        try? files.removeItem(atPath: path)
    }
}

/// Stands in for Foundation's function everywhere in this test target.
func NSTemporaryDirectory() -> String { TestTemporaryFolder.path }

final class TestTemporaryFolderTests: XCTestCase {
    func testTheTestsUseTheRunsOwnFolder() {
        let shared = Foundation.NSTemporaryDirectory()
        XCTAssertTrue(NSTemporaryDirectory().hasPrefix(shared + "musictui-tests-"))
        XCTAssertTrue(NSTemporaryDirectory().hasSuffix("/"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: TestTemporaryFolder.url.path))
    }

    /// Nothing can stand in for this property, so no test may use it.
    func testNoTestAsksForTheSharedFolder() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let banned = "FileManager.default" + ".temporaryDirectory"
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThan(files.count, 100, "the scan lost its files")
        for file in files {
            XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains(banned), file.lastPathComponent)
        }
    }
}
