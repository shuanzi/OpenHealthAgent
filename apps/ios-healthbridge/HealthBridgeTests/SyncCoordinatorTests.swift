import HealthKit
import XCTest
@testable import HealthBridge

final class SyncCoordinatorTests: XCTestCase {
    private let configuration = PairingConfiguration(
        serverURL: URL(string: "http://192.168.1.20:8000")!,
        deviceID: "iphone-1"
    )

    func testMissingPairingFailsBeforeHealthKitReadOrUpload() async {
        let calls = SyncCallRecorder()
        let coordinator = makeCoordinator(pairing: nil, calls: calls)

        let state = await coordinator.sync(trigger: .manual)

        XCTAssertEqual(state.errorCategory, .pairing)
        XCTAssertEqual(state.errorText, "请先完成本地 Server 配对")
        let snapshot = await calls.snapshot()
        XCTAssertEqual(snapshot, .init())
    }

    func testMissingSecretFailsBeforeHealthKitReadOrUpload() async {
        let calls = SyncCallRecorder()
        let coordinator = makeCoordinator(secret: nil, calls: calls)

        let state = await coordinator.sync(trigger: .foreground)

        XCTAssertEqual(state.errorCategory, .pairing)
        let snapshot = await calls.snapshot()
        XCTAssertEqual(snapshot, .init())
    }

    func testPausedSyncBlocksReadsAndUploads() async {
        let calls = SyncCallRecorder()
        let coordinator = makeCoordinator(calls: calls, localPending: 4)
        coordinator.setPaused(true)

        let state = await coordinator.sync(trigger: .networkRestored)

        XCTAssertTrue(state.isPaused)
        XCTAssertEqual(state.localPendingCount, 4)
        XCTAssertFalse(state.serverStatusIsCurrent)
        let snapshot = await calls.snapshot()
        XCTAssertEqual(snapshot, .init())
    }

    func testPauseAfterBlockedCollectionFailurePreventsRemoteUploadAndKeepsHealthDataError() async {
        let gate = SyncGate()
        let calls = SyncCallRecorder()
        let coordinator = makeCoordinator(
            calls: calls,
            gate: gate,
            collectError: HKError(.errorHealthDataRestricted)
        )
        let syncing = Task { await coordinator.sync(trigger: .manual) }
        await gate.waitUntilEntered()

        coordinator.setPaused(true)
        await gate.open()
        let state = await syncing.value

        let snapshot = await calls.snapshot()
        XCTAssertTrue(state.isPaused)
        XCTAssertEqual(state.errorCategory, .healthData)
        XCTAssertEqual(snapshot.collectCount, 1)
        XCTAssertEqual(snapshot.remoteCount, 0)
        XCTAssertNil(state.lastSuccessAt)
    }

    func testPauseDuringRemoteCancellationRemainsVisibleAfterSyncFinishes() async {
        let remoteGate = SyncGate()
        let calls = SyncCallRecorder()
        let coordinator = makeCoordinator(
            calls: calls,
            remoteGate: remoteGate,
            remoteError: CancellationError()
        )
        let syncing = Task { await coordinator.sync(trigger: .manual) }
        await remoteGate.waitUntilEntered()

        coordinator.setPaused(true)
        await remoteGate.open()
        let state = await syncing.value
        let snapshot = await calls.snapshot()

        XCTAssertTrue(state.isPaused)
        XCTAssertFalse(state.isSyncing)
        XCTAssertEqual(snapshot, .init(collectCount: 1, remoteCount: 1))
    }

    func testForegroundManualAndNetworkRestoredTriggersReachRemoteBoundary() async {
        let calls = SyncCallRecorder()
        let coordinator = makeCoordinator(calls: calls)

        _ = await coordinator.sync(trigger: .foreground)
        _ = await coordinator.sync(trigger: .manual)
        _ = await coordinator.sync(trigger: .networkRestored)

        let snapshot = await calls.snapshot()
        XCTAssertEqual(snapshot, .init(collectCount: 3, remoteCount: 3))
        let triggers = await calls.remoteTriggers()
        XCTAssertEqual(triggers, [.foreground, .manual, .networkRestored])
    }

    func testConcurrentTriggersAreCoalescedIntoSinglePass() async {
        let gate = SyncGate()
        let calls = SyncCallRecorder()
        let coordinator = makeCoordinator(calls: calls, gate: gate)

        let first = Task { await coordinator.sync(trigger: .foreground) }
        await gate.waitUntilEntered()
        let others = (0..<8).map { _ in
            Task { await coordinator.sync(trigger: .manual) }
        }
        for task in others { _ = await task.value }
        await gate.open()
        _ = await first.value

        let snapshot = await calls.snapshot()
        XCTAssertEqual(snapshot, .init(collectCount: 1, remoteCount: 1))
    }

