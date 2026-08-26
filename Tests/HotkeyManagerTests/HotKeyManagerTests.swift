import Carbon
import XCTest
@testable import HotkeyManager

@MainActor
final class HotKeyManagerTests: XCTestCase {
    private final class Backend {
        var failingKeyCodes: Set<UInt32> = []
        var activeKeyCodes: Set<UInt32> = []
        var registerCallCount = 0
        var unregisterCallCount = 0
        private var nextReference = 1
        private var keyCodeByReference: [EventHotKeyRef: UInt32] = [:]

        func register(keyCode: UInt32, modifiers: UInt32, id: UInt32) -> (OSStatus, EventHotKeyRef?) {
            registerCallCount += 1
            guard !failingKeyCodes.contains(keyCode) else { return (OSStatus(-1), nil) }
            let reference = EventHotKeyRef(bitPattern: nextReference)!
            nextReference += 1
            keyCodeByReference[reference] = keyCode
            activeKeyCodes.insert(keyCode)
            return (noErr, reference)
        }

        func unregister(_ reference: EventHotKeyRef) -> OSStatus {
            unregisterCallCount += 1
            if let keyCode = keyCodeByReference.removeValue(forKey: reference) {
                activeKeyCodes.remove(keyCode)
            }
            return noErr
        }
    }

    private func makeManager(backend: Backend) -> HotKeyManager {
        HotKeyManager(
            registerImplementation: backend.register,
            unregisterImplementation: backend.unregister
        )
    }

    private func registration(keyCode: UInt32, id: UInt32 = 1) -> HotKeyManager.Registration {
        HotKeyManager.Registration(keyCode: keyCode, modifiers: UInt32(cmdKey), id: id, handler: {})
    }

    func testRecordingResumeDoesNotOverrideUserPause() {
        let backend = Backend()
        let manager = makeManager(backend: backend)
        XCTAssertTrue(manager.replaceAll(with: [registration(keyCode: 1)]).succeeded)

        manager.suspend(for: .recording)
        manager.suspend(for: .user)
        XCTAssertTrue(manager.isSuspended)
        XCTAssertTrue(backend.activeKeyCodes.isEmpty)

        XCTAssertTrue(manager.resume(for: .recording).isEmpty)
        XCTAssertTrue(manager.isSuspended)
        XCTAssertTrue(backend.activeKeyCodes.isEmpty)

        XCTAssertTrue(manager.resume(for: .user).isEmpty)
        XCTAssertFalse(manager.isSuspended)
        XCTAssertEqual(backend.activeKeyCodes, [1])
    }

    func testFailedReplacementRollsBackLastSuccessfulConfiguration() {
        let backend = Backend()
        let manager = makeManager(backend: backend)
        XCTAssertTrue(manager.replaceAll(with: [registration(keyCode: 1)]).succeeded)

        backend.failingKeyCodes = [2]
        let result = manager.replaceAll(with: [registration(keyCode: 2)])

        XCTAssertEqual(result.failedIDs, [1])
        XCTAssertTrue(result.rollbackFailedIDs.isEmpty)
        XCTAssertEqual(backend.activeKeyCodes, [1])
    }

    func testDeferredReplacementAlsoRollsBackWhenResumed() {
        let backend = Backend()
        let manager = makeManager(backend: backend)
        XCTAssertTrue(manager.replaceAll(with: [registration(keyCode: 1)]).succeeded)
        manager.suspend(for: .user)

        backend.failingKeyCodes = [2]
        XCTAssertTrue(manager.replaceAll(with: [registration(keyCode: 2)]).succeeded)
        XCTAssertEqual(manager.resume(for: .user), [1])

        XCTAssertFalse(manager.isSuspended)
        XCTAssertEqual(backend.activeKeyCodes, [1])
    }
}
