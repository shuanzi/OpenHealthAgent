# P5 iOS HealthBridge App Implementation Plan

> P5 阶段历史设计/计划，保留当时范围；恢复任务先读 [STATUS](../../STATUS.md)，历史结果见 [P5 验收](../../p5_acceptance_checklist.md)。

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Build the iOS 17 HealthBridge App that requests grouped read-only HealthKit access, incrementally reads the MVP metrics, persists a protected local Outbox, signs and uploads stable batches to the local health-server, and explains sync state.

**Architecture:** A SwiftUI app owns one `AppModel`. HealthKit adapters map allowlisted data into OpenAPI-shaped Codable domain records, then atomically enqueue stable batches before advancing per-type anchors. A serial uploader reads the file Outbox, signs URLSession requests with the existing HMAC contract, and updates an explainable sync-state model.

**Tech Stack:** iOS 17.0, Swift 5 language mode, SwiftUI, HealthKit, Foundation, Network, CryptoKit, Security, XCTest/XCUITest; no third-party dependencies.

## Global Constraints

- Only implement `mvp_task_package/phases/P5_ios_healthbridge_app.md`; do not implement P6.
- Minimum deployment target is iOS 17.0.
- HealthKit authorization always uses an empty share set and the four core read groups only.
- Never request clinical records, medications, labs, ECG detail, blood glucose, blood pressure, menstrual cycle, mental-health questionnaires, symptoms, or location.
- Never call HealthKit mutation APIs or add `NSHealthUpdateUsageDescription`.
- Only accept explicitly entered loopback, RFC1918, IPv6 local, `.local`, or `.ts.net` server URLs.
- Device secret lives only in Keychain; logs and user-visible errors contain no health payload, secret, or signature.
- Outbox and HealthKit state files use Data Protection and are excluded from backup.
- No cloud SDK, telemetry SDK, third-party upload, BGTask, HealthKit background delivery, diagnosis, or medical alerting.
- Use `contracts/openapi_mvp.yaml`, `contracts/data_mapping_mvp.md`, and `services/health-server/health_server/security.py` verbatim for payload and HMAC semantics.

---

### Task 1: Xcode project and testable app shell

**Files:**
- Create: `apps/ios-healthbridge/HealthBridge.xcodeproj/project.pbxproj`
- Create: `apps/ios-healthbridge/HealthBridge.xcodeproj/xcshareddata/xcschemes/HealthBridge.xcscheme`
- Create: `apps/ios-healthbridge/HealthBridge/Info.plist`
- Create: `apps/ios-healthbridge/HealthBridge/HealthBridge.entitlements`
- Create: `apps/ios-healthbridge/HealthBridge/App/HealthBridgeApp.swift`
- Create: `apps/ios-healthbridge/HealthBridge/UI/RootView.swift`
- Create: `apps/ios-healthbridge/HealthBridgeTests/AppShellTests.swift`
- Create: `apps/ios-healthbridge/HealthBridgeUITests/HealthBridgeUITests.swift`

**Interfaces:**
- Consumes: none.
- Produces: app target `HealthBridge`, unit target `HealthBridgeTests`, UI target `HealthBridgeUITests`, shared scheme `HealthBridge`, `RootView(isOnboardingComplete: Bool)`.

- [ ] **Step 1: Create only the Xcode project/test harness and failing shell tests**

Configure product bundle ID `local.openhealthagent.HealthBridge`, test bundle IDs below it, `IPHONEOS_DEPLOYMENT_TARGET = 17.0`, `SWIFT_VERSION = 5.0`, HealthKit capability, `NSHealthShareUsageDescription`, and `NSLocalNetworkUsageDescription`. Do not add a HealthKit update usage string. Add this test before app sources exist:

