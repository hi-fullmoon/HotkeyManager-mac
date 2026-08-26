import Foundation
import XCTest
@testable import HotkeyManager

final class ConfigWatcherTests: XCTestCase {
    func testReloadsWhenDeletedFileReappears() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("HotkeyManagerWatcherTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        let fileURL = directory.appendingPathComponent("config.json")
        try Data(#"{"hotkeys":[]}"#.utf8).write(to: fileURL)

        let deletionObserved = expectation(description: "删除事件触发重载")
        let recreationObserved = expectation(description: "文件恢复后再次触发重载")
        var sawDeletion = false
        let watcher = ConfigWatcher(fileURL: fileURL) {
            if FileManager.default.fileExists(atPath: fileURL.path) {
                if sawDeletion { recreationObserved.fulfill() }
            } else if !sawDeletion {
                sawDeletion = true
                deletionObserved.fulfill()
            }
        }
        watcher.start()
        try FileManager.default.removeItem(at: fileURL)
        wait(for: [deletionObserved], timeout: 2)

        try Data(#"{"hotkeys":[]}"#.utf8).write(to: fileURL)
        wait(for: [recreationObserved], timeout: 2)
        watcher.stop()
    }
}