    func testLocalPendingAndServerBacklogRemainDistinct() async {
        let calls = SyncCallRecorder()
        let coordinator = makeCoordinator(
            calls: calls,
            localPending: 7,
            serverBacklog: 3
        )

        let state = await coordinator.sync(trigger: .manual)

        XCTAssertEqual(state.localPendingCount, 7)
        XCTAssertEqual(state.serverProcessingBacklogCount, 3)
        XCTAssertEqual(state.serverStatus, "ok")
        XCTAssertFalse(state.isSyncing)
        XCTAssertEqual(
            state.lastSuccessAt,
            ISO8601DateFormatter().date(from: "2026-07-12T10:00:00Z")
        )
    }

    func testTerminalUploadFailureIsNotClearedAndDoesNotAdvanceLastSuccess() async {
        let calls = SyncCallRecorder()
        let previousSuccess = Date(timeIntervalSince1970: 100)
        let coordinator = makeCoordinator(
            initialState: SyncViewState(lastSuccessAt: previousSuccess),
            calls: calls,
            remoteError: HealthServerClientError(category: .conflict, isRetryable: false)
        )

        let state = await coordinator.sync(
            trigger: .manual,
            now: Date(timeIntervalSince1970: 999)
        )

        XCTAssertEqual(state.errorCategory, .conflict)
        XCTAssertEqual(state.lastSuccessAt, previousSuccess)
    }

    func testClientFailureIsMappedToBoundedSanitizedCategory() async {
        let calls = SyncCallRecorder()
        let coordinator = makeCoordinator(
            calls: calls,
            remoteError: HealthServerClientError(category: .network, isRetryable: true)
        )

        let state = await coordinator.sync(trigger: .manual)

        XCTAssertEqual(state.errorCategory, .network)
        XCTAssertEqual(state.errorText, "无法连接本地 Server，请检查同一网络")
        XCTAssertFalse(state.errorText?.contains("device-secret") == true)
    }

    func testRawHealthKitCollectionFailureKeepsHealthDataAfterRemoteSuccess() async {
        let calls = SyncCallRecorder()
        let coordinator = makeCoordinator(
            calls: calls,
            localPending: 7,
            serverBacklog: 3,
            collectError: HKError(.errorHealthDataRestricted)
        )

        let state = await coordinator.sync(trigger: .manual)

        XCTAssertEqual(state.errorCategory, .healthData)
        XCTAssertEqual(state.errorText, "无法读取健康数据，请检查 Health 设置")
        XCTAssertEqual(state.localPendingCount, 7)
        XCTAssertEqual(state.serverProcessingBacklogCount, 3)
        XCTAssertEqual(state.serverStatus, "ok")
        XCTAssertEqual(
            state.lastSuccessAt,
            ISO8601DateFormatter().date(from: "2026-07-12T10:00:00Z")
        )
        let snapshot = await calls.snapshot()
        XCTAssertEqual(snapshot.collectCount, 1)
        XCTAssertEqual(snapshot.remoteCount, 1)
    }

    func testProductionLikeCollectionMappingFailureMapsToHealthData() async {
        let calls = SyncCallRecorder()
        let coordinator = makeCoordinator(
            calls: calls,
            collectError: HealthPayloadMappingError.unsupportedQuantityType("private-type")
        )

        let state = await coordinator.sync(trigger: .manual)

        XCTAssertEqual(state.errorCategory, .healthData)
        XCTAssertFalse(state.errorText?.contains("private-type") == true)
        let snapshot = await calls.snapshot()
        XCTAssertEqual(snapshot.remoteCount, 1)
    }

    func testRemoteFailureOverridesHealthDataCollectionFailure() async {
        let calls = SyncCallRecorder()
        let coordinator = makeCoordinator(
            calls: calls,
            collectError: HKError(.errorHealthDataRestricted),
            remoteError: HealthServerClientError(category: .network, isRetryable: true)
        )

        let state = await coordinator.sync(trigger: .manual)

        XCTAssertEqual(state.errorCategory, .network)
        let snapshot = await calls.snapshot()
        XCTAssertEqual(snapshot, .init(collectCount: 1, remoteCount: 1))
    }