```swift
import XCTest
@testable import HealthBridge

final class AppShellTests: XCTestCase {
    func testRootViewIsConstructibleForOnboardingAndStatus() {
        XCTAssertNotNil(RootView(isOnboardingComplete: false))
        XCTAssertNotNil(RootView(isOnboardingComplete: true))
    }
}
```

- [ ] **Step 2: Verify RED**

Run: `xcodebuild test -project apps/ios-healthbridge/HealthBridge.xcodeproj -scheme HealthBridge -destination 'platform=iOS Simulator,OS=17.2,name=iPhone 15 Pro' -only-testing:HealthBridgeTests/AppShellTests`

Expected: FAIL because `RootView` and the app entry point do not exist.

- [ ] **Step 3: Implement the minimal app shell**

```swift
import SwiftUI

@main
struct HealthBridgeApp: App {
    var body: some Scene { WindowGroup { RootView(isOnboardingComplete: false) } }
}

struct RootView: View {
    let isOnboardingComplete: Bool
    var body: some View {
        Text(isOnboardingComplete ? "同步状态" : "HealthBridge")
            .accessibilityIdentifier(isOnboardingComplete ? "sync-status-title" : "onboarding-title")
    }
}
```

- [ ] **Step 4: Verify GREEN and UI launch**

Run the Task 1 test command, then:

`xcodebuild test -project apps/ios-healthbridge/HealthBridge.xcodeproj -scheme HealthBridge -destination 'platform=iOS Simulator,OS=17.2,name=iPhone 15 Pro' -only-testing:HealthBridgeUITests/HealthBridgeUITests/testAppLaunchesIntoOnboarding`

Expected: both commands PASS and the UI test finds `onboarding-title`.

- [ ] **Step 5: Commit**

```bash
git add apps/ios-healthbridge
git commit -m "feat: scaffold P5 HealthBridge app"
```

### Task 2: Contract models, core HealthKit allowlist, and payload mapping

**Files:**
- Create: `apps/ios-healthbridge/HealthBridge/Domain/IngestModels.swift`
- Create: `apps/ios-healthbridge/HealthBridge/HealthKit/HealthDataCatalog.swift`
- Create: `apps/ios-healthbridge/HealthBridge/HealthKit/HealthPayloadMapper.swift`
- Create: `apps/ios-healthbridge/HealthBridgeTests/HealthPayloadMapperTests.swift`
- Create: `apps/ios-healthbridge/HealthBridgeTests/HealthDataCatalogTests.swift`

**Interfaces:**
- Consumes: Foundation and HealthKit.
- Produces: `IngestBatch`, `HealthSamplePayload`, `WorkoutPayload`, `SleepSegmentPayload`, `HealthDataGroup`, `HealthDataCatalog.readTypes(for:)`, `QuantityRecord`, `WorkoutRecord`, `SleepRecord`, and `HealthPayloadMapper` mapping functions.

- [ ] **Step 1: Write failing catalog and mapper tests**

Tests must assert the exact 13 metric names from `contracts/data_mapping_mvp.md`, workout and sleep identifiers, and absence of all deferred identifiers. Include representative mapping assertions:

```swift
func testMapsStepRecordToContractPayload() throws {
    let record = QuantityRecord(
        uuid: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
        originalType: "HKQuantityTypeIdentifierStepCount",
        value: 1200, unit: "count",
        start: iso("2026-06-22T08:00:00+08:00"),
        end: iso("2026-06-22T09:00:00+08:00"),
        sourceName: "iPhone", sourceDevice: nil
    )
    let payload = try HealthPayloadMapper().mapQuantity(record)
    XCTAssertEqual(payload.metricType, "steps")
    XCTAssertEqual(payload.operation, .upsert)
    XCTAssertEqual(payload.value, 1200)
}

func testMapsSleepStagesAndUnknownFallback() throws {
    XCTAssertEqual(HealthPayloadMapper.sleepStage(for: HKCategoryValueSleepAnalysis.asleepREM.rawValue), .rem)
    XCTAssertEqual(HealthPayloadMapper.sleepStage(for: Int.max), .unknown)
}
```

