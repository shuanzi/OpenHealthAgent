import XCTest
#if DEBUG
import CryptoKit
import RelaySecurity
#endif
@testable import HealthBridge

final class AppModelTests: XCTestCase {
    @MainActor
    func testBackgroundEligibilityUsesLocalPersonalPairingAndAllSelectedCoreAuthorization() {
        for restriction in ["eligible", "unavailable", "direct", "synthetic", "unpaired", "paused", "removal", "authorization"] {
            let state = SyncViewState(isPaired: restriction != "unpaired", isPaused: restriction == "paused",
                authorizationStates: restriction == "authorization" ? [:] : [.sleep: .requested],
                isRelay: restriction != "direct", relayDataMode: restriction == "synthetic" ? .synthetic : .personal)
            let coordinator = SyncCoordinator(initialState: state, loadPairing: { nil }, loadSecret: { _ in nil },
                collect: { _, _ in }, synchronizeRemote: { _, _, _ in throw CancellationError() }, localPendingCount: { 0 })
            let model = AppModel(coordinator: coordinator, initialState: state, selectedGroups: [.sleep],
                authorizationRequest: { _ in [:] }, selectionSave: { _ in }, pairingValidate: { _, _ in },
                pairingCommit: { _, _ in }, retryFailedItems: {}, pendingRemoval: { restriction == "removal" },
                isAvailable: restriction != "unavailable")
            XCTAssertEqual(model.isBackgroundRelayEligible, restriction == "eligible", restriction)
        }
    }

    @MainActor
    func testBackgroundResidualWorkIncludesUploadsAndWatermarkButNotA2Alone() {
        for (pending, uploads, awaiting, expected) in [(0, 0, 0, false), (399, 0, 399, false),
            (400, 0, 400, true), (1, 1, 0, true)] {
            let state = SyncViewState(localPendingCount: pending, relayPendingUpload: uploads, relayAwaitingMac: awaiting)
            let model = makeModel(selectedGroups: [.sleep], recorder: AppModelRecorder(), initialState: state)
            XCTAssertEqual(model.hasBackgroundResidualWork, expected)
        }
    }

    @MainActor
    func testDirectPairingDoesNotOfferEnhancedAuthorizationAndKeepsCoreSyncAvailable() async {
        let recorder = AppModelRecorder()
        let model = makeModel(selectedGroups: [.sleep], recorder: recorder,
                              initialState: .init(isPaired: true, authorizationStates: [.sleep: .requested]))

        XCTAssertFalse(model.supportsOptionalEnhancedRead)
        let enabled = await model.setOptionalEnhancedEnabled(true)
        await model.syncOnForeground()

        XCTAssertFalse(enabled)
        XCTAssertEqual(model.selectedGroups, [.sleep])
        XCTAssertTrue(recorder.snapshot().authorizationRequests.isEmpty)
        XCTAssertEqual(recorder.snapshot().collectCount, 1)
    }

    func testEnhancedSelectionIsOffForNewAndExistingSelectionsAndSurvivesRestart() throws {
        let defaults = try makeDefaults()
        let store = HealthSelectionStore(userDefaults: defaults)
        XCTAssertEqual(store.selectedGroups(), HealthDataGroup.coreGroups)
        try store.saveSelectedGroups([.heart])
        XCTAssertEqual(store.selectedGroups(), [.heart])
        try store.saveSelectedGroups([.heart, .optionalEnhanced])
        let reloaded = HealthSelectionStore(userDefaults: defaults)
        XCTAssertEqual(reloaded.selectedGroups(), [.heart, .optionalEnhanced])
        reloaded.clear()
        XCTAssertEqual(store.selectedGroups(), HealthDataGroup.coreGroups)
    }