    func testUnknownRemoteFailureRemainsUnknown() async {
        let calls = SyncCallRecorder()
        let coordinator = makeCoordinator(
            calls: calls,
            remoteError: SyncCoordinatorTestError.unexpectedRemoteFailure
        )

        let state = await coordinator.sync(trigger: .manual)

        XCTAssertEqual(state.errorCategory, .unknown)
        let snapshot = await calls.snapshot()
        XCTAssertEqual(snapshot, .init(collectCount: 1, remoteCount: 1))
    }

    func testCollectionCancellationDoesNotSetErrorOrStartRemoteSync() async {
        let calls = SyncCallRecorder()
        let coordinator = makeCoordinator(
            calls: calls,
            collectError: CancellationError()
        )

        let state = await coordinator.sync(trigger: .manual)

        XCTAssertNil(state.errorCategory)
        XCTAssertFalse(state.isSyncing)
        let snapshot = await calls.snapshot()
        XCTAssertEqual(snapshot, .init(collectCount: 1, remoteCount: 0))
    }

    func testPauseDuringBlockedCollectionCancellationRefreshesStateAndBlocksNextSync() async {
        let gate = SyncGate()
        let calls = SyncCallRecorder()
        let coordinator = makeCoordinator(
            calls: calls,
            gate: gate,
            collectError: CancellationError()
        )
        let syncing = Task { await coordinator.sync(trigger: .manual) }
        await gate.waitUntilEntered()

        coordinator.setPaused(true)
        await gate.open()
        let cancelledState = await syncing.value
        let subsequentState = await coordinator.sync(trigger: .networkRestored)
        let snapshot = await calls.snapshot()

        XCTAssertTrue(cancelledState.isPaused)
        XCTAssertFalse(cancelledState.isSyncing)
        XCTAssertTrue(subsequentState.isPaused)
        XCTAssertEqual(snapshot, .init(collectCount: 1, remoteCount: 0))
    }

    private func makeCoordinator(
        initialState: SyncViewState = SyncViewState(),
        pairing: PairingConfiguration? = PairingConfiguration(
            serverURL: URL(string: "http://192.168.1.20:8000")!,
            deviceID: "iphone-1"
        ),
        secret: Data? = Data("device-secret".utf8),
        calls: SyncCallRecorder,
        gate: SyncGate? = nil,
        remoteGate: SyncGate? = nil,
        localPending: Int = 0,
        serverBacklog: Int = 0,
        collectError: Error? = nil,
        remoteError: Error? = nil
    ) -> SyncCoordinator {
        SyncCoordinator(
            initialState: initialState,
            loadPairing: { pairing },
            loadSecret: { _ in secret },
            collect: { _, _ in
                await calls.recordCollect()
                if let gate { await gate.enter() }
                if let collectError { throw collectError }
            },
            synchronizeRemote: { _, _, trigger in
                await calls.recordRemote(trigger: trigger)
                if let remoteGate { await remoteGate.enter() }
                if let remoteError { throw remoteError }
                return ServerSyncStatus(
                    deviceID: "iphone-1",
                    lastBatchAt: nil,
                    lastSuccessAt: "2026-07-12T10:00:00Z",
                    serverProcessingBacklogCount: serverBacklog,
                    serverStatus: "ok"
                )
            },
            localPendingCount: { localPending }
        )
    }
}

private enum SyncCoordinatorTestError: Error {
    case unexpectedRemoteFailure
}

private struct SyncCallSnapshot: Equatable {
    var collectCount = 0
    var remoteCount = 0
}

private actor SyncCallRecorder {
    private var value = SyncCallSnapshot()
    private var triggers: [SyncTrigger] = []

    func recordCollect() { value.collectCount += 1 }
    func recordRemote(trigger: SyncTrigger) {
        value.remoteCount += 1
        triggers.append(trigger)
    }
    func snapshot() -> SyncCallSnapshot { value }
    func remoteTriggers() -> [SyncTrigger] { triggers }
}

private actor SyncGate {
    private var entered = false
    private var isOpen = false
    private var enteredContinuations: [CheckedContinuation<Void, Never>] = []
    private var openContinuations: [CheckedContinuation<Void, Never>] = []

    func enter() async {
        entered = true
        enteredContinuations.forEach { $0.resume() }
        enteredContinuations.removeAll()
        guard !isOpen else { return }
        await withCheckedContinuation { openContinuations.append($0) }
    }

    func waitUntilEntered() async {
        guard !entered else { return }
        await withCheckedContinuation { enteredContinuations.append($0) }
    }

    func open() {
        isOpen = true
        openContinuations.forEach { $0.resume() }
        openContinuations.removeAll()
    }
}