- [ ] **Step 2: Verify RED**

Run: `xcodebuild test -project apps/ios-healthbridge/HealthBridge.xcodeproj -scheme HealthBridge -destination 'platform=iOS Simulator,OS=17.2,name=iPhone 15 Pro' -only-testing:HealthBridgeTests/HealthDataCatalogTests -only-testing:HealthBridgeTests/HealthPayloadMapperTests`

Expected: FAIL because the catalog, records, Codable payloads, and mapper are missing.

- [ ] **Step 3: Implement minimal Codable models and mapping tables**

Use explicit CodingKeys matching OpenAPI snake_case. `IngestBatch` must keep `batchID`, `sentAt`, and body contents immutable across retry. Implement the identifier table exactly:

```swift
static let quantityMetrics: [HKQuantityTypeIdentifier: MetricDefinition] = [
    .stepCount: .init(metricType: "steps", healthKitUnit: .count(), serverUnit: "count"),
    .distanceWalkingRunning: .init(metricType: "walking_running_distance_m", healthKitUnit: .meter(), serverUnit: "m"),
    .activeEnergyBurned: .init(metricType: "active_energy_kcal", healthKitUnit: .kilocalorie(), serverUnit: "kcal"),
    .appleExerciseTime: .init(metricType: "exercise_minutes", healthKitUnit: .minute(), serverUnit: "min"),
    .appleStandTime: .init(metricType: "stand_hours", healthKitUnit: .minute(), serverUnit: "min"),
    .heartRate: .init(metricType: "heart_rate_bpm", healthKitUnit: HKUnit.count().unitDivided(by: .minute()), serverUnit: "count/min"),
    .restingHeartRate: .init(metricType: "resting_heart_rate_bpm", healthKitUnit: HKUnit.count().unitDivided(by: .minute()), serverUnit: "count/min"),
    .heartRateVariabilitySDNN: .init(metricType: "hrv_ms", healthKitUnit: .secondUnit(with: .milli), serverUnit: "ms"),
    .vo2Max: .init(metricType: "vo2_max_ml_kg_min", healthKitUnit: HKUnit(from: "ml/kg*min"), serverUnit: "ml/kg/min"),
    .walkingHeartRateAverage: .init(metricType: "walking_heart_rate_avg_bpm", healthKitUnit: HKUnit.count().unitDivided(by: .minute()), serverUnit: "count/min"),
    .bodyMass: .init(metricType: "body_mass_kg", healthKitUnit: .gramUnit(with: .kilo), serverUnit: "kg"),
    .bodyMassIndex: .init(metricType: "bmi", healthKitUnit: .count(), serverUnit: "count"),
    .bodyFatPercentage: .init(metricType: "body_fat_percentage", healthKitUnit: .percent(), serverUnit: "%")
]
```

- [ ] **Step 4: Verify GREEN**

Run: `xcodebuild test -project apps/ios-healthbridge/HealthBridge.xcodeproj -scheme HealthBridge -destination 'platform=iOS Simulator,OS=17.2,name=iPhone 15 Pro' -only-testing:HealthBridgeTests/HealthDataCatalogTests -only-testing:HealthBridgeTests/HealthPayloadMapperTests`

Expected: PASS with all core mappings and deferred-type exclusions asserted.

- [ ] **Step 5: Commit**

```bash
git add apps/ios-healthbridge/HealthBridge apps/ios-healthbridge/HealthBridgeTests
git commit -m "feat: map core HealthKit payloads"
```

### Task 3: Protected Outbox, anchor state, and delete index

