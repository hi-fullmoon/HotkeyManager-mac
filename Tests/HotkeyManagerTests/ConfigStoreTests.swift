import Foundation
import XCTest
@testable import HotkeyManager

final class ConfigStoreTests: XCTestCase {
    private func makeStore() throws -> (ConfigStore, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("HotkeyManagerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return (ConfigStore(fileURL: directory.appendingPathComponent("config.json")), directory)
    }

    func testSaveAndLoadRoundTrip() throws {
        let (store, _) = try makeStore()
        var entry = HotkeyEntry()
        entry.key = "cmd+1"
        entry.bundleId = "com.example.App"
        var config = AppConfig()
        config.hotkeys = [entry]

        XCTAssertTrue(store.save(config))
        XCTAssertEqual(store.load(), config)
    }

    func testInvalidJSONDoesNotProduceEmptyConfiguration() throws {
        let (store, _) = try makeStore()
        try Data("{ invalid".utf8).write(to: store.fileURL)

        XCTAssertNil(store.load())
    }

    func testDefaultTemplateIsValid() throws {
        let decoded = try JSONDecoder().decode(AppConfig.self, from: Data(ConfigStore.defaultTemplate.utf8))

        XCTAssertTrue(decoded.hotkeys.isEmpty)
        XCTAssertTrue(decoded.validationIssues().isEmpty)
    }

    func testRepositoryTemplateMatchesBuiltInTemplate() throws {
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let repositoryData = try Data(contentsOf: repositoryRoot.appendingPathComponent("config.json"))
        let repositoryConfig = try JSONDecoder().decode(AppConfig.self, from: repositoryData)
        let builtInConfig = try JSONDecoder().decode(
            AppConfig.self,
            from: Data(ConfigStore.defaultTemplate.utf8)
        )

        XCTAssertEqual(repositoryConfig, builtInConfig)
    }

    func testMissingSchemaFieldsAreRejected() throws {
        let (store, _) = try makeStore()

        try Data(#"{}"#.utf8).write(to: store.fileURL)
        XCTAssertNil(store.load())

        try Data(#"{"hotkeys":[{"key":"cmd+1"}]}"#.utf8).write(to: store.fileURL)
        XCTAssertNil(store.load())
    }

    func testInvalidAndDuplicateEntriesAreRejected() throws {
        let (store, _) = try makeStore()
        let json = #"""
        {
          "hotkeys": [
            { "key": "cmd+1", "bundleId": "com.example.App" },
            { "key": "command+d1", "bundleId": "com.example.App" },
            { "key": "not-a-key", "bundleId": "" }
          ]
        }
        """#
        try Data(json.utf8).write(to: store.fileURL)

        XCTAssertThrowsError(try store.loadValidated()) { error in
            guard case ConfigStore.LoadError.invalidConfiguration(let issues) = error else {
                return XCTFail("预期配置校验错误，实际为 \(error)")
            }
            XCTAssertTrue(issues.contains(.duplicateBundleId(index: 1, bundleId: "com.example.App")))
            XCTAssertTrue(issues.contains(.duplicateHotkey(index: 1, key: "⌘1")))
            XCTAssertTrue(issues.contains(.emptyBundleId(index: 2)))
            XCTAssertTrue(issues.contains(.invalidHotkey(index: 2, key: "not-a-key")))
        }
    }

    func testEmptyHotkeyPlaceholderRemainsValid() {
        var entry = HotkeyEntry()
        entry.bundleId = "com.example.App"
        var config = AppConfig()
        config.hotkeys = [entry]

        XCTAssertTrue(config.validationIssues().isEmpty)
    }
}