    #if DEBUG
    @MainActor
    func testRM5USBImportsPythonVectorOnlyOnceAndRejectsChangedBinding() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let fixture = root.appendingPathComponent("fixtures/rm5_usb_credential_v1.json")
        let vector = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fixture)) as? [String: Any])
        let header = try XCTUnwrap(vector["header"] as? [String: Any])
        let session = try XCTUnwrap(header["session"] as? String)
        let build = try XCTUnwrap(header["build_id"] as? String)
        let enrollment = String(decoding: try CanonicalJSON.encode(try XCTUnwrap(vector["enrollment"])), as: UTF8.self)
        let envelope = Data(try XCTUnwrap(vector["envelope"] as? String).utf8)
        let secret = try RelayEnvelope.unbase64(vector["credential"], length: 32)
        let key = try Curve25519.KeyAgreement.PrivateKey(
            rawRepresentation: RelayEnvelope.unbase64(vector["recipient_private"], length: 32))
        let now = Date(timeIntervalSince1970: try XCTUnwrap(vector["now"] as? Double))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        func run(_ caseSession: String = session, _ caseBuild: String = build, prepared: String = enrollment,
                 usedEnrollment: String = enrollment, when: Date = now, raw: Data = envelope,
                 receivingKey: Curve25519.KeyAgreement.PrivateKey = key, invalidate: Bool = false,
                 expectedOfferFingerprint: String? = nil, suppliedOfferFingerprint: String? = nil,
                 passes: Bool = false) throws {
            let url = directory.appendingPathComponent("rm5-\(caseSession)-credential.json")
            let challenge = RM5USBCredential(session: caseSession, build: caseBuild, directory: directory,
                                             expectedOfferFingerprint: expectedOfferFingerprint)
            if expectedOfferFingerprint != nil {
                XCTAssertNil(challenge.prepare(enrollment: prepared, offerFingerprint: nil, key: receivingKey))
                XCTAssertNil(challenge.prepare(enrollment: prepared, offerFingerprint: "different", key: receivingKey))
            }
            XCTAssertNotNil(challenge.prepare(enrollment: prepared, offerFingerprint: expectedOfferFingerprint,
                                              key: receivingKey))
            if invalidate { challenge.invalidate() }
            try raw.write(to: url)
            if passes {
                XCTAssertEqual(try challenge.consume(enrollment: usedEnrollment, offerFingerprint: suppliedOfferFingerprint,
                                                     now: when), secret)
            } else {
                XCTAssertThrowsError(try challenge.consume(enrollment: usedEnrollment,
                                                           offerFingerprint: suppliedOfferFingerprint, now: when))
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            XCTAssertNil(challenge.prepare(enrollment: prepared, offerFingerprint: expectedOfferFingerprint))
            try raw.write(to: url)
            XCTAssertThrowsError(try challenge.consume(enrollment: usedEnrollment,
                                                       offerFingerprint: expectedOfferFingerprint, now: when))
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        }
        try run(passes: true)
        try run(UUID().uuidString.lowercased())
        try run(session, UUID().uuidString.lowercased())
        try run(prepared: "different", usedEnrollment: "different")
        try run(usedEnrollment: "different")
        try run(when: now + 60) // Expired at the exact boundary.
        try run(when: now - 61) // Excessive valid-until interval.
        try run(raw: envelope + Data([10]))
        try run(receivingKey: .init())
        try run(invalidate: true)
        let fingerprint = String(repeating: "a", count: 64)
        try run(expectedOfferFingerprint: fingerprint, suppliedOfferFingerprint: fingerprint, passes: true)
        try run(expectedOfferFingerprint: fingerprint, suppliedOfferFingerprint: nil)
        try run(expectedOfferFingerprint: fingerprint, suppliedOfferFingerprint: String(repeating: "b", count: 64))
    }
    #endif

    @MainActor
    func testPauseAndResumeInvalidatePreviouslyFetchedServerCount() {
        let model = AppModel.uiTest(stateName: "status")
        XCTAssertTrue(model.syncState.serverStatusIsCurrent)
        model.setPaused(true)
        XCTAssertFalse(model.syncState.serverStatusIsCurrent)
        model.setPaused(false)
        XCTAssertFalse(model.syncState.serverStatusIsCurrent)
    }

    override func tearDown() {
        MockURLProtocol.handler = nil
        super.tearDown()
    }

    @MainActor
    func testSelectedGroupsAndRequestedStatesSurviveStoreRestart() async throws {
        let defaults = try makeDefaults()
        let first = HealthSelectionStore(userDefaults: defaults)
        try first.saveSelectedGroups([.sleep, .heart])
        first.markAuthorizationRequested([.sleep, .heart])

        let reloaded = HealthSelectionStore(userDefaults: defaults)

        XCTAssertEqual(reloaded.selectedGroups(), [.sleep, .heart])
        XCTAssertEqual(reloaded.authorizationStates()[.sleep], .requested)
        XCTAssertEqual(reloaded.authorizationStates()[.heart], .requested)
        XCTAssertEqual(reloaded.authorizationStates()[.activity], .notRequested)
    }

    func testAuthorizationRequestMergesHistoricalAndCurrentStatesAcrossRestart() async throws {
        let defaults = try makeDefaults()
        let store = HealthSelectionStore(userDefaults: defaults)
        store.markAuthorizationRequested([.activity])
        let recorder = AppModelRecorder()
        let requester = PersistedAuthorizationRequester(selectionStore: store) { groups in
            recorder.recordAuthorization(groups)
            return Dictionary(uniqueKeysWithValues: groups.map { ($0, .requested) })
        }

        let states = try await requester.request(groups: [.sleep])

        XCTAssertEqual(recorder.snapshot().authorizationRequests, [[.sleep]])
        XCTAssertEqual(states[.activity], .requested)
        XCTAssertEqual(states[.sleep], .requested)
        XCTAssertEqual(states[.heart], .notRequested)
        let reloaded = HealthSelectionStore(userDefaults: defaults)
        XCTAssertEqual(reloaded.authorizationStates(), states)
    }

    @MainActor
    func testAuthorizationPersistsAndRequestsExactlyTheSameSelectedGroups() async {
        let recorder = AppModelRecorder()
        let model = makeModel(
            selectedGroups: [.sleep, .body],
            recorder: recorder
        )

        await model.requestAuthorization()

        let snapshot = recorder.snapshot()
        XCTAssertEqual(snapshot.savedSelections, [[.sleep, .body]])
        XCTAssertEqual(snapshot.authorizationRequests, [[.sleep, .body]])
        XCTAssertEqual(model.selectedGroups, [.sleep, .body])
    }

    @MainActor
    func testCannotDeselectLastHealthDataGroup() async {
        let recorder = AppModelRecorder()
        let model = makeModel(selectedGroups: [.activity], recorder: recorder)

        model.setGroup(.activity, selected: false)

        XCTAssertEqual(model.selectedGroups, [.activity])
        let snapshot = recorder.snapshot()
        XCTAssertTrue(snapshot.savedSelections.isEmpty)
    }

    @MainActor
    func testCandidatePairingFailureDoesNotCommitPairingOrReadHealthKit() async {
        let recorder = AppModelRecorder()
        let model = makeModel(
            selectedGroups: [.sleep],
            recorder: recorder,
            validationError: HealthServerClientError(category: .pairing, isRetryable: false)
        )

        await model.savePairing(
            serverURL: "http://192.168.1.20:8000",
            deviceID: "iphone-1",
            secret: "candidate-secret"
        )

        let snapshot = recorder.snapshot()
        XCTAssertFalse(model.syncState.isPaired)
        XCTAssertEqual(snapshot.pairingValidations, 1)
        XCTAssertEqual(snapshot.pairingCommits, 0)
        XCTAssertEqual(snapshot.collectCount, 0)
        XCTAssertFalse(model.pairingValidationMessage?.contains("candidate-secret") == true)
    }

    @MainActor
    func testCandidatePairingNetworkFailureDoesNotCommitOrReadHealthKit() async {
        let recorder = AppModelRecorder()
        let model = makeModel(
            selectedGroups: [.sleep],
            recorder: recorder,
            validationError: HealthServerClientError(category: .network, isRetryable: true)
        )

        await model.savePairing(
            serverURL: "http://192.168.1.20:8000",
            deviceID: "iphone-1",
            secret: "candidate-secret"
        )

        let snapshot = recorder.snapshot()
        XCTAssertFalse(model.syncState.isPaired)
        XCTAssertEqual(snapshot.pairingValidations, 1)
        XCTAssertEqual(snapshot.pairingCommits, 0)
        XCTAssertEqual(snapshot.collectCount, 0)
    }

    @MainActor
    func testPairingBeforeAuthorizationStaysInOnboardingAndDoesNotCollect() async {
        let recorder = AppModelRecorder()
        let model = makeModel(selectedGroups: [.sleep], recorder: recorder)

        await model.savePairing(
            serverURL: "http://192.168.1.20:8000",
            deviceID: "iphone-1",
            secret: "candidate-secret"
        )

        let snapshot = recorder.snapshot()
        XCTAssertTrue(model.syncState.isPaired)
        XCTAssertFalse(model.isOnboardingComplete)
        XCTAssertEqual(snapshot.events, ["validate", "commit"])
        XCTAssertEqual(snapshot.collectCount, 0)
    }

    @MainActor
    func testAuthorizationAfterPairingCompletesOnboardingAndStartsCollection() async {
        let recorder = AppModelRecorder()
        let model = makeModel(
            selectedGroups: [.sleep],
            recorder: recorder,
            initialState: SyncViewState(isPaired: true)
        )

        await model.requestAuthorization()

        XCTAssertTrue(model.isOnboardingComplete)
        XCTAssertEqual(recorder.snapshot().events, ["authorize", "collect"])
    }

    @MainActor
    func testAuthorizationBeforePairingStartsCollectionOnlyAfterPairingCommit() async {
        let recorder = AppModelRecorder()
        let model = makeModel(selectedGroups: [.sleep], recorder: recorder)

        await model.requestAuthorization()
        XCTAssertFalse(model.isOnboardingComplete)
        XCTAssertEqual(recorder.snapshot().collectCount, 0)

        await model.savePairing(
            serverURL: "http://192.168.1.20:8000",
            deviceID: "iphone-1",
            secret: "candidate-secret"
        )

        XCTAssertTrue(model.isOnboardingComplete)
        XCTAssertEqual(
            recorder.snapshot().events,
            ["authorize", "validate", "commit", "collect"]
        )
    }

    @MainActor
    func testForegroundSyncBeforeSelectedAuthorizationDoesNotCollect() async {
        let recorder = AppModelRecorder()
        let model = makeModel(
            selectedGroups: [.sleep],
            recorder: recorder,
            initialState: SyncViewState(isPaired: true)
        )

        await model.syncOnForeground()

        XCTAssertEqual(recorder.snapshot().collectCount, 0)
    }

    @MainActor
    func testAddingUnrequestedSelectedGroupBlocksPairingAndForegroundCollectionUntilAllAreRequested() async {
        let recorder = AppModelRecorder()
        let model = makeModel(
            selectedGroups: [.sleep],
            recorder: recorder,
            initialState: SyncViewState(
                authorizationStates: [
                    .sleep: .requested,
                    .heart: .notRequested,
                ]
            )
        )
        model.setGroup(.heart, selected: true)

        await model.savePairing(
            serverURL: "http://192.168.1.20:8000",
            deviceID: "iphone-1",
            secret: "candidate-secret"
        )
        await model.syncOnForeground()

        XCTAssertFalse(model.isOnboardingComplete)
        XCTAssertEqual(recorder.snapshot().collectCount, 0)

        await model.requestAuthorization()

        XCTAssertTrue(model.isOnboardingComplete)
        XCTAssertEqual(recorder.snapshot().authorizationRequests, [[.sleep, .heart]])
        XCTAssertEqual(recorder.snapshot().collectCount, 1)
    }

    @MainActor
    func testPairingUpdateIsRejectedWhileSyncIsInProgress() async {
        let recorder = AppModelRecorder()
        let gate = AppModelCollectionGate()
        let requested = Dictionary(
            uniqueKeysWithValues: HealthDataGroup.allCases.map { ($0, AuthorizationGroupState.requested) }
        )
        let model = makeModel(
            selectedGroups: [.sleep],
            recorder: recorder,
            initialState: SyncViewState(isPaired: true, authorizationStates: requested),
            collectGate: gate
        )
        let syncing = Task { await model.syncNow() }
        await gate.waitUntilEntered()

        XCTAssertTrue(model.isBusy)
        XCTAssertTrue(model.syncState.isSyncing)
        XCTAssertFalse(model.syncState.serverStatusIsCurrent)
        XCTAssertFalse(model.updateSelection([.heart]))
        await model.syncNow()
        await model.requestAuthorization()
        XCTAssertEqual(recorder.snapshot().collectCount, 1)
        XCTAssertTrue(recorder.snapshot().authorizationRequests.isEmpty)

        await model.savePairing(
            serverURL: "http://192.168.1.25:8000",
            deviceID: "iphone-2",
            secret: "new-secret"
        )

        XCTAssertEqual(model.pairingValidationMessage, "同步进行中，暂时无法更新配对")
        XCTAssertEqual(recorder.snapshot().pairingValidations, 0)
        await gate.open()
        await syncing.value
        XCTAssertFalse(model.isBusy)
        XCTAssertFalse(model.syncState.isSyncing)
        XCTAssertTrue(model.syncState.serverStatusIsCurrent)
    }

    @MainActor
    func testProductionFailureCreatesUnavailableModelWithAllActionsDisabled() async {
        let model = AppModel.production(build: { throw AppModelTestError.storageUnavailable })

        XCTAssertFalse(model.isAvailable)
        XCTAssertEqual(
            model.unavailableMessage,
            "无法打开受保护的本地存储。为保护健康数据，HealthBridge 已停止授权、配对与同步。"
        )
        model.startNetworkMonitoring()
        model.setGroup(.sleep, selected: false)
        await model.requestAuthorization()
        await model.savePairing(
            serverURL: "http://192.168.1.20:8000",
            deviceID: "iphone-1",
            secret: "candidate-secret"
        )
        await model.syncNow()
        await model.retryFailed()
        model.setPaused(true)

        XCTAssertFalse(model.syncState.isPaired)
        XCTAssertFalse(model.syncState.isPaused)
        XCTAssertNil(model.pairingValidationMessage)
    }

    func testProductionCatchDoesNotUseUITestFixture() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Source inspection requires the Mac checkout; covered on Simulator")
        #endif
        let testsFile = URL(fileURLWithPath: #filePath)
        let source = testsFile
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("HealthBridge/App/AppModel.swift")
        let text = try String(contentsOf: source)
        let production = try XCTUnwrap(
            text.range(of: "static func production")
        )
        let uiTest = try XCTUnwrap(
            text.range(of: "static func uiTest", range: production.upperBound..<text.endIndex)
        )
        let productionBody = text[production.lowerBound..<uiTest.lowerBound]

        XCTAssertFalse(productionBody.contains("testFixture"))
        XCTAssertTrue(productionBody.contains("unavailable"))
    }

    func testHealthBridgeAppHasOneForegroundSyncCallSite() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Source inspection requires the Mac checkout; covered on Simulator")
        #endif
        let testsFile = URL(fileURLWithPath: #filePath)
        let source = testsFile
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("HealthBridge/App/HealthBridgeApp.swift")
        let text = try String(contentsOf: source)
        XCTAssertEqual(text.components(separatedBy: "model.syncOnForeground()").count - 1, 1)
    }

    func testDirectCollectorReadsOnlyPersistedCoreSelectionOnEveryCollection() async throws {
        let defaults = try makeDefaults()
        let store = HealthSelectionStore(userDefaults: defaults)
        try store.saveSelectedGroups([.sleep])
        let recorder = AppModelRecorder()
        let collector = SelectedHealthCollector(selectionStore: store) { groups, _, _ in
            recorder.recordSelection(groups)
        }

        try await collector.collect(deviceID: "iphone-1", now: Date())
        try store.saveSelectedGroups([.heart, .optionalEnhanced])
        try await collector.collect(deviceID: "iphone-1", now: Date())

        XCTAssertEqual(recorder.snapshot().savedSelections, [[.sleep], [.heart]])
    }

    func testDamagedEmptyPersistedSelectionFailsBeforeQuery() async throws {
        let defaults = try makeDefaults()
        defaults.set([String](), forKey: "health.selectedGroups")
        let store = HealthSelectionStore(userDefaults: defaults)
        let recorder = AppModelRecorder()
        let collector = SelectedHealthCollector(selectionStore: store) { _, _, _ in
            recorder.recordCollect()
        }

        do {
            try await collector.collect(deviceID: "iphone-1", now: Date())
            XCTFail("Expected empty selection to fail closed")
        } catch {
            XCTAssertEqual(error as? HealthSelectionStoreError, .emptySelection)
        }
        XCTAssertTrue(store.selectedGroups().isEmpty)
        XCTAssertEqual(recorder.snapshot().collectCount, 0)
    }

    func testTerminalUpload400Or409StopsBeforeSuccessfulStatusGET() async throws {
        for (statusCode, category) in [
            (400, ClientFailureCategory.contract),
            (409, ClientFailureCategory.conflict),
        ] {
            let root = temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let outbox = try FileOutboxStore(root: root)
            _ = try await outbox.enqueue(makeBatch(batchID: "terminal-\(statusCode)"))
            let secretStore = AppModelSecretStore()
            let pipeline = RemoteSyncPipeline(
                outboxStore: outbox,
                secretStore: secretStore,
                protocolClasses: MockURLProtocol.protocolClasses,
                uploadTimestampSource: { 1_720_700_123 },
                statusTimestamps: SyncStatusTimestampCoordinator(
                    wallClock: { 1_720_700_123 },
                    sleeper: {}
                )
            )
            var methods: [String] = []
            MockURLProtocol.handler = { request in
                methods.append(request.httpMethod ?? "")
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: request.httpMethod == "POST" ? statusCode : 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                let body: Data
                if request.httpMethod == "GET" {
                    body = Data(#"{"device_id":"iphone-1","last_batch_at":null,"last_success_at":"2026-07-12T10:00:00Z","pending_outbox_count":0,"server_status":"ok"}"#.utf8)
                } else {
                    body = Data(#"{"detail":"terminal"}"#.utf8)
                }
                return (response, body)
            }

            do {
                _ = try await pipeline.synchronize(
                    configuration: PairingConfiguration(
                        serverURL: URL(string: "http://192.168.1.20:8000")!,
                        deviceID: "iphone-1"
                    ),
                    now: Date(timeIntervalSince1970: 10),
                    trigger: .manual
                )
                XCTFail("Expected terminal upload error")
            } catch let error as HealthServerClientError {
                XCTAssertEqual(error.category, category)
            }
            XCTAssertEqual(methods, ["POST"])
            MockURLProtocol.handler = nil
        }
    }

    func testForegroundAndManualSkipFutureRetryableFailureBeforeStatusGET() async throws {
        for trigger in [SyncTrigger.foreground, .manual] {
            try await assertSkippedFailuresStopBeforeStatusGET(
                [(.network, Date(timeIntervalSince1970: 100))],
                expected: .network,
                trigger: trigger
            )
        }
    }

    func testNetworkRestoredRetriesFutureRetryableFailureAndLeavesTerminalFailed() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let outbox = try FileOutboxStore(root: root)
        let retryableID = try await outbox.enqueue(
            makeBatch(batchID: "retryable-network"),
            now: Date(timeIntervalSince1970: 0)
        )
        let terminalID = try await outbox.enqueue(
            makeBatch(batchID: "terminal-contract"),
            now: Date(timeIntervalSince1970: 1)
        )
        try await outbox.markFailed(
            retryableID,
            category: .network,
            retryAt: Date(timeIntervalSince1970: 100)
        )
        try await outbox.markFailed(terminalID, category: .contract, retryAt: nil)
        let pipeline = RemoteSyncPipeline(
            outboxStore: outbox,
            secretStore: AppModelSecretStore(),
            protocolClasses: MockURLProtocol.protocolClasses,
            uploadTimestampSource: { 1_720_700_123 },
            statusTimestamps: SyncStatusTimestampCoordinator(
                wallClock: { 1_720_700_123 },
                sleeper: {}
            )
        )
        var postedBatchIDs: [String] = []
        MockURLProtocol.handler = { request in
            if request.httpMethod == "POST" {
                let body = try XCTUnwrap(MockURLProtocol.body(for: request))
                let batchID = try XCTUnwrap(
                    (try JSONSerialization.jsonObject(with: body) as? [String: Any])?["batch_id"] as? String
                )
                postedBatchIDs.append(batchID)
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 202,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (
                    response,
                    Data(
                        #"{"status":"accepted","batch_id":"\#(batchID)","affected_dates":[],"server_time":"2026-07-12T10:00:00Z"}"#.utf8
                    )
                )
            }
            XCTFail("Terminal failure must stop before status GET")
            throw URLError(.badServerResponse)
        }
        let configuration = PairingConfiguration(
            serverURL: URL(string: "http://192.168.1.20:8000")!,
            deviceID: "iphone-1"
        )
        let coordinator = SyncCoordinator(
            loadPairing: { configuration },
            loadSecret: { _ in Data("stored-secret".utf8) },
            collect: { _, _ in },
            synchronizeRemote: { configuration, now, trigger in
                try await pipeline.synchronize(
                    configuration: configuration,
                    now: now,
                    trigger: trigger
                )
            },
            localPendingCount: { await outbox.localPendingCount() }
        )

        let state = await coordinator.sync(
            trigger: .networkRestored,
            now: Date(timeIntervalSince1970: 10)
        )

        let retried = try await outbox.item(retryableID)
        let terminal = try await outbox.item(terminalID)
        XCTAssertEqual(postedBatchIDs, ["retryable-network"])
        XCTAssertEqual(retried.state, .sent)
        XCTAssertEqual(terminal.state, .failed)
        XCTAssertEqual(terminal.attemptCount, 1)
        XCTAssertEqual(terminal.failureCategory, .contract)
        XCTAssertNil(terminal.nextRetryAt)
        XCTAssertEqual(state.errorCategory, .contract)
    }

    func testSkippedTerminalFailureStopsBeforeStatusGET() async throws {
        try await assertSkippedFailuresStopBeforeStatusGET(
            [(.contract, nil)],
            expected: .contract
        )
    }

    @MainActor
    func testExplicitRecoveryUploadsPersistedTerminalBatchWithoutAutomaticRetry() async throws {
        for category in [OutboxFailureCategory.contract, .conflict] {
            let root = temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let initialStore = try FileOutboxStore(root: root)
            let batchID = "recover-\(category.rawValue)"
            let id = try await initialStore.enqueue(makeBatch(batchID: batchID))
            try await initialStore.markFailed(id, category: category, retryAt: nil)
            let originalBody = try await initialStore.body(for: id)
            // Reload the persisted failure, as after restarting the app.
            let outbox = try FileOutboxStore(root: root)
            let configuration = PairingConfiguration(
                serverURL: URL(string: "http://192.168.1.20:8000")!, deviceID: "iphone-1"
            )
            let pipeline = RemoteSyncPipeline(
                outboxStore: outbox, secretStore: AppModelSecretStore(),
                protocolClasses: MockURLProtocol.protocolClasses,
                uploadTimestampSource: { 1_720_700_123 },
                statusTimestamps: SyncStatusTimestampCoordinator(wallClock: { 1_720_700_123 }, sleeper: {})
            )
            var methods: [String] = []
            MockURLProtocol.handler = { request in
                methods.append(request.httpMethod ?? "")
                let isUpload = request.httpMethod == "POST"
                if isUpload { XCTAssertEqual(MockURLProtocol.body(for: request), originalBody) }
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: isUpload ? 202 : 200,
                    httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]
                )!
                let body = isUpload
                    ? Data(#"{"status":"accepted","batch_id":"\#(batchID)","affected_dates":[],"server_time":"2026-07-12T10:00:00Z"}"#.utf8)
                    : Data(#"{"device_id":"iphone-1","last_batch_at":null,"last_success_at":"2026-07-12T10:00:00Z","pending_outbox_count":0,"server_status":"ok"}"#.utf8)
                return (response, body)
            }
            let initialState = SyncViewState(isPaired: true, authorizationStates: [.sleep: .requested])
            let coordinator = SyncCoordinator(
                initialState: initialState,
                loadPairing: { configuration }, loadSecret: { _ in Data("stored-secret".utf8) },
                collect: { _, _ in },
                synchronizeRemote: { configuration, now, trigger in
                    try await pipeline.synchronize(configuration: configuration, now: now, trigger: trigger)
                },
                localPendingCount: { await outbox.localPendingCount() }
            )
            let model = AppModel(
                coordinator: coordinator, initialState: initialState, selectedGroups: [.sleep],
                pairingConfiguration: configuration,
                authorizationRequest: { _ in [.sleep: .requested] }, selectionSave: { _ in },
                pairingValidate: { _, _ in }, pairingCommit: { _, _ in },
                retryFailedItems: { try await outbox.retryAllFailed() }
            )

            await model.syncOnForeground()
            await model.syncNow()
            let networkState = await coordinator.sync(trigger: .networkRestored)
            let blocked = try await outbox.item(id)
            XCTAssertEqual(model.syncState.errorCategory?.rawValue, category.rawValue)
            XCTAssertEqual(networkState.errorCategory?.rawValue, category.rawValue)
            XCTAssertEqual(model.syncState.localPendingCount, 1)
            XCTAssertEqual(blocked.state, .failed)
            XCTAssertEqual(blocked.attemptCount, 1)
            XCTAssertNil(blocked.nextRetryAt)
            XCTAssertTrue(methods.isEmpty)

            await model.retryFailed()

            let recovered = try await outbox.item(id)
            XCTAssertEqual(methods, ["POST", "GET"])
            XCTAssertEqual(recovered.state, .sent)
            XCTAssertEqual(recovered.batch.batchID, batchID)
            XCTAssertNil(model.syncState.errorCategory)
            XCTAssertEqual(model.syncState.localPendingCount, 0)
            XCTAssertTrue(model.syncState.serverStatusIsCurrent)
            MockURLProtocol.handler = nil
        }
    }

    func testReloadedSkippedTerminalFailureOutranksEarlierRetryableFailure() async throws {
        try await assertSkippedFailuresStopBeforeStatusGET(
            [
                (.network, Date(timeIntervalSince1970: 100)),
                (.conflict, nil),
            ],
            expected: .conflict,
            reloadStore: true
        )
    }

    func testReloadedFailedItemWithoutCategoryStopsBeforeStatusGET() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let initialStore = try FileOutboxStore(root: root)
        let id = try await initialStore.enqueue(makeBatch(batchID: "invalid-failed-item"))
        var invalid = try await initialStore.item(id)
        invalid.state = .failed
        invalid.failureCategory = nil
        let file = root.appendingPathComponent("outbox", isDirectory: true)
            .appendingPathComponent("\(id.uuidString).json")
        try JSONEncoder().encode(invalid).write(to: file)
        let reloadedStore = try FileOutboxStore(root: root)
        let pipeline = RemoteSyncPipeline(
            outboxStore: reloadedStore,
            secretStore: AppModelSecretStore(),
            protocolClasses: MockURLProtocol.protocolClasses,
            uploadTimestampSource: { 1_720_700_123 },
            statusTimestamps: SyncStatusTimestampCoordinator(
                wallClock: { 1_720_700_123 },
                sleeper: {}
            )
        )
        var methods: [String] = []
        MockURLProtocol.handler = { request in
            methods.append(request.httpMethod ?? "")
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (
                response,
                Data(#"{"device_id":"iphone-1","last_batch_at":null,"last_success_at":"2026-07-12T10:00:00Z","pending_outbox_count":0,"server_status":"ok"}"#.utf8)
            )
        }

        do {
            _ = try await pipeline.synchronize(
                configuration: PairingConfiguration(
                    serverURL: URL(string: "http://192.168.1.20:8000")!,
                    deviceID: "iphone-1"
                    ),
                    now: Date(timeIntervalSince1970: 10),
                    trigger: .manual
                )
            XCTFail("Expected invalid persisted failed item to stop synchronization")
        } catch {
            XCTAssertEqual(error as? OutboxStoreError, .missingFailureCategory(id))
        }
        XCTAssertEqual(methods, [])
    }

    func testCandidatePairingUsesCandidateSecretForSignedStatusGET() async throws {
        let configuration = PairingConfiguration(
            serverURL: URL(string: "http://192.168.1.20:8000")!,
            deviceID: "candidate-device"
        )
        let secret = Data("candidate-secret".utf8)
        let timestamp = 1_720_700_123
        var capturedRequest: URLRequest?
        MockURLProtocol.handler = { request in
            capturedRequest = request
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (
                response,
                Data(#"{"device_id":"candidate-device","last_batch_at":null,"last_success_at":null,"pending_outbox_count":0,"server_status":"ok"}"#.utf8)
            )
        }
        let validator = CandidatePairingValidator(
            protocolClasses: MockURLProtocol.protocolClasses,
            statusTimestamps: SyncStatusTimestampCoordinator(
                wallClock: { timestamp },
                sleeper: {}
            )
        )

        _ = try await validator.validate(configuration: configuration, secret: secret)

        let request = try XCTUnwrap(capturedRequest)
        let target = "/api/v1/mobile/sync-status?device_id=candidate-device"
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.url?.path, "/api/v1/mobile/sync-status")
        XCTAssertEqual(request.url?.query, "device_id=candidate-device")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Device-Id"), "candidate-device")
        XCTAssertEqual(
            request.value(forHTTPHeaderField: "X-Signature"),
            HMACSigner.sign(
                method: "GET",
                requestTarget: target,
                timestamp: timestamp,
                body: Data(),
                secret: secret
            )
        )
        XCTAssertFalse(String(data: request.httpBody ?? Data(), encoding: .utf8)?.contains("candidate-secret") == true)
    }

    func testStatusTimestampCoordinatorNeverEmitsFutureTimeAcross301Requests() async throws {
        let clock = LockedTimestampClock(now: 100)
        let coordinator = SyncStatusTimestampCoordinator(
            wallClock: { clock.now() },
            sleeper: { clock.advance() }
        )
        var emitted: [Int] = []
        var observed: [Int] = []

        for _ in 0..<301 {
            emitted.append(try await coordinator.nextTimestamp(for: "iphone-1"))
            observed.append(clock.now())
        }

        XCTAssertEqual(emitted.count, 301)
        XCTAssertTrue(zip(emitted, observed).allSatisfy { $0 <= $1 })
        XCTAssertEqual(emitted, Array(100...400))
    }

    func testStatusTimestampWaitIsCancellationAware() async {
        let coordinator = SyncStatusTimestampCoordinator(
            wallClock: { 100 },
            sleeper: { try await Task.sleep(nanoseconds: 10_000_000_000) }
        )
        _ = try? await coordinator.nextTimestamp(for: "iphone-1")
        let waiting = Task {
            try await coordinator.nextTimestamp(for: "iphone-1")
        }
        await Task.yield()
        waiting.cancel()

        do {
            _ = try await waiting.value
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testCandidateThenUploadThenStatusUsesOnlyObservedWallClock() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = LockedTimestampClock(now: 100)
        let statusTimestamps = SyncStatusTimestampCoordinator(
            wallClock: { clock.now() },
            sleeper: { clock.advance() }
        )
        let outbox = try FileOutboxStore(root: root)
        _ = try await outbox.enqueue(makeBatch(batchID: "candidate-flow"))
        let configuration = PairingConfiguration(
            serverURL: URL(string: "http://192.168.1.20:8000")!,
            deviceID: "iphone-1"
        )
        let secret = Data("stored-secret".utf8)
        var methods: [String] = []
        var timestamps: [Int] = []
        MockURLProtocol.handler = { request in
            methods.append(request.httpMethod ?? "")
            timestamps.append(Int(request.value(forHTTPHeaderField: "X-Timestamp")!)!)
            let response = HTTPURLResponse(
                url: request.url!, statusCode: request.httpMethod == "POST" ? 202 : 200,
                httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]
            )!
            let body = request.httpMethod == "POST"
                ? Data(#"{"status":"accepted","batch_id":"candidate-flow","affected_dates":[],"server_time":"2026-07-12T10:00:00Z"}"#.utf8)
                : Data(#"{"device_id":"iphone-1","last_batch_at":null,"last_success_at":"2026-07-12T10:00:00Z","pending_outbox_count":0,"server_status":"ok"}"#.utf8)
            return (response, body)
        }
        let validator = CandidatePairingValidator(
            protocolClasses: MockURLProtocol.protocolClasses,
            statusTimestamps: statusTimestamps
        )
        let pipeline = RemoteSyncPipeline(
            outboxStore: outbox,
            secretStore: AppModelSecretStore(),
            protocolClasses: MockURLProtocol.protocolClasses,
            uploadTimestampSource: { clock.now() },
            statusTimestamps: statusTimestamps
        )

        _ = try await validator.validate(configuration: configuration, secret: secret)
        _ = try await pipeline.synchronize(
            configuration: configuration,
            now: Date(timeIntervalSince1970: 10),
            trigger: .manual
        )

        XCTAssertEqual(methods, ["GET", "POST", "GET"])
        XCTAssertEqual(timestamps, [100, 100, 101])
        XCTAssertTrue(timestamps.allSatisfy { $0 <= clock.now() })
    }

    @MainActor
    private func makeModel(
        selectedGroups: Set<HealthDataGroup>,
        recorder: AppModelRecorder,
        validationError: Error? = nil,
        initialState: SyncViewState = SyncViewState(),
        collectGate: AppModelCollectionGate? = nil
    ) -> AppModel {
        let configuration = PairingConfiguration(
            serverURL: URL(string: "http://192.168.1.20:8000")!,
            deviceID: "iphone-1"
        )
        let coordinator = SyncCoordinator(
            initialState: initialState,
            loadPairing: { configuration },
            loadSecret: { _ in Data("stored-secret".utf8) },
            collect: { _, _ in
                recorder.recordCollect()
                if let collectGate { await collectGate.enter() }
            },
            synchronizeRemote: { _, _, _ in
                ServerSyncStatus(
                    deviceID: "iphone-1",
                    lastBatchAt: nil,
                    lastSuccessAt: "2026-07-12T10:00:00Z",
                    serverProcessingBacklogCount: 0,
                    serverStatus: "ok"
                )
            },
            localPendingCount: { 0 }
        )
        return AppModel(
            coordinator: coordinator,
            initialState: initialState,
            selectedGroups: selectedGroups,
            authorizationRequest: { groups in
                recorder.recordEvent("authorize")
                recorder.recordAuthorization(groups)
                return Dictionary(uniqueKeysWithValues: groups.map { ($0, .requested) })
            },
            selectionSave: { groups in recorder.recordSelection(groups) },
            pairingValidate: { _, _ in
                recorder.recordEvent("validate")
                if let validationError { throw validationError }
            },
            pairingCommit: { _, _ in
                recorder.recordEvent("commit")
                recorder.recordPairingCommit()
            },
            retryFailedItems: {}
        )
    }

    private func makeDefaults() throws -> UserDefaults {
        let suite = "AppModelTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private func assertSkippedFailuresStopBeforeStatusGET(
        _ failures: [(OutboxFailureCategory, Date?)],
        expected: ClientFailureCategory,
        reloadStore: Bool = false,
        trigger: SyncTrigger = .manual,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let initialStore = try FileOutboxStore(root: root)
        for (index, failure) in failures.enumerated() {
            let id = try await initialStore.enqueue(
                makeBatch(batchID: "skipped-\(index)"),
                now: Date(timeIntervalSince1970: TimeInterval(index))
            )
            try await initialStore.markFailed(
                id,
                category: failure.0,
                retryAt: failure.1
            )
        }
        let store = reloadStore ? try FileOutboxStore(root: root) : initialStore
        let pipeline = RemoteSyncPipeline(
            outboxStore: store,
            secretStore: AppModelSecretStore(),
            protocolClasses: MockURLProtocol.protocolClasses,
            uploadTimestampSource: { 1_720_700_123 },
            statusTimestamps: SyncStatusTimestampCoordinator(
                wallClock: { 1_720_700_123 },
                sleeper: {}
            )
        )
        var methods: [String] = []
        MockURLProtocol.handler = { request in
            methods.append(request.httpMethod ?? "")
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (
                response,
                Data(#"{"device_id":"iphone-1","last_batch_at":null,"last_success_at":"2026-07-12T10:00:00Z","pending_outbox_count":0,"server_status":"ok"}"#.utf8)
            )
        }

        do {
            _ = try await pipeline.synchronize(
                configuration: PairingConfiguration(
                    serverURL: URL(string: "http://192.168.1.20:8000")!,
                    deviceID: "iphone-1"
                    ),
                    now: Date(timeIntervalSince1970: 10),
                    trigger: trigger
                )
            XCTFail("Expected persisted Outbox failure", file: file, line: line)
        } catch let error as HealthServerClientError {
            XCTAssertEqual(error.category, expected, file: file, line: line)
        }
        XCTAssertEqual(methods, [], file: file, line: line)
    }

    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("AppModelTests-\(UUID().uuidString)", isDirectory: true)
    }

    private func makeBatch(batchID: String) -> IngestBatch {
        IngestBatch(
            deviceID: "iphone-1",
            batchID: batchID,
            sentAt: try! RFC3339Timestamp("2026-07-12T08:00:00Z"),
            source: .healthkit,
            samples: [],
            workouts: [],
            sleepSegments: []
        )
    }
}

private enum AppModelTestError: Error {
    case storageUnavailable
}

private actor AppModelCollectionGate {
    private var entered = false
    private var isOpen = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var openWaiters: [CheckedContinuation<Void, Never>] = []

    func enter() async {
        entered = true
        enteredWaiters.forEach { $0.resume() }
        enteredWaiters.removeAll()
        guard !isOpen else { return }
        await withCheckedContinuation { openWaiters.append($0) }
    }

    func waitUntilEntered() async {
        guard !entered else { return }
        await withCheckedContinuation { enteredWaiters.append($0) }
    }

    func open() {
        isOpen = true
        openWaiters.forEach { $0.resume() }
        openWaiters.removeAll()
    }
}

private struct AppModelSnapshot {
    var savedSelections: [Set<HealthDataGroup>] = []
    var authorizationRequests: [Set<HealthDataGroup>] = []
    var pairingValidations = 0
    var pairingCommits = 0
    var collectCount = 0
    var events: [String] = []
}

private final class AppModelRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var value = AppModelSnapshot()

    func recordSelection(_ groups: Set<HealthDataGroup>) {
        lock.lock()
        defer { lock.unlock() }
        value.savedSelections.append(groups)
    }

    func recordAuthorization(_ groups: Set<HealthDataGroup>) {
        lock.lock()
        defer { lock.unlock() }
        value.authorizationRequests.append(groups)
    }

    func recordCollect() {
        lock.lock()
        defer { lock.unlock() }
        value.collectCount += 1
        value.events.append("collect")
    }

    func recordPairingCommit() {
        lock.lock()
        defer { lock.unlock() }
        value.pairingCommits += 1
    }

    func recordEvent(_ event: String) {
        lock.lock()
        defer { lock.unlock() }
        if event == "validate" { value.pairingValidations += 1 }
        value.events.append(event)
    }

    func snapshot() -> AppModelSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private final class AppModelSecretStore: SecretStoring, @unchecked Sendable {
    func save(_ secret: Data, for deviceID: String) throws {}
    func load(for deviceID: String) throws -> Data? { Data("stored-secret".utf8) }
    func delete(for deviceID: String) throws {}
}

private final class LockedTimestampClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int

    init(now: Int) {
        value = now
    }

    func now() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func advance() {
        lock.lock()
        value += 1
        lock.unlock()
    }
}