**Files:**
- Create: `apps/ios-healthbridge/HealthBridge/Domain/SyncModels.swift`
- Create: `apps/ios-healthbridge/HealthBridge/Persistence/ProtectedFileStore.swift`
- Create: `apps/ios-healthbridge/HealthBridge/Persistence/FileOutboxStore.swift`
- Create: `apps/ios-healthbridge/HealthBridge/Persistence/HealthStateStore.swift`
- Create: `apps/ios-healthbridge/HealthBridgeTests/FileOutboxStoreTests.swift`
- Create: `apps/ios-healthbridge/HealthBridgeTests/HealthStateStoreTests.swift`

**Interfaces:**
- Consumes: `IngestBatch` and mapped payload records from Task 2.
- Produces: `OutboxState`, `OutboxItem`, actor `FileOutboxStore`, `HealthObjectSnapshot`, and actor `HealthStateStore` with anchor and UUID index operations.

- [ ] **Step 1: Write failing state-machine and persistence tests**

Cover enqueue, reload, `pending -> failed -> pending -> sent`, stable encoded batch bytes, sent payload minimization, protection/backup attributes, anchor round-trip, known delete lookup, and unknown delete returning nil:

```swift
func testRetryKeepsStableBatchAndBody() async throws {
    let store = try FileOutboxStore(root: temporaryDirectory)
    let id = try await store.enqueue(batch)
    let original = try await store.body(for: id)
    try await store.markFailed(id, category: .network, retryAt: Date(timeIntervalSince1970: 10))
    try await store.retry(id, now: Date(timeIntervalSince1970: 11))
    XCTAssertEqual(try await store.body(for: id), original)
    XCTAssertEqual((try await store.item(id)).batch.batchID, batch.batchID)
}
```

- [ ] **Step 2: Verify RED**

Run: `xcodebuild test -project apps/ios-healthbridge/HealthBridge.xcodeproj -scheme HealthBridge -destination 'platform=iOS Simulator,OS=17.2,name=iPhone 15 Pro' -only-testing:HealthBridgeTests/FileOutboxStoreTests -only-testing:HealthBridgeTests/HealthStateStoreTests`

Expected: FAIL because persistence actors and state models are absent.

- [ ] **Step 3: Implement atomic protected persistence**

Use `Data.write(to:options:.atomic)`, then set `.protectionKey: .complete` and `URLResourceKey.isExcludedFromBackupKey = true`. Use sorted-key `JSONEncoder` for deterministic fixture inspection. Archive `HKQueryAnchor` with secure coding. Save anchors only through `commit(typeIdentifier:anchor:snapshots:)`, after the caller has enqueued its batch.

- [ ] **Step 4: Verify GREEN**

Run: `xcodebuild test -project apps/ios-healthbridge/HealthBridge.xcodeproj -scheme HealthBridge -destination 'platform=iOS Simulator,OS=17.2,name=iPhone 15 Pro' -only-testing:HealthBridgeTests/FileOutboxStoreTests -only-testing:HealthBridgeTests/HealthStateStoreTests`

Expected: PASS, including fresh-store reload and file attributes.

- [ ] **Step 5: Commit**

```bash
git add apps/ios-healthbridge/HealthBridge apps/ios-healthbridge/HealthBridgeTests
git commit -m "feat: persist protected HealthBridge outbox"
```

### Task 4: Local pairing, Keychain secret, URL validation, and HMAC

**Files:**
- Create: `apps/ios-healthbridge/HealthBridge/Persistence/PairingStore.swift`
- Create: `apps/ios-healthbridge/HealthBridge/Persistence/KeychainSecretStore.swift`
- Create: `apps/ios-healthbridge/HealthBridge/Sync/LocalServerURLValidator.swift`
- Create: `apps/ios-healthbridge/HealthBridge/Sync/HMACSigner.swift`
- Create: `apps/ios-healthbridge/HealthBridgeTests/PairingSecurityTests.swift`

**Interfaces:**
- Consumes: Foundation, Security, CryptoKit.
- Produces: `PairingConfiguration`, `PairingStoring`, `SecretStoring`, `KeychainSecretStore`, `LocalServerURLValidator.validate(_:)`, and `HMACSigner.sign(method:requestTarget:timestamp:body:secret:)`.

