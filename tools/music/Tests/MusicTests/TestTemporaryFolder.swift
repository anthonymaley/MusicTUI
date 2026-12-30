import Foundation
import XCTest

/// One temporary folder for a whole test run, removed when the run ends.
///
/// The tests used to leave their files in the user's shared temporary folder:
/// hundreds of thousands of them on one Mac by 2026-12-25, which every other
/// program using that folder pays for.
enum TestTemporaryFolder {
    /// Made by `mkdtemp`: a new, private folder that is certainly this run's own.
    static let url: URL = {
        var template = Array((Foundation.NSTemporaryDirectory() + "musictui-tests-XXXXXX").utf8CString)
        guard mkdtemp(&template) != nil else {
            fatalError("no temporary folder for the tests: \(String(cString: strerror(errno)))")
        }
        let path = template.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        let url = URL(fileURLWithPath: path, isDirectory: true)
        atexit { autoreleasepool { TestTemporaryFolder.remove() } }
        return url
    }()

    /// Best effort: a crashed or killed run leaves its one folder behind. A
    /// test that makes a folder unwritable restores it itself.
    private static func remove() {
        do { try FileManager.default.removeItem(at: url) } catch {
            FileHandle.standardError.write(Data("test folder not removed: \(error)\n".utf8))
        }
    }
}

/// Stands in for Foundation's function everywhere in this test target.
/// Ends in "/", like Foundation's own.
func NSTemporaryDirectory() -> String { TestTemporaryFolder.url.path + "/" }

final class TestTemporaryFolderTests: XCTestCase {
    func testTheTestsUseTheRunsOwnFolder() {
        let shared = Foundation.NSTemporaryDirectory()
        XCTAssertTrue(NSTemporaryDirectory().hasPrefix(shared + "musictui-tests-"))
        XCTAssertTrue(NSTemporaryDirectory().hasSuffix("/"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: TestTemporaryFolder.url.path))
    }

    /// Nothing can stand in for the `temporaryDirectory` properties, and
    /// Foundation's own function is the shared folder: no test may use either.
    func testNoTestAsksForTheSharedFolder() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let own = URL(fileURLWithPath: #filePath).lastPathComponent
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" && $0.lastPathComponent != own }
        XCTAssertGreaterThan(files.count, 100, "the scan lost its files")
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for banned in [".temporaryDirectory", "Foundation.NSTemporaryDirectory"] {
                XCTAssertFalse(text.contains(banned), "\(file.lastPathComponent): \(banned)")
            }
        }
    }
}