- [ ] **Step 1: Write failing security tests**

Assert local URL allow/deny cases and these exact cross-language golden vectors:

```swift
XCTAssertEqual(
    HMACSigner.sign(method: "POST", requestTarget: "/api/v1/mobile/ingest-batch",
                    timestamp: 1_700_000_000, body: Data("{\"a\":1}".utf8), secret: Data("device-secret".utf8)),
    "ffb599d014cf27182b69444a19fd8f7e0b484baecd480a1029e39d5d8031a0da"
)
XCTAssertEqual(
    HMACSigner.sign(method: "GET", requestTarget: "/api/v1/mobile/sync-status?device_id=iphone-1",
                    timestamp: 1_700_000_000, body: Data(), secret: Data("device-secret".utf8)),
    "783ed0e37b1bea12ede2a452bd4b2baa9c2315deb870eba9a8ba0953180fcf91"
)
```

- [ ] **Step 2: Verify RED**

Run: `xcodebuild test -project apps/ios-healthbridge/HealthBridge.xcodeproj -scheme HealthBridge -destination 'platform=iOS Simulator,OS=17.2,name=iPhone 15 Pro' -only-testing:HealthBridgeTests/PairingSecurityTests`

Expected: FAIL because validators, stores, and signer are absent.

- [ ] **Step 3: Implement minimal pairing security**

Canonical text is `METHOD + "\n" + requestTarget + "\n" + timestamp + "\n" + SHA256(body).hex`. Store server URL/device ID in `UserDefaults`; store only secret bytes as a generic-password Keychain item using `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`. Reject URLs with credentials, fragments, non-http(s) schemes, or public hosts.

- [ ] **Step 4: Verify GREEN**

Run: `xcodebuild test -project apps/ios-healthbridge/HealthBridge.xcodeproj -scheme HealthBridge -destination 'platform=iOS Simulator,OS=17.2,name=iPhone 15 Pro' -only-testing:HealthBridgeTests/PairingSecurityTests`

Expected: PASS and both signatures match Python.

- [ ] **Step 5: Commit**

```bash
git add apps/ios-healthbridge/HealthBridge apps/ios-healthbridge/HealthBridgeTests
git commit -m "feat: secure local HealthBridge pairing"
```

### Task 5: Signed health-server client and Outbox uploader

**Files:**
- Create: `apps/ios-healthbridge/HealthBridge/Sync/HealthServerClient.swift`
- Create: `apps/ios-healthbridge/HealthBridge/Sync/OutboxUploader.swift`
- Create: `apps/ios-healthbridge/HealthBridgeTests/MockURLProtocol.swift`
- Create: `apps/ios-healthbridge/HealthBridgeTests/HealthServerClientTests.swift`
- Create: `apps/ios-healthbridge/HealthBridgeTests/OutboxUploaderTests.swift`

**Interfaces:**
- Consumes: pairing/HMAC from Task 4 and Outbox from Task 3.
- Produces: `ServerSyncStatus`, `ClientFailureCategory`, `HealthServerClient.upload(body:batchID:)`, `HealthServerClient.fetchSyncStatus()`, and actor `OutboxUploader.uploadEligible(now:)`.

- [ ] **Step 1: Write failing mock-server tests**

Cover headers and exact signed target, 202 success with matching batch, mismatched response batch, 400 terminal contract error, 401 pairing/clock error, 409 terminal conflict, 5xx/network/timeout retry, and lost-response retry preserving body and batch ID.

- [ ] **Step 2: Verify RED**

Run: `xcodebuild test -project apps/ios-healthbridge/HealthBridge.xcodeproj -scheme HealthBridge -destination 'platform=iOS Simulator,OS=17.2,name=iPhone 15 Pro' -only-testing:HealthBridgeTests/HealthServerClientTests -only-testing:HealthBridgeTests/OutboxUploaderTests`

Expected: FAIL because client and uploader are absent.

- [ ] **Step 3: Implement minimal client and retry policy**

Build `URLRequest` from the validated origin. Set `X-Device-Id`, `X-Timestamp`, `X-Signature`, and JSON content type. Never include response/request bodies in error descriptions. Automatic retry uses capped exponential delays `min(300, 2^attempts)` seconds. A same-body retry must not reuse the identical timestamp/signature tuple within one second.

- [ ] **Step 4: Verify GREEN**

Run: `xcodebuild test -project apps/ios-healthbridge/HealthBridge.xcodeproj -scheme HealthBridge -destination 'platform=iOS Simulator,OS=17.2,name=iPhone 15 Pro' -only-testing:HealthBridgeTests/HealthServerClientTests -only-testing:HealthBridgeTests/OutboxUploaderTests`

Expected: PASS for success, terminal, retryable, and idempotent lost-response paths.

- [ ] **Step 5: Commit**

```bash
git add apps/ios-healthbridge/HealthBridge apps/ios-healthbridge/HealthBridgeTests
git commit -m "feat: upload signed HealthBridge batches"
```

### Task 6: Read-only authorization and anchored incremental reader

**Files:**
- Create: `apps/ios-healthbridge/HealthBridge/HealthKit/HealthAuthorizationManager.swift`
- Create: `apps/ios-healthbridge/HealthBridge/HealthKit/HealthStoreAdapter.swift`
- Create: `apps/ios-healthbridge/HealthBridge/HealthKit/HealthKitReader.swift`
- Create: `apps/ios-healthbridge/HealthBridgeTests/HealthAuthorizationManagerTests.swift`
- Create: `apps/ios-healthbridge/HealthBridgeTests/HealthKitReaderTests.swift`

**Interfaces:**
- Consumes: catalog/mapper from Task 2 and Outbox/state stores from Task 3.
- Produces: `AuthorizationGroupState`, protocol `HealthStoreReading`, production `HealthStoreAdapter`, `AnchoredChanges`, `HealthAuthorizationManager.request(groups:)`, and actor `HealthKitReader.collectIncremental(deviceID:now:)`.

- [ ] **Step 1: Write failing authorization and reader tests**

Use a fake `HealthStoreReading`. Assert share types are always empty, selected groups determine only core read types, unavailable HealthKit fails clearly, data visibility never claims read permission granted, mapped changes enqueue before anchor commit, known deletes produce tombstones, unknown deletes warn without forged payload, and enqueue failure leaves the old anchor.

- [ ] **Step 2: Verify RED**

Run: `xcodebuild test -project apps/ios-healthbridge/HealthBridge.xcodeproj -scheme HealthBridge -destination 'platform=iOS Simulator,OS=17.2,name=iPhone 15 Pro' -only-testing:HealthBridgeTests/HealthAuthorizationManagerTests -only-testing:HealthBridgeTests/HealthKitReaderTests`

Expected: FAIL because authorization and reader abstractions are absent.

- [ ] **Step 3: Implement the minimal HealthKit adapter and reader**

`requestAuthorization(toShare: Set<HKSampleType>(), read: selectedTypes)` is the only authorization call. Execute one `HKAnchoredObjectQuery` per allowlisted type. Convert `HKQuantitySample`, `HKWorkout`, `HKCategorySample`, and `HKDeletedObject` into testable records. Create one stable batch per collected change set, enqueue it, then atomically persist the new anchor plus snapshots. Do not register background delivery.

- [ ] **Step 4: Verify GREEN**

Run: `xcodebuild test -project apps/ios-healthbridge/HealthBridge.xcodeproj -scheme HealthBridge -destination 'platform=iOS Simulator,OS=17.2,name=iPhone 15 Pro' -only-testing:HealthBridgeTests/HealthAuthorizationManagerTests -only-testing:HealthBridgeTests/HealthKitReaderTests`

Expected: PASS with ordering assertions proving enqueue-before-anchor.

- [ ] **Step 5: Commit**

```bash
git add apps/ios-healthbridge/HealthBridge apps/ios-healthbridge/HealthBridgeTests
git commit -m "feat: read HealthKit changes incrementally"
```

### Task 7: Sync coordinator, onboarding, pairing, and status UI

**Files:**
- Create: `apps/ios-healthbridge/HealthBridge/App/AppModel.swift`
- Create: `apps/ios-healthbridge/HealthBridge/Sync/NetworkMonitor.swift`
- Create: `apps/ios-healthbridge/HealthBridge/Sync/SyncCoordinator.swift`
- Create: `apps/ios-healthbridge/HealthBridge/UI/OnboardingView.swift`
- Create: `apps/ios-healthbridge/HealthBridge/UI/PairingView.swift`
- Create: `apps/ios-healthbridge/HealthBridge/UI/SyncStatusView.swift`
- Modify: `apps/ios-healthbridge/HealthBridge/App/HealthBridgeApp.swift`
- Modify: `apps/ios-healthbridge/HealthBridge/UI/RootView.swift`
- Create: `apps/ios-healthbridge/HealthBridgeTests/SyncCoordinatorTests.swift`
- Modify: `apps/ios-healthbridge/HealthBridgeUITests/HealthBridgeUITests.swift`

**Interfaces:**
- Consumes: Tasks 3–6.
- Produces: `SyncViewState`, `SyncTrigger`, actor `SyncCoordinator.sync(trigger:)`, `AppModel.requestAuthorization`, `AppModel.savePairing`, `AppModel.syncNow`, `AppModel.retryFailed`, and `AppModel.setPaused`.

- [ ] **Step 1: Write failing coordinator and UI smoke tests**

Assert missing pairing fails before HealthKit read, pause blocks reads/uploads, foreground/manual/network-restored triggers sync, concurrent triggers coalesce, local pending count and server backlog remain distinct, and error text is categorized. UI tests launch with deterministic `--ui-test-state onboarding|status|error` arguments and verify all three onboarding steps, four group labels, pairing fields, pause/resume, manual sync, local pending, server backlog, and sanitized error text.

- [ ] **Step 2: Verify RED**

Run: `xcodebuild test -project apps/ios-healthbridge/HealthBridge.xcodeproj -scheme HealthBridge -destination 'platform=iOS Simulator,OS=17.2,name=iPhone 15 Pro' -only-testing:HealthBridgeTests/SyncCoordinatorTests -only-testing:HealthBridgeUITests/HealthBridgeUITests`

Expected: FAIL because coordinator, model, and screens are absent.

- [ ] **Step 3: Implement coordinator and minimal SwiftUI flows**

Use `NWPathMonitor` only while the app runs. `SyncCoordinator` serializes and coalesces triggers. `AppModel` is `@MainActor` and publishes only bounded status metadata. Onboarding copy says data stays between iPhone and the configured local server and makes no diagnostic claim. Pairing never echoes stored secret. Status labels are exactly `本地待上传` and `Server 待处理`.

- [ ] **Step 4: Verify GREEN**

Run: `xcodebuild test -project apps/ios-healthbridge/HealthBridge.xcodeproj -scheme HealthBridge -destination 'platform=iOS Simulator,OS=17.2,name=iPhone 15 Pro' -only-testing:HealthBridgeTests/SyncCoordinatorTests -only-testing:HealthBridgeUITests/HealthBridgeUITests`

Expected: PASS for coordinator and UI smoke paths.

- [ ] **Step 5: Commit**

```bash
git add apps/ios-healthbridge
git commit -m "feat: add HealthBridge sync controls"
```

### Task 8: P5 acceptance automation, documentation, and full verification

**Files:**
- Create: `scripts/p5_acceptance.py`
- Create: `scripts/test_p5_acceptance.py`
- Create: `docs/p5_acceptance_checklist.md`
- Modify: `apps/ios-healthbridge/README.md`
- Modify: `ASSUMPTIONS.md`
- Modify: `Makefile`

**Interfaces:**
- Consumes: complete P5 app and tests.
- Produces: `make ios-healthbridge-check`, `python3 scripts/p5_acceptance.py`, and the P5 acceptance record.

- [ ] **Step 1: Write the failing scanner test**

```python
from pathlib import Path

from p5_acceptance import scan_forbidden


def test_scanner_rejects_healthkit_mutation(tmp_path: Path):
    source = tmp_path / "Forbidden.swift"
    source.write_text("HKHealthStore.save(sample)", encoding="utf-8")
    findings = scan_forbidden(tmp_path)
    assert any("HealthKit mutation" in finding for finding in findings)
```

- [ ] **Step 2: Verify RED**

Run: `PYTHONPATH=scripts python3 -m pytest scripts/test_p5_acceptance.py -v`

Expected: FAIL because `p5_acceptance.scan_forbidden` does not exist.

- [ ] **Step 3: Implement the scanner, acceptance command, and P5 docs**

`scan_forbidden(root: Path) -> list[str]` must reject `NSHealthUpdateUsageDescription`, HealthKit mutation calls, nonempty share authorization, every deferred identifier, remote analytics/cloud SDK declarations, package dependencies, and nonlocal hard-coded upload origins. The main acceptance path must also require the app/project/test deliverables, protected/excluded-from-backup persistence code, and the exact ingest/sync-status paths.

Add:

```make
ios-healthbridge-check:
	 xcodebuild test -project apps/ios-healthbridge/HealthBridge.xcodeproj -scheme HealthBridge -destination 'platform=iOS Simulator,OS=17.2,name=iPhone 15 Pro'
	 python3 scripts/p5_acceptance.py
```

Make `test` depend on `ios-healthbridge-check` after the P4 acceptance. Document setup, manual pairing, real-device signing requirements, no-write/no-sensitive boundaries, simulator command, and the unexecuted/executed state of the real-device small-data test. Record only P5 implementation assumptions in `ASSUMPTIONS.md`.

Run: `PYTHONPATH=scripts python3 -m pytest scripts/test_p5_acceptance.py -v && python3 scripts/p5_acceptance.py`

Expected: PASS for the scanner regression and the complete P5 static acceptance.

- [ ] **Step 4: Run targeted and repository verification**

Run:

```bash
make ios-healthbridge-check
make test
git diff --check
```

Expected: simulator unit/UI tests PASS; static P5 acceptance PASS; existing P0–P4 suite PASS; no whitespace errors.

- [ ] **Step 5: Perform the P5 contract audit**

Read `mvp_task_package/phases/P5_ios_healthbridge_app.md` line by line and mark each acceptance statement in `docs/p5_acceptance_checklist.md` with executable evidence. If no signed physical iPhone is connected, mark the real-device small-data sync as pending and do not claim that manual gate passed.

- [ ] **Step 6: Commit**

```bash
git add Makefile ASSUMPTIONS.md apps/ios-healthbridge docs/p5_acceptance_checklist.md scripts/p5_acceptance.py
git commit -m "test: add P5 HealthBridge acceptance gate"
```

## Final review and completion gate

- Request a whole-branch reviewer focused on P5 correctness, HealthKit privacy, Outbox crash/idempotency semantics, HMAC compatibility, local-only networking, UI truthfulness, and missing tests.
- Fix every Critical or Important finding and re-run its covering tests before re-review.
- Run fresh `make ios-healthbridge-check`, `make test`, and `git diff --check` after the final fix.
- Report the required P5 phase output: completed content, changed files, test commands, test results, unfinished items, acceptance status, and whether forbidden scope was touched.
