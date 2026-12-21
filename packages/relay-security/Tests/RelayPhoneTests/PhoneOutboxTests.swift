import CryptoKit
import Foundation
import RelaySecurity
import Security
import XCTest
@testable import RelayPhone

final class PhoneOutboxTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_900_000_000)

    func testActivationPOSTStatusAndResultGETShareExactlySixtyRequests() async throws {
        let f = try makeFixture(resultEnabled: true)
        let box = f.outbox()
        try await box.activate(f.pairing, uploadKey: f.upload, now: now)
        let confirmed = uuid()
        try await box.enqueue(batch: f.batch(confirmed), checkpoint: nil, now: now)
        let envelope = try XCTUnwrap(entryState(f, confirmed)["envelope"] as? Data)
        await f.relay.set(.committed(try f.receipt(for: envelope)), forBatchID: confirmed)
        _ = try await box.synchronizePass(now: now)
        try await box.enqueue(batch: f.batch(uuid()), checkpoint: nil, now: now)
        _ = try await box.synchronizePass(now: now)
        _ = try await box.synchronizePass(now: now + 61) // One due status GET, same monotonic window.
        let resultNow = now + 61
        _ = try await box.processingResults(refresh: true, now: { resultNow })
        for _ in 0..<55 { try await box.enqueue(batch: f.batch(uuid()), checkpoint: nil, now: now + 61) }
        let mixed = try await box.synchronizePass(maxRequests: 100, now: now + 61)
        XCTAssertEqual(mixed.requestsSent, 55)
        let requests = await f.relay.requests
        let activation = await f.relay.activationRequests
        let results = await f.relay.resultRequests
        XCTAssertEqual(requests.count + activation.count + results.count, 60)
        XCTAssertEqual(requests.filter { $0.httpMethod == "GET" }.count, 1)
        XCTAssertEqual(results.count, 1)
        try await box.enqueue(batch: f.batch(uuid()), checkpoint: nil, now: now + 61)
        let stopped = try await box.synchronizePass(now: now + 61)
        XCTAssertEqual(stopped.requestsSent, 0)
        XCTAssertNotNil(stopped.pacedUploadUntil)
        _ = try await box.processingResults(refresh: true, now: { resultNow })
        let stillOne = await f.relay.resultRequests.count
        XCTAssertEqual(stillOne, 1)
        f.clock.advance(by: 60)
        let resumed = try await box.synchronizePass(maxRequests: 1, now: now + 121)
        XCTAssertEqual(resumed.uploadsSent, 1)
    }

    func testResultRefreshSerializesWithOutboxAnd429EstablishesGlobalCooldown() async throws {
        let f = try makeFixture(resultEnabled: true)
        let held = HeldResponse()
        let box = PhoneOutbox(root: f.root, keys: f.keys, monotonicNow: { f.clock.now },
            sendResult: { request in await held.wait(); return try await f.relay.send(request) },
            send: { try await f.relay.send($0) })
        try await box.activate(f.pairing, uploadKey: f.upload, now: now)
        let id = uuid()
        try await box.enqueue(batch: f.batch(id), checkpoint: nil, now: now)
        let envelope = try XCTUnwrap(entryState(f, id)["envelope"] as? Data)
        await f.relay.set(.committed(try f.receipt(for: envelope)))
        _ = try await box.synchronizePass(now: now)
        await f.relay.setResultReply(.rateLimited(12))
        let instant = now
        let refresh = Task { try await box.processingResults(refresh: true, now: { instant }) }
        await held.waitUntilStarted()
        await expect(.busy) { try await box.synchronizePass(now: self.now) }
        await expect(.busy) { try await box.processingResults(refresh: true, now: { instant }) }
        await held.release()
        _ = try await refresh.value
        let deadline = await box.rateLimitDeadline(now: now)
        XCTAssertEqual(deadline, now + 12)
        try await box.enqueue(batch: f.batch(uuid()), checkpoint: nil, now: now)
        let stopped = try await box.synchronizePass(now: now)
        XCTAssertEqual(stopped.requestsSent, 0)
        XCTAssertEqual(stopped.rateLimitedUntil, deadline)
        _ = try await box.processingResults(refresh: true, now: { instant })
        let results = await f.relay.resultRequests
        XCTAssertEqual(results.count, 1)
        f.clock.advance(by: 12)
        await f.relay.set(.accepted)
        let resumed = try await box.synchronizePass(now: now + 12)
        XCTAssertEqual(resumed.requestsSent, 1)
    }

    func testUnconfirmedIDsIncludeCheckpointedButExcludeAlreadyCommittedEntries() async throws {
        let f = try makeFixture()
        let box = f.outbox()
        try await box.activate(f.pairing, uploadKey: f.upload, now: now)
        let ids = (0..<3).map { _ in uuid() }
        try await box.enqueue(batch: f.batch(ids[0]), checkpoint: nil, now: now)
        try await box.enqueue(batch: f.batch(ids[1]), checkpoint: Data("checkpoint".utf8), now: now)
        try await box.enqueue(batch: f.batch(ids[2]), checkpoint: nil, now: now)
        var old = try entryState(f, ids[2])
        old["verifiedReceipt"] = try f.receipt(for: XCTUnwrap(old["envelope"] as? Data))
        old["committedAt"] = now
        try PropertyListSerialization.data(fromPropertyList: old, format: .binary, options: 0).write(to: f.entry(ids[2]))
        let unconfirmed = try await box.unconfirmedBatchIDs()
        XCTAssertEqual(unconfirmed, [ids[0], ids[1]])
        _ = try await box.synchronizePass(now: now)
        let settled = await box.settledBatchIDs()
        XCTAssertEqual(settled, [ids[2]])
    }

    func testUploadSlidingWindowStopsAtSixtyAndResumesAtOldestDeadline() async throws {
        let fixture = try makeFixture()
        let box = fixture.outbox()
        try await box.activate(fixture.pairing, uploadKey: fixture.upload, now: now)
        fixture.clock.advance(by: 61)
        let ids = (0..<61).map { _ in uuid() }
        for id in ids { try await box.enqueue(batch: fixture.batch(id), checkpoint: nil, now: now) }
        let first = try await box.synchronizePass(maxRequests: 100, now: now)
        XCTAssertEqual(PhoneOutbox.uploadLimitPerMinute, 60)
        XCTAssertEqual(PhoneOutbox.uploadRateWindow, 60)
        XCTAssertEqual(first.requestsSent, 60)
        XCTAssertEqual(first.uploadsSent, 60)
        XCTAssertEqual(first.a2ConfirmedCount, 0)
        XCTAssertEqual(first.snapshot.pendingUpload, 1)
        XCTAssertEqual(first.snapshot.awaitingMac, 60)
        let deadline = try XCTUnwrap(first.pacedUploadUntil)
        XCTAssertEqual(deadline, try entryState(fixture, ids[0])["nextAttemptAt"] as? Date)
        XCTAssertFalse(first.hasMoreReadyWork)
        fixture.clock.advance(by: 1)
        let waiting = try await box.synchronizePass(now: now + 1)
        XCTAssertEqual(waiting.requestsSent, 0)
        XCTAssertEqual(waiting.pacedUploadUntil, deadline)
        XCTAssertEqual(try entryState(fixture, ids[60])["transientFailures"] as? Int, 0)
        fixture.clock.advance(by: 59)
        let resumed = try await box.synchronizePass(maxRequests: 1, now: deadline)
        XCTAssertEqual(resumed.uploadsSent, 1)
        XCTAssertEqual(resumed.snapshot.pendingUpload, 0)
        XCTAssertNil(resumed.pacedUploadUntil)
        XCTAssertTrue(resumed.hasMoreReadyWork, "A2 work is now due")
    }

    func testSharedWindowBlocksDueA2AndPOSTUntilTheOldestRequestExpires() async throws {
        let fixture = try makeFixture()
        let box = fixture.outbox()
        try await box.activate(fixture.pairing, uploadKey: fixture.upload, now: now)
        let awaiting = uuid()
        fixture.clock.advance(by: 61)
        try await box.enqueue(batch: fixture.batch(awaiting), checkpoint: nil, now: now - 81)
        _ = try await box.synchronizePass(now: now - 81)
        fixture.clock.advance(by: 61)
        for _ in 0..<59 { try await box.enqueue(batch: fixture.batch(uuid()), checkpoint: nil, now: now - 10) }
        let filled = try await box.synchronizePass(maxRequests: 100, now: now - 10)
        XCTAssertEqual(filled.requestsSent, 60)
        XCTAssertEqual(filled.uploadsSent, 59)
        let blocked = uuid()
        try await box.enqueue(batch: fixture.batch(blocked), checkpoint: nil, now: now - 5)
        let steps = StepRecorder()
        fixture.clock.advance(by: 1)
        let result = try await box.synchronizePass(now: now + 41, onStep: { steps.append($0) })
        XCTAssertEqual(result.requestsSent, 0)
        XCTAssertEqual(result.uploadsSent, 0)
        XCTAssertNotNil(result.pacedUploadUntil)
        XCTAssertFalse(result.hasMoreReadyWork)
        XCTAssertTrue(steps.values.isEmpty)
        fixture.clock.advance(by: 59)
        let resumed = try await box.synchronizePass(maxRequests: 1, now: now + 101, onStep: { steps.append($0) })
        XCTAssertEqual(resumed.requestsSent, 1)
        XCTAssertEqual(resumed.uploadsSent, 1)
        XCTAssertEqual(steps.values.map(\.batchID), [blocked])
    }

    func testWallClockJumpsDoNotReleaseUploadAllowance() async throws {
        for jump in [-3600.0, 3600.0] {
            let fixture = try makeFixture()
            let box = fixture.outbox()
            try await box.activate(fixture.pairing, uploadKey: fixture.upload, now: now)
            fixture.clock.advance(by: 61)
            for _ in 0..<60 { try await box.enqueue(batch: fixture.batch(uuid()), checkpoint: nil, now: now) }
            let filled = try await box.synchronizePass(maxRequests: 100, now: now)
            XCTAssertEqual(filled.uploadsSent, 60)
            try await box.enqueue(batch: fixture.batch(uuid()), checkpoint: nil, now: now - 7200)
            let changedWallTime = now + jump
            let blocked = try await box.synchronizePass(maxRequests: 100, now: changedWallTime)
            XCTAssertEqual(blocked.uploadsSent, 0)
            XCTAssertEqual(blocked.pacedUploadUntil, changedWallTime + 60)
            fixture.clock.advance(by: 59)
            let stillBlocked = try await box.synchronizePass(maxRequests: 100, now: changedWallTime + 59)
            XCTAssertEqual(stillBlocked.uploadsSent, 0)
            XCTAssertEqual(stillBlocked.pacedUploadUntil, changedWallTime + 60)
            fixture.clock.advance(by: 1)
            let resumed = try await box.synchronizePass(maxRequests: 1, now: changedWallTime + 60)
            XCTAssertEqual(resumed.uploadsSent, 1)
            XCTAssertNil(resumed.pacedUploadUntil)
        }
    }

    func testA2QueriesConsumeTheSameUploadRoleAllowance() async throws {
        let fixture = try makeFixture()
        let box = fixture.outbox()
        try await box.activate(fixture.pairing, uploadKey: fixture.upload, now: now)
        fixture.clock.advance(by: 61)
        for _ in 0..<60 { try await box.enqueue(batch: fixture.batch(uuid()), checkpoint: nil, now: now - 61) }
        _ = try await box.synchronizePass(maxRequests: 100, now: now - 61)
        fixture.clock.advance(by: 61)
        let polls = try await box.synchronizePass(maxRequests: 100, now: now)
        XCTAssertEqual(polls.requestsSent, 60)
        XCTAssertEqual(polls.uploadsSent, 0)
        for _ in 0..<60 { try await box.enqueue(batch: fixture.batch(uuid()), checkpoint: nil, now: now + 2) }
        fixture.clock.advance(by: 2)
        let uploads = try await box.synchronizePass(maxRequests: 100, now: now + 2)
        XCTAssertEqual(uploads.requestsSent, 0)
        XCTAssertEqual(uploads.uploadsSent, 0)
        XCTAssertNotNil(uploads.pacedUploadUntil)
        fixture.clock.advance(by: 58)
        let resumed = try await box.synchronizePass(maxRequests: 1, now: now + 60)
        XCTAssertEqual(resumed.uploadsSent, 1)
    }

    func testGlobal429StopsPassAndOtherEntriesWaitWithoutFailures() async throws {
        let fixture = try makeFixture()
        let box = fixture.outbox()
        try await box.activate(fixture.pairing, uploadKey: fixture.upload, now: now)
        let ids = (0..<3).map { _ in uuid() }
        for id in ids { try await box.enqueue(batch: fixture.batch(id), checkpoint: nil, now: now) }
        await fixture.relay.set(.rateLimited(45))
        await expect(.transportUnavailable) { try await box.synchronizePass(maxRequests: 24, now: self.now) }
        let deadline = try XCTUnwrap(entryState(fixture, ids[0])["nextAttemptAt"] as? Date)
        XCTAssertEqual(deadline.timeIntervalSince(now), 45, accuracy: 1)
        fixture.clock.advance(by: 1)
        let sensed = await box.rateLimitDeadline(now: now + 1)
        XCTAssertEqual(sensed, deadline)
        for elapsed in [1.0, 44.0] {
            if elapsed == 44 { fixture.clock.advance(by: 43) }
            let result = try await box.synchronizePass(maxRequests: 24, now: now + elapsed)
            XCTAssertEqual(result.requestsSent, 0)
            XCTAssertEqual(result.uploadsSent, 0)
            XCTAssertEqual(result.rateLimitedUntil, deadline)
            XCTAssertFalse(result.hasMoreReadyWork)
        }
        let requests = await fixture.relay.requests
        XCTAssertEqual(requests.count, 1)
        for id in ids.dropFirst() { XCTAssertEqual(try entryState(fixture, id)["transientFailures"] as? Int, 0) }
        await fixture.relay.set(.accepted)
        fixture.clock.advance(by: 1)
        let resumed = try await box.synchronizePass(now: deadline)
        XCTAssertEqual(resumed.requestsSent, 3)
        XCTAssertEqual(resumed.uploadsSent, 3)
        XCTAssertNil(resumed.rateLimitedUntil)
        let expired = await box.rateLimitDeadline(now: deadline)
        XCTAssertNil(expired)
    }

    func testGlobal429DelayBoundsAndPollingResponse() async throws {
        let cases: [(TimeInterval?, TimeInterval)] = [(nil, 5), (0, 5), (-1, 5), (.nan, 5),
                                                     (.infinity, 5), (0.25, 0.25), (900, 900), (1e100, 86_400)]
        for (retryAfter, expected) in cases {
            let fixture = try makeFixture()
            let box = fixture.outbox()
            try await box.activate(fixture.pairing, uploadKey: fixture.upload, now: now)
            try await box.enqueue(batch: fixture.batch(uuid()), checkpoint: nil, now: now - 61)
            _ = try await box.synchronizePass(now: now - 61)
            fixture.clock.advance(by: 61)
            await fixture.relay.set(.rateLimited(retryAfter))
            await expect(.transportUnavailable) { try await box.synchronize(now: self.now) }
            let sensed = await box.rateLimitDeadline(now: now)
            let deadline = try XCTUnwrap(sensed)
            XCTAssertEqual(deadline.timeIntervalSince(now), expected, accuracy: 0.0001)
            fixture.clock.advance(by: 0.1)
            let waiting = try await box.synchronizePass(now: now + 0.1)
            XCTAssertEqual(waiting.requestsSent, 0)
            let requests = await fixture.relay.requests
            XCTAssertEqual(requests.map(\.httpMethod), ["POST", "GET"])
        }
    }

    func testCallbacksReportA1DirectA2PollingAndLatestSnapshots() async throws {
        let fixture = try makeFixture()
        let box = fixture.outbox()
        try await box.activate(fixture.pairing, uploadKey: fixture.upload, now: now)
        let ids = (0..<3).map { _ in uuid() }
        for id in ids { try await box.enqueue(batch: fixture.batch(id), checkpoint: nil, now: now) }
        let directEnvelope = try XCTUnwrap(entryState(fixture, ids[1])["envelope"] as? Data)
        await fixture.relay.set(.committed(try fixture.receipt(for: directEnvelope)), forBatchID: ids[1])
        let steps = StepRecorder()
        let first = try await box.synchronizePass(now: now, onStep: { steps.append($0) })
        XCTAssertEqual(first.requestsSent, 3)
        XCTAssertEqual(first.uploadsSent, 3)
        XCTAssertEqual(first.a2ConfirmedCount, 1)
        XCTAssertEqual(steps.values.map(\.batchID), ids)
        XCTAssertEqual(steps.values.map(\.outcome), [.uploadedA1, .confirmedA2, .uploadedA1])
        XCTAssertEqual(steps.values.map { $0.snapshot.pendingUpload }, [2, 1, 0])
        XCTAssertEqual(steps.values.map { $0.snapshot.awaitingMac }, [1, 1, 2])
        XCTAssertEqual(steps.values.last?.snapshot, first.snapshot)
        let firstEnvelope = try XCTUnwrap(entryState(fixture, ids[0])["envelope"] as? Data)
        await fixture.relay.set(.committed(try fixture.receipt(for: firstEnvelope)), forBatchID: ids[0])
        await fixture.relay.set(.quarantined, forBatchID: ids[2])
        let polled = try await box.synchronizePass(maxRequests: 1, now: now + 61, onStep: { steps.append($0) })
        XCTAssertEqual(polled.requestsSent, 1)
        XCTAssertEqual(polled.uploadsSent, 0)
        XCTAssertEqual(polled.a2ConfirmedCount, 1)
        XCTAssertTrue(polled.hasMoreReadyWork)
        XCTAssertEqual(steps.values.last?.outcome, .confirmedA2)
        XCTAssertEqual(steps.values.last?.snapshot, polled.snapshot)
        let quarantined = try await box.synchronizePass(now: now + 62, onStep: { steps.append($0) })
        XCTAssertEqual(steps.values.last?.outcome, .quarantined)
        XCTAssertEqual(steps.values.last?.snapshot, quarantined.snapshot)
        XCTAssertEqual(quarantined.a2ConfirmedCount, 0)
        XCTAssertEqual(quarantined.snapshot.needsAttention, 1)
        XCTAssertFalse(quarantined.hasMoreReadyWork)
        await fixture.relay.set(.rejected(410), forBatchID: ids[2])
        let renewed = try await box.synchronizePass(now: now + 123, onStep: { steps.append($0) })
        XCTAssertEqual(steps.values.last?.outcome, .renewed)
        XCTAssertEqual(steps.values.last?.snapshot, renewed.snapshot)
        XCTAssertEqual(renewed.uploadsSent, 0)
        XCTAssertEqual(renewed.snapshot.pendingUpload, 1)
        XCTAssertTrue(renewed.hasMoreReadyWork)
    }

    func testVerifiedLocalReceiptSettlesBeforeGlobalCooldownWithNoHTTP() async throws {
        let fixture = try makeFixture()
        let box = fixture.outbox()
        try await box.activate(fixture.pairing, uploadKey: fixture.upload, now: now)
        let ids = (0..<3).map { _ in uuid() }
        for id in ids { try await box.enqueue(batch: fixture.batch(id), checkpoint: nil, now: now) }
        await fixture.relay.set(.rateLimited(45))
        await expect(.transportUnavailable) { try await box.synchronizePass(now: self.now) }
        // Restore the durable state left after A2 verification but before file cleanup.
        var local = try entryState(fixture, ids[1])
        local["verifiedReceipt"] = try fixture.receipt(for: XCTUnwrap(local["envelope"] as? Data))
        local["committedAt"] = now
        local["accepted"] = true
        try PropertyListSerialization.data(fromPropertyList: local, format: .binary, options: 0).write(to: fixture.entry(ids[1]))
        // Explicit attention retries can also have distantPast scheduling; local
        // settlement must precede even an older network entry with that deadline.
        var earlier = try entryState(fixture, ids[0])
        earlier["nextAttemptAt"] = Date.distantPast
        try PropertyListSerialization.data(fromPropertyList: earlier, format: .binary, options: 0).write(to: fixture.entry(ids[0]))
        let steps = StepRecorder()
        let result = try await box.synchronizePass(maxRequests: 1, now: now + 1, onStep: { steps.append($0) })
        XCTAssertEqual(result.requestsSent, 0)
        XCTAssertEqual(result.uploadsSent, 0)
        XCTAssertEqual(result.a2ConfirmedCount, 1)
        XCTAssertNotNil(result.rateLimitedUntil)
        XCTAssertFalse(result.hasMoreReadyWork)
        XCTAssertEqual(steps.values.map(\.outcome), [.settledLocalReceipt])
        XCTAssertEqual(steps.values.map(\.batchID), [ids[1]])
        XCTAssertEqual(steps.values.last?.snapshot, result.snapshot)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.entry(ids[1]).path))
        let requests = await fixture.relay.requests
        XCTAssertEqual(requests.count, 1)
    }

    func testBalancedPassBorrowsUnusedPollSlotsAndRespectsDueTimeAndFIFO() async throws {
        let f = try makeFixture()
        let box = f.outbox()
        try await box.activate(f.pairing, uploadKey: f.upload, now: now)
        let old = uuid()
        try await box.enqueue(batch: f.batch(old), checkpoint: nil, now: now - 90)
        _ = try await box.synchronizePass(now: now - 90)
        let uploads = (0..<7).map { _ in uuid() }
        for id in uploads { try await box.enqueue(batch: f.batch(id), checkpoint: nil, now: now) }
        try await box.enqueue(batch: f.batch(uuid()), checkpoint: nil, now: now + 30)
        let steps = StepRecorder()
        let pass = try await box.synchronizePass(maxRequests: 10, balanceUploads: true,
            now: now, onStep: { steps.append($0) })
        XCTAssertEqual(steps.values.map(\.batchID), [uploads[0], old] + Array(uploads.dropFirst()))
        XCTAssertEqual(pass.requestsSent, 8)
        XCTAssertEqual(pass.uploadsSent, 7)
        XCTAssertEqual(pass.snapshot.pendingUpload, 1)
        XCTAssertEqual(pass.snapshot.awaitingMac, 8)
    }

    func testRequestBudgetClampsToOneAndLegacySynchronizeKeepsEight() async throws {
        let fixture = try makeFixture()
        let box = fixture.outbox()
        try await box.activate(fixture.pairing, uploadKey: fixture.upload, now: now)
        for _ in 0..<12 { try await box.enqueue(batch: fixture.batch(uuid()), checkpoint: nil, now: now) }
        for (budget, elapsed) in [(0, 0.0), (Int.min, 1.0)] {
            let result = try await box.synchronizePass(maxRequests: budget, now: now + elapsed)
            XCTAssertEqual(result.requestsSent, 1)
            XCTAssertEqual(result.uploadsSent, 1)
            XCTAssertTrue(result.hasMoreReadyWork)
        }
        let legacy = try await box.synchronize(now: now + 2)
        XCTAssertEqual(legacy.awaitingMac, 10)
        XCTAssertEqual(legacy.pendingUpload, 2)
        let last = try await box.synchronizePass(maxRequests: Int.max, now: now + 3)
        XCTAssertEqual(last.requestsSent, 2)
        XCTAssertFalse(last.hasMoreReadyWork)
        let requests = await fixture.relay.requests
        XCTAssertEqual(requests.count, 12)
    }

    func testDisconnectAndDeletionPreserveServerCooldownForSameDevice() async throws {
        let fixture = try makeFixture()
        let box = fixture.outbox()
        try await box.activate(fixture.pairing, uploadKey: fixture.upload, now: now)
        try await box.enqueue(batch: fixture.batch(uuid()), checkpoint: nil, now: now)
        await fixture.relay.set(.rateLimited(45))
        await expect(.transportUnavailable) { try await box.synchronizePass(now: self.now) }
        try await box.disconnect()
        let disconnected = await box.rateLimitDeadline(now: now)
        XCTAssertEqual(disconnected, now + 45)
        await expect(.transportUnavailable) { try await box.activate(fixture.pairing, uploadKey: fixture.upload, now: self.now) }
        fixture.clock.advance(by: 46)
        try await box.activate(fixture.pairing, uploadKey: fixture.upload, now: now)
        await expect(.transportUnavailable) { try await box.synchronizePass(now: self.now + 46) }
        try await box.deleteLocalData {}
        let deleted = await box.rateLimitDeadline(now: now + 46)
        XCTAssertEqual(deleted, now + 91)
    }

    func testDisconnectAndDeletionPreserveSameDeviceRequestWindow() async throws {
        for deleting in [false, true] {
            let fixture = try makeFixture()
            let box = fixture.outbox()
            try await box.activate(fixture.pairing, uploadKey: fixture.upload, now: now)
            fixture.clock.advance(by: 61)
            for _ in 0..<60 { try await box.enqueue(batch: fixture.batch(uuid()), checkpoint: nil, now: now) }
            _ = try await box.synchronizePass(maxRequests: 100, now: now)
            if deleting {
                try await box.deleteLocalData {}
                try fixture.keys.saveNew(fixture.device.rawRepresentation, warehouseID: fixture.pairing.warehouseID,
                                         purpose: .deviceSignature, keyID: fixture.pairing.deviceSigningKeyID)
            } else {
                try await box.disconnect()
            }
            await expect(.transportUnavailable) { try await box.activate(fixture.pairing, uploadKey: fixture.upload, now: self.now + 1) }
            fixture.clock.advance(by: 61)
            try await box.activate(fixture.pairing, uploadKey: fixture.upload, now: now + 1)
            try await box.enqueue(batch: fixture.batch(uuid()), checkpoint: nil, now: now + 1)
            let resumed = try await box.synchronizePass(now: now + 1)
            XCTAssertEqual(resumed.uploadsSent, 1)
            XCTAssertNil(resumed.pacedUploadUntil)
        }
    }

    func testPaused429StillSetsGlobalDeadlineAndPassRejectsReentrancy() async throws {
        let fixture = try makeFixture()
        let gate = HeldResponse()
        let paused = LockedFlag()
        let box = PhoneOutbox(root: fixture.root, keys: fixture.keys, send: { request in
            if request.httpMethod == "POST" { await gate.wait() }
            return try await fixture.relay.send(request)
        })
        try await box.activate(fixture.pairing, uploadKey: fixture.upload, now: now)
        try await box.enqueue(batch: fixture.batch(uuid()), checkpoint: nil, now: now)
        await fixture.relay.set(.rateLimited(45))
        let instant = now
        let running = Task { try await box.synchronizePass(shouldContinue: { !paused.value }, now: instant) }
        await gate.waitUntilStarted()
        await expect(.busy) { try await box.synchronizePass(now: instant) }
        try await box.enqueue(batch: fixture.batch(uuid()), checkpoint: nil, now: now)
        paused.value = true
        await gate.release()
        await expect(.transportUnavailable) { try await running.value }
        let waiting = try await box.synchronizePass(now: now + 1)
        XCTAssertEqual(waiting.requestsSent, 0)
        XCTAssertNotNil(waiting.rateLimitedUntil)
        let requests = await fixture.relay.requests
        XCTAssertEqual(requests.count, 1)
    }

    func testWallClockJumpsDoNotChangeGlobal429Cooldown() async throws {
        for jump in [-3600.0, 3600.0] {
            let fixture = try makeFixture()
            let box = fixture.outbox()
            try await box.activate(fixture.pairing, uploadKey: fixture.upload, now: now)
            for _ in 0..<2 { try await box.enqueue(batch: fixture.batch(uuid()), checkpoint: nil, now: now - 7200) }
            await fixture.relay.set(.rateLimited(45))
            await expect(.transportUnavailable) { try await box.synchronizePass(now: self.now) }
            let changedWallTime = now + jump
            let sensed = await box.rateLimitDeadline(now: changedWallTime)
            XCTAssertEqual(sensed, changedWallTime + 45)
            let blocked = try await box.synchronizePass(now: changedWallTime)
            XCTAssertEqual(blocked.requestsSent, 0)
            XCTAssertEqual(blocked.rateLimitedUntil, changedWallTime + 45)
            fixture.clock.advance(by: 44)
            let stillBlocked = try await box.synchronizePass(now: changedWallTime + 44)
            XCTAssertEqual(stillBlocked.requestsSent, 0)
            XCTAssertEqual(stillBlocked.rateLimitedUntil, changedWallTime + 45)
            fixture.clock.advance(by: 1)
            await fixture.relay.set(.accepted)
            let resumed = try await box.synchronizePass(now: changedWallTime + 45)
            XCTAssertNil(resumed.rateLimitedUntil)
            // The persisted per-entry wall-clock deadline remains unchanged.
            XCTAssertEqual(resumed.uploadsSent, jump > 0 ? 2 : 1)
            let expired = await box.rateLimitDeadline(now: changedWallTime + 45)
            XCTAssertNil(expired)
        }
    }

    func testRetryAfterNineHundredSecondsIsNotTruncated() async throws {
        let fixture = try makeFixture()
        let box = fixture.outbox()
        try await box.activate(fixture.pairing, uploadKey: fixture.upload, now: now)
        let first = uuid()
        try await box.enqueue(batch: fixture.batch(first), checkpoint: nil, now: now)
        try await box.enqueue(batch: fixture.batch(uuid()), checkpoint: nil, now: now)
        await fixture.relay.set(.rateLimited(900))
        await expect(.transportUnavailable) { try await box.synchronizePass(now: self.now) }
        XCTAssertEqual(try entryState(fixture, first)["nextAttemptAt"] as? Date, now + 900)
        fixture.clock.advance(by: 300)
        for elapsed in [300.0, 899.0] {
            if elapsed == 899 { fixture.clock.advance(by: 599) }
            let result = try await box.synchronizePass(now: now + elapsed)
            XCTAssertEqual(result.requestsSent, 0)
            XCTAssertEqual(result.rateLimitedUntil, now + 900)
        }
        let beforeExpiry = await fixture.relay.requests
        XCTAssertEqual(beforeExpiry.count, 1)
        fixture.clock.advance(by: 1)
        await fixture.relay.set(.accepted)
        let resumed = try await box.synchronizePass(now: now + 900)
        XCTAssertEqual(resumed.uploadsSent, 2)
        XCTAssertNil(resumed.rateLimitedUntil)
    }

    func testCancelled429PreservesCancellationAndGlobalCooldown() async throws {
        let fixture = try makeFixture()
        let gate = HeldResponse()
        let box = PhoneOutbox(root: fixture.root, keys: fixture.keys, monotonicNow: { fixture.clock.now }, send: { request in
            if request.httpMethod == "POST" { await gate.wait() }
            return try await fixture.relay.send(request)
        })
        try await box.activate(fixture.pairing, uploadKey: fixture.upload, now: now)
        let first = uuid()
        try await box.enqueue(batch: fixture.batch(first), checkpoint: nil, now: now)
        try await box.enqueue(batch: fixture.batch(uuid()), checkpoint: nil, now: now)
        await fixture.relay.set(.rateLimited(45))
        let instant = now
        let running = Task { try await box.synchronizePass(now: instant) }
        await gate.waitUntilStarted()
        running.cancel()
        await gate.release()
        do {
            _ = try await running.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            // The received response must still establish the global cooldown.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        let deadline = await box.rateLimitDeadline(now: now)
        XCTAssertEqual(deadline, now + 45)
        let waiting = try await box.synchronizePass(now: now)
        XCTAssertEqual(waiting.requestsSent, 0)
        XCTAssertEqual(try entryState(fixture, first)["transientFailures"] as? Int, 0)
        fixture.clock.advance(by: 45)
        await fixture.relay.set(.accepted)
        let resumed = try await box.synchronizePass(now: now + 45)
        XCTAssertEqual(resumed.uploadsSent, 2)
    }

    func testPauseDuringA1WriteOrLocalSettlementSuppressesCallback() async throws {
        for localReceipt in [false, true] {
            let fixture = try makeFixture()
            let id = uuid()
            let armed = LockedFlag()
            let paused = LockedFlag()
            let box = fixture.outbox(hooks: .init(beforePublishing: { _, target in
                if armed.value && !localReceipt && target.lastPathComponent == id + ".plist" { paused.value = true }
            }, beforeRemoving: { target in
                if armed.value && localReceipt && target.lastPathComponent == id + ".plist" { paused.value = true }
            }))
            try await box.activate(fixture.pairing, uploadKey: fixture.upload, now: now)
            try await box.enqueue(batch: fixture.batch(id), checkpoint: nil, now: now)
            if localReceipt {
                var state = try entryState(fixture, id)
                state["verifiedReceipt"] = try fixture.receipt(for: XCTUnwrap(state["envelope"] as? Data))
                state["committedAt"] = now
                state["accepted"] = true
                try PropertyListSerialization.data(fromPropertyList: state, format: .binary, options: 0).write(to: fixture.entry(id))
            }
            armed.value = true
            let steps = StepRecorder()
            let accepted = LockedFlag()
            let confirmed = LockedFlag()
            let result = try await box.synchronizePass(shouldContinue: { !paused.value }, now: now,
                onActivity: { activity in
                    switch activity {
                    case .request: break
                    case .acceptedA1: accepted.value = true
                    case .confirmedA2: confirmed.value = true
                    }
                }, onStep: { steps.append($0) })
            XCTAssertTrue(paused.value)
            XCTAssertEqual(accepted.value, !localReceipt)
            XCTAssertEqual(confirmed.value, localReceipt)
            XCTAssertEqual(steps.values.map(\.outcome), localReceipt ? [.settledLocalReceipt] : [])
            XCTAssertEqual(result.uploadsSent, localReceipt ? 0 : 1)
            XCTAssertEqual(result.a2ConfirmedCount, localReceipt ? 1 : 0)
            XCTAssertEqual(result.snapshot.awaitingMac, localReceipt ? 0 : 1)
            XCTAssertEqual(FileManager.default.fileExists(atPath: fixture.entry(id).path), !localReceipt)
        }
    }

    func testTemporary404ReportsDeferredMissingForPOSTAndGET() async throws {
        for polling in [false, true] {
            let fixture = try makeFixture()
            let box = fixture.outbox()
            try await box.activate(fixture.pairing, uploadKey: fixture.upload, now: now)
            let id = uuid()
            try await box.enqueue(batch: fixture.batch(id), checkpoint: nil, now: now - 61)
            if polling {
                _ = try await box.synchronizePass(now: now - 61)
                fixture.clock.advance(by: 61)
            }
            await fixture.relay.set(.rejected(404))
            let steps = StepRecorder()
            let result = try await box.synchronizePass(now: now, onStep: { steps.append($0) })
            XCTAssertEqual(result.requestsSent, 1)
            XCTAssertEqual(result.uploadsSent, polling ? 0 : 1)
            XCTAssertEqual(result.snapshot.pendingUpload, polling ? 0 : 1)
            XCTAssertEqual(result.snapshot.awaitingMac, polling ? 1 : 0)
            XCTAssertEqual(steps.values.map(\.outcome), [.deferredMissing])
            XCTAssertEqual(steps.values.last?.snapshot, result.snapshot)
            let waiting = try await box.synchronizePass(now: now + 59)
            XCTAssertEqual(waiting.requestsSent, 0)
        }
    }

    func testFailedDisconnectOrDeletionPreservesPacingAndActivePairing() async throws {
        for deleting in [false, true] {
            for rateLimited in [false, true] {
                let fixture = try makeFixture()
                let fail = LockedFlag()
                let box = fixture.outbox(hooks: .init(beforePublishing: { _, target in
                    if fail.value && target.lastPathComponent == "owner.plist" { throw PhoneOutboxError.storageUnavailable }
                }))
                try await box.activate(fixture.pairing, uploadKey: fixture.upload, now: now)
                let count = rateLimited ? 3 : 61
                for _ in 0..<count { try await box.enqueue(batch: fixture.batch(uuid()), checkpoint: nil, now: now) }
                if rateLimited {
                    await fixture.relay.set(.rateLimited(45))
                    await expect(.transportUnavailable) { try await box.synchronizePass(now: self.now) }
                } else {
                    _ = try await box.synchronizePass(maxRequests: 100, now: now)
                }
                fail.value = true
                await expect(.storageUnavailable) {
                    if deleting { try await box.deleteLocalData {} }
                    else { try await box.disconnect() }
                }
                let active = try await box.activePairing()
                XCTAssertEqual(active, fixture.pairing)
                fail.value = false
                let waiting = try await box.synchronizePass(now: now)
                XCTAssertEqual(waiting.requestsSent, 0)
                if rateLimited { XCTAssertEqual(waiting.rateLimitedUntil, now + 45) }
                else { XCTAssertEqual(waiting.pacedUploadUntil, now + 60) }
            }
        }
    }

    func testNetworkWaitEnqueueIsIncludedInHasMoreReadyWork() async throws {
        let fixture = try makeFixture()
        let gate = HeldResponse()
        let box = PhoneOutbox(root: fixture.root, keys: fixture.keys, send: { request in
            if request.httpMethod == "POST" { await gate.wait() }
            return try await fixture.relay.send(request)
        })
        try await box.activate(fixture.pairing, uploadKey: fixture.upload, now: now)
        try await box.enqueue(batch: fixture.batch(uuid()), checkpoint: nil, now: now)
        let instant = now
        let running = Task { try await box.synchronizePass(now: instant) }
        await gate.waitUntilStarted()
        try await box.enqueue(batch: fixture.batch(uuid()), checkpoint: nil, now: now)
        await gate.release()
        let result = try await running.value
        XCTAssertEqual(result.requestsSent, 1)
        XCTAssertEqual(result.snapshot.awaitingMac, 1)
        XCTAssertEqual(result.snapshot.pendingUpload, 1)
        XCTAssertTrue(result.hasMoreReadyWork)
    }

    func testUploadWindowStartsAfterRequestConstruction() async throws {
        let fixture = try makeFixture()
        let box = fixture.outbox()
        try await box.activate(fixture.pairing, uploadKey: fixture.upload, now: now)
        fixture.clock.advance(by: 61)
        for _ in 0..<61 { try await box.enqueue(batch: fixture.batch(uuid()), checkpoint: nil, now: now) }
        let delayed = LockedFlag()
        delayed.value = true
        fixture.keys.beforeLoad = { purpose in
            if purpose == .deviceSignature && delayed.value {
                delayed.value = false
                fixture.clock.advance(by: 10)
            }
        }
        let first = try await box.synchronizePass(maxRequests: 100, now: now)
        XCTAssertEqual(first.uploadsSent, 60)
        XCTAssertEqual(first.pacedUploadUntil, now + 70)
        fixture.clock.advance(by: 50)
        let blocked = try await box.synchronizePass(now: now + 60)
        XCTAssertEqual(blocked.uploadsSent, 0)
        XCTAssertEqual(blocked.pacedUploadUntil, now + 70)
        fixture.clock.advance(by: 10)
        let resumed = try await box.synchronizePass(maxRequests: 1, now: now + 70)
        XCTAssertEqual(resumed.uploadsSent, 1)
    }

    func testPayloadPreflightAndEnqueueHonorExactWrappedLimitRawLimitAndLowercaseUUID() async throws {
        let fixture = try makeFixture()
        let box = fixture.outbox()
        try await box.activate(fixture.pairing, uploadKey: fixture.upload, now: now)
        func wrappedSize(_ raw: Data) throws -> Int {
            let body = try CanonicalJSON.object(CanonicalJSON.normalize(raw))
            return try CanonicalJSON.encode(["warehouse_id": fixture.pairing.warehouseID,
                "device_id": fixture.pairing.deviceID, "pairing_epoch": fixture.pairing.epoch,
                "batch_id": try XCTUnwrap(body["batch_id"]), "batch": body]).count
        }
        let exactID = uuid()
        let padding = try 512 * 1024 - wrappedSize(fixture.batch(exactID, padding: 0))
        let exact = fixture.batch(exactID, padding: padding)
        XCTAssertEqual(try wrappedSize(exact), 512 * 1024)
        try PhoneOutbox.validateBatchPayload(exact, pairing: fixture.pairing)
        let queued = try await box.enqueue(batch: exact, checkpoint: nil, now: now)
        XCTAssertEqual(queued, exactID)
        let plusOne = fixture.batch(uuid(), padding: padding + 1)
        XCTAssertEqual(try wrappedSize(plusOne), 512 * 1024 + 1)
        let rawTooLarge = Data(repeating: 0x20, count: 1024 * 1024 + 1)
        let uppercase = fixture.batch("AAAAAAAA-AAAA-4AAA-AAAA-AAAAAAAAAAAA")
        for (raw, expected) in [(plusOne, PhoneOutboxError.batchTooLarge),
                                (rawTooLarge, .batchTooLarge), (uppercase, .invalidBatch)] {
            XCTAssertThrowsError(try PhoneOutbox.validateBatchPayload(raw, pairing: fixture.pairing)) {
                XCTAssertEqual($0 as? PhoneOutboxError, expected)
            }
            await expect(expected) { try await box.enqueue(batch: raw, checkpoint: nil, now: self.now) }
        }
    }

    func testPayloadPreflightMatchesEnqueueForBinary64NumbersAndUnicode() async throws {
        let fixture = try makeFixture()
        let box = fixture.outbox()
        try await box.activate(fixture.pairing, uploadKey: fixture.upload, now: now)
        for value in ["0.056116920884138145", "1e-7", "9007199254740991", "9007199254740992"] {
            let id = uuid()
            let raw = Data(#"{"batch_id":"\#(id)","device_id":"\#(fixture.pairing.deviceID)","value":\#(value),"source":"合成🧪"}"#.utf8)
            let before = try await box.snapshot()
            try PhoneOutbox.validateBatchPayload(raw, pairing: fixture.pairing)
            let after = try await box.snapshot()
            XCTAssertEqual(after, before, "preflight must have no side effects")
            let queued = try await box.enqueue(batch: raw, checkpoint: Data([1]), now: now)
            XCTAssertEqual(queued, id)
            let checkpoint = try await box.checkpoint(for: id)
            XCTAssertEqual(checkpoint, Data([1]))
        }
    }

    func testPayloadPreflightAndEnqueueRejectInvalidNumbersIdentityUnicodeAndSizeEqually() async throws {
        let fixture = try makeFixture()
        let box = fixture.outbox()
        try await box.activate(fixture.pairing, uploadKey: fixture.upload, now: now)
        let id = uuid()
        let invalidValues = ["NaN", "Infinity", "-Infinity", "1e999", #""\ud800""#]
        var cases = invalidValues.map { value in
            (Data(#"{"batch_id":"\#(id)","device_id":"\#(fixture.pairing.deviceID)","value":\#(value)}"#.utf8), PhoneOutboxError.invalidBatch)
        }
        cases.append((Data(#"{"batch_id":"\#(id)","device_id":"wrong-device"}"#.utf8), .invalidBatch))
        cases.append((fixture.batch(id, padding: 512 * 1024), .batchTooLarge))
        // The batch alone fits; its required identity wrapper crosses the plaintext limit.
        cases.append((fixture.batch(id, padding: 512 * 1024 - 200), .batchTooLarge))
        for (raw, expected) in cases {
            XCTAssertThrowsError(try PhoneOutbox.validateBatchPayload(raw, pairing: fixture.pairing)) {
                XCTAssertEqual($0 as? PhoneOutboxError, expected)
            }
            await expect(expected) { try await box.enqueue(batch: raw, checkpoint: nil, now: self.now) }
        }
        let after = try await box.snapshot()
        XCTAssertEqual(after.unconfirmedCount, 0)
    }

    func testNativeUnsafeIntegersRemainRejectedBeforePayloadSerialization() throws {
        // Preserve the existing distinction: native unsafe integers are rejected, binary64 is supported.
        // Raw JSON has no native Int/Double distinction once normalized; do not change the JCS contract.
        let fixture = try makeFixture()
        for value in [Int64(9_007_199_254_740_992), Int64(9_007_199_254_740_993)] {
            let object: [String: Any] = ["device_id": fixture.pairing.deviceID, "batch_id": uuid(), "value": value]
            XCTAssertThrowsError(try CanonicalJSON.encode(object))
        }
        XCTAssertThrowsError(try CanonicalJSON.encode(["value": NSDecimalNumber(string: "9007199254740993")]))
    }

    func testEqualTimestampBatchesUploadInEnqueueOrderAfterRestart() async throws {
        let fixture = try makeFixture()
        let box = fixture.outbox()
        try await box.activate(fixture.pairing, uploadKey: fixture.upload, now: now)
        let first = "ffffffff-ffff-4fff-bfff-ffffffffffff"
        let second = "00000000-0000-4000-8000-000000000000"
        try await box.enqueue(batch: fixture.batch(first), checkpoint: nil, now: now)
        try await box.enqueue(batch: fixture.batch(second), checkpoint: nil, now: now)
        let reopened = fixture.outbox()
        _ = try await reopened.synchronize(now: now)
        let requests = await fixture.relay.requests
        let uploaded = try requests.compactMap { request -> String? in
            guard let body = request.httpBody else { return nil }
            let object = try CanonicalJSON.object(body)
            let header = try XCTUnwrap(object["header"] as? [String: Any])
            return try XCTUnwrap(header["batch_id"] as? String)
        }
        XCTAssertEqual(uploaded, [first, second])
    }

    func testLegacyPlistsAndStaleCounterRetainReadyOrderWithoutDelayingUploads() async throws {
        let fixture = try makeFixture()
        let box = fixture.outbox()
        try await box.activate(fixture.pairing, uploadKey: fixture.upload, now: now)
        let first = "ffffffff-ffff-4fff-bfff-ffffffffffff"
        let second = "eeeeeeee-eeee-4eee-beee-eeeeeeeeeeee"
        let third = "00000000-0000-4000-8000-000000000000"
        try await box.enqueue(batch: fixture.batch(first), checkpoint: nil, now: now)
        func rewrite(_ url: URL, _ update: (inout [String: Any]) -> Void) throws {
            var object = try XCTUnwrap(PropertyListSerialization.propertyList(
                from: Data(contentsOf: url), options: [], format: nil) as? [String: Any])
            update(&object)
            try PropertyListSerialization.data(fromPropertyList: object, format: .binary, options: 0).write(to: url)
        }
        let owner = fixture.root.appendingPathComponent("owner.plist")
        try rewrite(owner) { $0.removeValue(forKey: "nextSequence") }
        try rewrite(fixture.entry(first)) { $0.removeValue(forKey: "sequence") }
        let reopened = fixture.outbox()
        try await reopened.enqueue(batch: fixture.batch(second), checkpoint: nil, now: now)
        // A persisted entry remains authoritative when the control counter lags.
        try rewrite(fixture.entry(second)) { $0["sequence"] = UInt64(9) }
        try rewrite(owner) { $0["nextSequence"] = UInt64(1) }
        try await reopened.enqueue(batch: fixture.batch(third), checkpoint: nil, now: now)
        _ = try await fixture.outbox().synchronize(now: now)
        let requests = await fixture.relay.requests
        let uploaded = try requests.compactMap { request -> String? in
            guard let body = request.httpBody else { return nil }
            let object = try CanonicalJSON.object(body)
            let header = try XCTUnwrap(object["header"] as? [String: Any])
            return try XCTUnwrap(header["batch_id"] as? String)
        }
        XCTAssertEqual(uploaded, [first, second, third])
    }

    func testAcknowledgementCannotOverwriteSequenceAllocatedDuringNetworkWait() async throws {
        let fixture = try makeFixture()
        let gate = HeldResponse()
        let hold = LockedFlag()
        let box = PhoneOutbox(root: fixture.root, keys: fixture.keys, send: { request in
            if hold.value && request.httpMethod == "GET" { await gate.wait() }
            return try await fixture.relay.send(request)
        })
        try await box.activate(fixture.pairing, uploadKey: fixture.upload, now: now)
        try await box.enqueue(batch: fixture.batch(uuid()), checkpoint: nil, now: now)
        _ = try await box.synchronize(now: now)
        let envelope = try await fixture.firstEnvelope()
        await fixture.relay.set(.committed(try fixture.receipt(for: envelope)))
        hold.value = true
        let instant = now + 61
        let running = Task { try await box.synchronize(now: instant) }
        await gate.waitUntilStarted()
        try await box.enqueue(batch: fixture.batch(uuid()), checkpoint: nil, now: instant)
        await gate.release()
        _ = try await running.value
        let owner = try XCTUnwrap(PropertyListSerialization.propertyList(
            from: Data(contentsOf: fixture.root.appendingPathComponent("owner.plist")),
            options: [], format: nil) as? [String: Any])
        XCTAssertEqual(owner["nextSequence"] as? UInt64, 3)
    }

    func testResultsAnchorPrecedesA2ReleaseAndRejectsKnownDenialEvenIfCleanupFails() async throws {
        let fixture = try makeFixture(resultEnabled: true)
        let fail = LockedFlag()
        let box = fixture.outbox(resultHooks: .init(beforePublishing: { _, target in
            if fail.value && target.pathExtension == "plist" {
                throw PhoneOutboxError.storageUnavailable
            }
        }))
        try await box.activate(fixture.pairing, uploadKey: fixture.upload, now: now)
        let before = try await box.processingResults(refresh: true, now: { self.now })
        XCTAssertEqual(before?.availability, .noResult)
        let id = uuid()
        try await box.enqueue(batch: fixture.batch(id), checkpoint: nil, now: now)
        let a1 = try await box.synchronize(now: now)
        XCTAssertEqual(a1.unconfirmedCount, 1)
        let afterA1 = try await box.processingResults(refresh: true, now: { self.now })
        XCTAssertEqual(afterA1?.availability, .noResult)
        let resultRequests = await fixture.relay.resultRequests
        XCTAssertTrue(resultRequests.isEmpty)

        let envelope = try await fixture.firstEnvelope()
        let receipt = try fixture.receipt(for: envelope)
        await fixture.relay.set(.committed(receipt))
        fail.value = true
        await expect(.storageUnavailable) { try await box.synchronize(now: self.now + 61) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.entry(id).path))
        fail.value = false
        let a2 = try await box.synchronize(now: now + 62)
        XCTAssertEqual(a2.unconfirmedCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.entry(id).path))
        let instant = now + 65
        let waiting = try await box.processingResults(refresh: true, now: { instant })
        XCTAssertEqual(waiting?.availability, .waiting)
        XCTAssertNil(waiting?.latest)

        let (binding, wire) = try fixture.result(for: receipt, readyAt: now + 63, steps: 123_400)
        await fixture.relay.setResult(envelopeID: binding.envelopeID, body: wire)
        let retrieved = try await box.processingResults(refresh: true, now: { instant })
        XCTAssertEqual(retrieved?.latest?.binding, binding)
        XCTAssertEqual(retrieved?.latest?.dailyMetrics.first?.stepsX100, 123_400)
        #if DEBUG
        let nativeEvidence = try await box.resultAcceptanceEvidence(for: retrieved?.latest, now: instant)
        let object = try CanonicalJSON.object(XCTUnwrap(nativeEvidence))
        let proof = try XCTUnwrap(object["proof"] as? [String: Any])
        XCTAssertEqual(proof["ciphertext_sha256"] as? String, PhoneRelayHTTP.digest(wire))
        XCTAssertEqual(proof["order"] as? Int, 1)
        XCTAssertEqual(proof["commit_sha256"] as? String, PhoneRelayHTTP.digest(Data(binding.commitID.utf8)))
        let mismatched = RelayResultBody(binding: binding, completedAt: 1, dailyMetrics: [])
        let unverified = try await box.resultAcceptanceEvidence(for: mismatched, now: instant)
        XCTAssertNil(unverified)
        #endif
        let resultFile = try XCTUnwrap(FileManager.default.contentsOfDirectory(
            at: fixture.root.appendingPathExtension("results"), includingPropertiesForKeys: [.isExcludedFromBackupKey]
        ).first)
        let raw = try Data(contentsOf: resultFile)
        XCTAssertNotNil(raw.range(of: wire))
        XCTAssertNil(raw.range(of: receipt))
        XCTAssertNil(raw.range(of: Data("steps_x100".utf8)))
        XCTAssertEqual(try resultFile.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)

        // Receive an actual sync 401 while the result cache is present, then fail only its purge write.
        try await box.enqueue(batch: fixture.batch(uuid()), checkpoint: nil, now: now + 66)
        await fixture.relay.set(.rejected(401))
        fail.value = true
        await expect(.storageUnavailable) { try await box.synchronize(now: self.now + 66) }
        let denied = await box.processingResultsAuthorizationDenied()
        XCTAssertTrue(denied)
        XCTAssertTrue(FileManager.default.fileExists(atPath: resultFile.path))
        let reopened = fixture.outbox()
        for actor in [box, reopened] {
            let reply = try await actor.processingResults(refresh: true, now: { instant })
            XCTAssertEqual(reply?.availability, .authorizationDenied)
            XCTAssertNil(reply?.latest)
        }
        fail.value = false
        try await box.disconnect()
        try await box.deleteLocalData(clearCheckpoint: {})
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: resultFile.deletingLastPathComponent().path), [])
        let resultKey = try XCTUnwrap(fixture.pairing.resultKeys?.recipientKeyID)
        XCTAssertThrowsError(try fixture.keys.load(warehouseID: fixture.pairing.warehouseID,
                                                  purpose: .resultRecipient, keyID: resultKey))
    }

    func testResultsRefreshUsesA2OrderAndDisconnectRetainsOnlyBindingAndIdentity() async throws {
        let fixture = try makeFixture(resultEnabled: true)
        let box = fixture.outbox()
        try await box.activate(fixture.pairing, uploadKey: fixture.upload, now: now)
        var bindings: [RelayResultBinding] = []
        var wires: [Data] = []
        for offset in [0.0, 120.0] {
            let start = now + offset
            await fixture.relay.set(.accepted)
            try await box.enqueue(batch: fixture.batch(uuid()), checkpoint: nil, now: start)
            _ = try await box.synchronize(now: start)
            let requests = await fixture.relay.requests
            let envelope = try XCTUnwrap(requests.last?.httpBody)
            let receipt = try fixture.receipt(for: envelope)
            await fixture.relay.set(.committed(receipt))
            _ = try await box.synchronize(now: start + 61)
            // The older A2 has a later processing time. It must not win the display order.
            let (binding, wire) = try fixture.result(for: receipt, readyAt: start + (offset == 0 ? 500 : 63), steps: Int64(offset))
            bindings.append(binding)
            wires.append(wire)
        }
        let clock = now + 600
        await fixture.relay.setResult(envelopeID: bindings[0].envelopeID, body: wires[0])
        let older = try await box.processingResults(refresh: true, now: { clock })
        XCTAssertTrue(older?.waitingForMoreRecent == true)
        XCTAssertEqual(older?.latest?.binding, bindings[0])
        await fixture.relay.setResult(envelopeID: bindings[1].envelopeID, body: wires[1])
        let newer = try await box.processingResults(refresh: true, now: { clock })
        XCTAssertEqual(newer?.latest?.binding, bindings[1])
        XCTAssertLessThan(try XCTUnwrap(newer?.latest?.completedAt), try XCTUnwrap(older?.latest?.completedAt))
        try await box.disconnect()
        let detached = try await box.processingResults()
        XCTAssertNil(detached)
        let keyID = try XCTUnwrap(fixture.pairing.resultKeys?.recipientKeyID)
        XCTAssertNoThrow(try fixture.keys.load(warehouseID: fixture.pairing.warehouseID, purpose: .resultRecipient, keyID: keyID))
        try await box.activate(fixture.pairing, uploadKey: fixture.upload, now: clock)
        await fixture.relay.setResult(envelopeID: bindings[1].envelopeID, body: nil)
        let requestCountBeforeReconnectRead = await fixture.relay.resultRequests.count
        let stale = try await box.processingResults(refresh: true, now: { clock })
        XCTAssertNil(stale?.latest)
        XCTAssertEqual(stale?.availability, .noResult)
        let requests = await fixture.relay.resultRequests
        XCTAssertEqual(requests.count, requestCountBeforeReconnectRead + 1)
        XCTAssertEqual(requests.last?.url?.path, "/relay/v1/envelopes/\(bindings[1].envelopeID)/result")
        XCTAssertTrue(requests.allSatisfy { $0.httpMethod == "GET" && $0.httpBody == nil })
        XCTAssertEqual(Set(requests.compactMap { $0.value(forHTTPHeaderField: "X-Relay-Nonce") }).count, requests.count)
        try await box.deleteLocalData(clearCheckpoint: {})
    }

    func testQuarantineKeepsPollingForA2AndExpiryWithoutPhoneReset() async throws {
        for expires in [false, true] {
            let fixture = try makeFixture()
            let box = fixture.outbox()
            try await box.activate(fixture.pairing, uploadKey: fixture.upload)
            let id = uuid()
            try await box.enqueue(batch: fixture.batch(id), checkpoint: nil, now: now)
            _ = try await box.synchronize(now: now)
            let envelope = try await fixture.firstEnvelope()
            await fixture.relay.set(.quarantined)
            let quarantine = try await box.synchronize(now: now + 61)
            XCTAssertEqual(quarantine.needsAttention, 1)
            if expires { await fixture.relay.set(.rejected(410)) }
            else { await fixture.relay.set(.committed(try fixture.receipt(for: envelope))) }
            let resumed = try await box.synchronize(now: now + 122)
            XCTAssertEqual(resumed.needsAttention, 0)
            XCTAssertEqual(resumed.unconfirmedCount, expires ? 1 : 0)
            XCTAssertEqual(resumed.pendingUpload, expires ? 1 : 0)
        }
    }

    func testInterruptedActivationCannotReplaceRetryableRegistration() async throws {
        let fixture = try makeFixture()
        let box = fixture.outbox()
        let initial = try await box.canRenewTransportRegistration()
        XCTAssertTrue(initial)
        try fixture.keys.saveNew(Data(repeating: 7, count: 32), warehouseID: fixture.pairing.warehouseID,
                                 purpose: .upload, keyID: fixture.pairing.uploadKeyID)
        await expect(.credentialUnavailable) { try await box.activate(fixture.pairing, uploadKey: fixture.upload) }
        let active = try await box.activePairing()
        XCTAssertNil(active)
        let incomplete = try await box.canRenewTransportRegistration()
        XCTAssertFalse(incomplete)
        let reopened = fixture.outbox()
        let stillIncomplete = try await reopened.canRenewTransportRegistration()
        XCTAssertFalse(stillIncomplete)
        try await reopened.disconnect()
        let disconnected = try await reopened.canRenewTransportRegistration()
        XCTAssertTrue(disconnected)
    }

    func testRejectedCredentialDoesNotPublishActivePairingOrPersistUploadKey() async throws {
        let fixture = try makeFixture()
        let box = fixture.outbox()
        await fixture.relay.setActivationStatus(401)
        await expect(.relayRejected) { try await box.activate(fixture.pairing, uploadKey: fixture.upload) }
        let active = try await box.activePairing()
        XCTAssertNil(active)
        let owner = try await box.owner()
        XCTAssertNil(owner)
        XCTAssertThrowsError(try fixture.keys.load(warehouseID: fixture.pairing.warehouseID, purpose: .upload,
                                                  keyID: fixture.pairing.uploadKeyID))
        let challenge = await fixture.relay.activationRequests.first
        XCTAssertEqual(challenge?.httpMethod, "GET")
        XCTAssertNil(challenge?.httpBody)
        XCTAssertTrue(RelayEnvelope.validUUID(challenge?.url?.lastPathComponent ?? ""))
        await fixture.relay.setActivationStatus(404)
        try await box.activate(fixture.pairing, uploadKey: fixture.upload)
        let recovered = try await box.activePairing()
        XCTAssertEqual(recovered, fixture.pairing)
    }

    func testCheckpointA1AndForgedOrWrongEnvelopeA2RetainBatch() async throws {
        let fixture = try makeFixture()
        let box = fixture.outbox()
        try await box.activate(fixture.pairing, uploadKey: fixture.upload)
        let batchID = uuid()
        let checkpoint = Data("synthetic-checkpoint".utf8)
        try await box.enqueue(batch: fixture.batch(batchID), checkpoint: checkpoint, now: now)

        let beforeCheckpoint = try await box.synchronize(now: now)
        XCTAssertEqual(beforeCheckpoint.pendingUpload, 1)
        let notSent = await fixture.relay.requests
        XCTAssertTrue(notSent.isEmpty)
        let storedCheckpoint = try await box.checkpoint(for: batchID)
        XCTAssertEqual(storedCheckpoint, checkpoint)
        try await box.markCheckpointCommitted(batchID)

        let afterA1 = try await box.synchronize(now: now)
        XCTAssertEqual(afterA1.awaitingMac, 1)
        XCTAssertNil(afterA1.lastCommittedAt)
        let envelope = try await fixture.firstEnvelope()
        let correctReceipt = try fixture.receipt(for: envelope)
        var forged = try CanonicalJSON.object(correctReceipt)
        forged["signature"] = RelayEnvelope.base64(Data(repeating: 9, count: 64))
        await fixture.relay.set(.committed(try CanonicalJSON.encode(forged)))
        await expect(.invalidRelayResponse) { try await box.synchronize(now: self.now + 61) }
        let afterForgery = try await box.snapshot()
        XCTAssertEqual(afterForgery.needsAttention, 1)
        XCTAssertNil(afterForgery.lastCommittedAt)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.entry(batchID).path))

        let wrongEnvelope = try RelayEnvelope.seal(
            batch: CanonicalJSON.object(CanonicalJSON.normalize(fixture.batch(batchID))),
            pairing: fixture.pairing.cryptoPairing(), signingKey: fixture.device
        )
        try await box.retryAttention()
        await fixture.relay.set(.committed(try fixture.receipt(for: wrongEnvelope)))
        await expect(.invalidRelayResponse) { try await box.synchronize(now: self.now + 62) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.entry(batchID).path))

        try await box.retryAttention()
        await fixture.relay.set(.committed(correctReceipt))
        let committed = try await box.synchronize(now: now + 63)
        XCTAssertEqual(committed.unconfirmedCount, 0)
        XCTAssertNotNil(committed.lastCommittedAt)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.entry(batchID).path))
        let requests = await fixture.relay.requests
        XCTAssertEqual(requests.map(\.httpMethod), ["POST", "GET", "GET", "GET"])
        XCTAssertEqual(Set(requests.compactMap { $0.value(forHTTPHeaderField: "X-Relay-Nonce") }).count, 4)
    }

    func testCorrectlySignedWrongEpochReceiptDoesNotReleaseBatch() async throws {
        let fixture = try makeFixture()
        let box = fixture.outbox()
        try await box.activate(fixture.pairing, uploadKey: fixture.upload)
        let batchID = uuid()
        try await box.enqueue(batch: fixture.batch(batchID), checkpoint: nil, now: now)
        let a1 = try await box.synchronize(now: now)
        XCTAssertEqual(a1.awaitingMac, 1)

        let envelope = try await fixture.firstEnvelope()
        let valid = try fixture.receipt(for: envelope)
        var wrong = try CanonicalJSON.object(valid)
        wrong.removeValue(forKey: "signature")
        wrong["pairing_epoch"] = uuid()
        let message = Data("OHA-RELAY-RECEIPT-v1\n".utf8) + (try CanonicalJSON.encode(wrong))
        let signature = try fixture.receiptKey.signature(for: message)
        XCTAssertTrue(fixture.receiptKey.publicKey.isValidSignature(signature, for: message))
        wrong["signature"] = RelayEnvelope.base64(signature)
        await fixture.relay.set(.committed(try CanonicalJSON.encode(wrong)))
        await expect(.invalidRelayResponse) { try await box.synchronize(now: self.now + 61) }
        let retained = try await box.snapshot()
        XCTAssertEqual(retained.unconfirmedCount, 1)
        XCTAssertNil(retained.lastCommittedAt)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.entry(batchID).path))

        try await box.retryAttention()
        await fixture.relay.set(.committed(valid))
        let committed = try await box.synchronize(now: now + 62)
        XCTAssertEqual(committed.unconfirmedCount, 0)
        XCTAssertNotNil(committed.lastCommittedAt)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.entry(batchID).path))
    }

    func testPersistedVerifiedReceiptFinishesCleanupAfterRestart() async throws {
        let fixture = try makeFixture()
        let id = uuid()
        let failOnce = OneShotFault()
        let box = fixture.outbox(hooks: .init(beforeRemoving: { file in
            if file.lastPathComponent == id + ".plist" { try failOnce.trigger() }
        }))
        try await box.activate(fixture.pairing, uploadKey: fixture.upload)
        try await box.enqueue(batch: fixture.batch(id), checkpoint: nil, now: now)
        _ = try await box.synchronize(now: now)
        let envelope = try await fixture.firstEnvelope()
        await fixture.relay.set(.committed(try fixture.receipt(for: envelope)))
        await expect(.storageUnavailable) { try await box.synchronize(now: self.now + 61) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.entry(id).path))
        let failedCleanup = try await box.snapshot()
        XCTAssertEqual(failedCleanup.settledBatchIDs, [id])
        XCTAssertEqual(failedCleanup.unconfirmedCount, 0)
        let settled = await box.settledBatchIDs()
        XCTAssertEqual(settled, [id])

        let reopened = fixture.outbox()
        let before = try await reopened.snapshot()
        XCTAssertEqual(before.unconfirmedCount, 0)
        XCTAssertNotNil(before.lastCommittedAt)
        let after = try await reopened.synchronize(now: now + 62)
        XCTAssertEqual(after.unconfirmedCount, before.unconfirmedCount)
        XCTAssertEqual(after.lastCommittedAt, before.lastCommittedAt)
        XCTAssertEqual(after.settledBatchIDs, [id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.entry(id).path))
        let requests = await fixture.relay.requests
        XCTAssertEqual(requests.count, 2)
    }

    func testTemporaryFailureReusesEnvelopeAndPersistent404Or410RenewsWithLimit() async throws {
        let fixture = try makeFixture()
        let box = fixture.outbox()
        try await box.activate(fixture.pairing, uploadKey: fixture.upload)
        let id = uuid()
        let batch = fixture.batch(id)
        try await box.enqueue(batch: batch, checkpoint: nil, now: now)
        await fixture.relay.set(.unavailable)
        await expect(.transportUnavailable) { try await box.synchronize(now: self.now) }
        await fixture.relay.set(.accepted)
        _ = try await box.synchronize(now: now + 6)
        let firstEnvelope = try await fixture.firstEnvelope()
        let firstID = try envelopeID(firstEnvelope)
        let firstRequests = await fixture.relay.requests
        XCTAssertEqual(firstRequests.compactMap(\.httpBody), [firstEnvelope, firstEnvelope])

        await fixture.relay.set(.rejected(404))
        for elapsed in [67.0, 200.0, 968.0] {
            _ = try await box.synchronize(now: now + elapsed)
        }
        let missingRequests = await fixture.relay.requests
        XCTAssertEqual(missingRequests.suffix(3).map { $0.url?.lastPathComponent }, [firstID, firstID, firstID])
        await fixture.relay.set(.accepted)
        _ = try await box.synchronize(now: now + 969)

        await fixture.relay.set(.rejected(410))
        _ = try await box.synchronize(now: now + 1030)
        await fixture.relay.set(.accepted)
        _ = try await box.synchronize(now: now + 1031)
        await fixture.relay.set(.rejected(410))
        let exhausted = try await box.synchronize(now: now + 1092)
        XCTAssertEqual(exhausted.needsAttention, 1)
        let exhaustedRequests = await fixture.relay.requests
        let envelopes = exhaustedRequests.compactMap(\.httpBody)
        let distinct = Array(envelopes.dropFirst())
        XCTAssertEqual(Set(try distinct.map(envelopeID)).count, 3)
        for envelope in distinct {
            let opened = try RelayEnvelope.open(envelope, pairing: fixture.pairing.cryptoPairing(),
                                                key: fixture.recipient)
            XCTAssertEqual(opened["batch_id"] as? String, id)
            XCTAssertEqual(try CanonicalJSON.encode(XCTUnwrap(opened["batch"])), try CanonicalJSON.normalize(batch))
        }
        _ = try await box.synchronize(now: now + 5000)
        let pausedRequests = await fixture.relay.requests
        XCTAssertEqual(pausedRequests.count, exhaustedRequests.count)

        try await box.retryAttention()
        _ = try await box.synchronize(now: now + 5001)
        await fixture.relay.set(.accepted)
        let explicitRetry = try await box.synchronize(now: now + 5002)
        XCTAssertEqual(explicitRetry.awaitingMac, 1)
        let afterRetry = await fixture.relay.requests
        XCTAssertEqual(Set(try afterRetry.compactMap(\.httpBody).map(envelopeID)).count, 4)
    }

    func testDisconnectRetainsOwnerAndSigningIdentityAcrossRestart() async throws {
        let fixture = try makeFixture()
        let box = fixture.outbox()
        try await box.activate(fixture.pairing, uploadKey: fixture.upload)
        try await box.enqueue(batch: fixture.batch(uuid()), checkpoint: nil, now: now)
        fixture.keys.failDeletingUpload = true
        await expect(.credentialUnavailable) { try await box.disconnect() }

        let reopened = fixture.outbox()
        XCTAssertTrue(reopened.initialDisconnectPending)
        XCTAssertFalse(reopened.initialRemovalPending)
        XCTAssertFalse(reopened.initialIsActive)
        XCTAssertEqual(reopened.initialOwner, fixture.pairing)
        await expect(.removalPending) { try await reopened.synchronize(now: self.now) }
        fixture.keys.failDeletingUpload = false
        try await reopened.disconnect()
        let owner = try await reopened.owner()
        let inactive = try await reopened.activePairing()
        XCTAssertEqual(owner, fixture.pairing)
        XCTAssertNil(inactive)
        XCTAssertThrowsError(try fixture.keys.load(warehouseID: fixture.pairing.warehouseID, purpose: .upload,
                                                  keyID: fixture.pairing.uploadKeyID))
        XCTAssertEqual(try fixture.keys.load(warehouseID: fixture.pairing.warehouseID, purpose: .deviceSignature,
                                             keyID: fixture.pairing.deviceSigningKeyID), fixture.device.rawRepresentation)

        let wrong = try fixture.replacement(origin: URL(string: "https://other.example")!)
        await expect(.ownerMismatch) { try await reopened.activate(wrong, uploadKey: fixture.upload) }
        let rotated = try fixture.replacement(uploadKeyID: uuid())
        try await reopened.activate(rotated, uploadKey: fixture.upload)
        let resumed = try await reopened.synchronize(now: now + 1)
        XCTAssertEqual(resumed.awaitingMac, 1)
        let requests = await fixture.relay.requests
        XCTAssertEqual(requests.first?.value(forHTTPHeaderField: "X-Relay-Key-Id"), rotated.uploadKeyID)
    }

    func testProtectedStagingFailedPublishAndCapacityDoNotAdvanceCheckpoint() async throws {
        let fixture = try makeFixture()
        let id = uuid()
        let failOnce = OneShotFault()
        let box = fixture.outbox(countLimit: 1, hooks: .init(
            beforeWriting: { stage in
                let attrs = try FileManager.default.attributesOfItem(atPath: stage.path)
                XCTAssertEqual(attrs[.size] as? Int, 0)
                #if os(iOS)
                XCTAssertEqual(attrs[.protectionKey] as? FileProtectionType, .complete)
                #endif
                XCTAssertEqual(try stage.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
            },
            beforePublishing: { _, destination in
                if destination.lastPathComponent == id + ".plist" { try failOnce.trigger() }
            }
        ))
        try await box.activate(fixture.pairing, uploadKey: fixture.upload)
        let checkpoint = Data("synthetic-state".utf8)
        await expect(.storageUnavailable) {
            try await box.enqueue(batch: fixture.batch(id), checkpoint: checkpoint, now: self.now)
        }
        let checkpointed = try await box.checkpointedIDs()
        XCTAssertTrue(checkpointed.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.entry(id).path))

        try await box.enqueue(batch: fixture.batch(id), checkpoint: checkpoint, now: now)
        await expect(.capacity) {
            try await box.enqueue(batch: fixture.batch(uuid()), checkpoint: checkpoint, now: self.now)
        }
        let afterFull = try await box.checkpointedIDs()
        XCTAssertEqual(afterFull, [id])
        let recoveredCheckpoint = try await box.checkpoint(for: id)
        XCTAssertEqual(recoveredCheckpoint, checkpoint)

        let byteLimited = try makeFixture()
        let limitedBox = byteLimited.outbox(bytesLimit: 3 * 1024 * 1024)
        try await limitedBox.activate(byteLimited.pairing, uploadKey: byteLimited.upload)
        await expect(.capacity) {
            try await limitedBox.enqueue(batch: byteLimited.batch(uuid()), checkpoint: checkpoint, now: self.now)
        }
        let noWrites = try await limitedBox.snapshot()
        XCTAssertEqual(noWrites.unconfirmedCount, 0)

        let oversized = try makeFixture()
        let oversizedBox = oversized.outbox()
        try await oversizedBox.activate(oversized.pairing, uploadKey: oversized.upload)
        await expect(.batchTooLarge) {
            try await oversizedBox.enqueue(batch: oversized.batch(uuid(), padding: 512 * 1024),
                                            checkpoint: checkpoint, now: self.now)
        }
        let noOversizeCheckpoint = try await oversizedBox.checkpointedIDs()
        XCTAssertTrue(noOversizeCheckpoint.isEmpty)
    }

    func testUnavailableProtectedKeyStopsUploadAndEnvelopeCreation() async throws {
        let fixture = try makeFixture()
        let box = fixture.outbox()
        try await box.activate(fixture.pairing, uploadKey: fixture.upload)
        let id = uuid()
        try await box.enqueue(batch: fixture.batch(id), checkpoint: nil, now: now)
        fixture.keys.locked = true
        await expect(.credentialUnavailable) { try await box.synchronize(now: self.now) }
        await expect(.credentialUnavailable) {
            try await box.enqueue(batch: fixture.batch(uuid()), checkpoint: Data([1]), now: self.now)
        }
        let requests = await fixture.relay.requests
        XCTAssertTrue(requests.isEmpty)
        let locked = try await box.snapshot()
        XCTAssertEqual(locked.pendingUpload, 1)
        fixture.keys.locked = false
        let afterUnlock = try await box.synchronize(now: now + 1)
        XCTAssertEqual(afterUnlock.awaitingMac, 1)
    }

    func testExplicitDeletionResumesAfterCheckpointCleanupFailureWhileDisconnected() async throws {
        let fixture = try makeFixture()
        let box = fixture.outbox()
        try await box.activate(fixture.pairing, uploadKey: fixture.upload)
        try await box.enqueue(batch: fixture.batch(uuid()), checkpoint: Data([1]), now: now)
        try await box.disconnect()
        await expect(.storageUnavailable) {
            try await box.deleteLocalData { throw PhoneOutboxError.storageUnavailable }
        }

        let reopened = fixture.outbox()
        XCTAssertTrue(reopened.initialRemovalPending)
        XCTAssertFalse(reopened.initialDisconnectPending)
        XCTAssertEqual(reopened.initialOwner, fixture.pairing)
        await expect(.removalPending) { try await reopened.activate(fixture.pairing, uploadKey: fixture.upload) }
        try await reopened.deleteLocalData {}
        let cleared = try await reopened.owner()
        XCTAssertNil(cleared)
        XCTAssertThrowsError(try fixture.keys.load(warehouseID: fixture.pairing.warehouseID, purpose: .deviceSignature,
                                                  keyID: fixture.pairing.deviceSigningKeyID))
        let requests = await fixture.relay.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testPauseDuringNetworkKeepsRequestStateAndRejectsConcurrentRemoval() async throws {
        let fixture = try makeFixture()
        let gate = HeldResponse()
        let paused = LockedFlag()
        let box = PhoneOutbox(root: fixture.root, keys: fixture.keys, send: { request in
            if request.httpMethod == "POST" { await gate.wait() }
            return try await fixture.relay.send(request)
        })
        try await box.activate(fixture.pairing, uploadKey: fixture.upload)
        try await box.enqueue(batch: fixture.batch(uuid()), checkpoint: nil, now: now)
        let syncTime = now
        let running = Task { try await box.synchronize(shouldContinue: { !paused.value }, now: syncTime) }
        await gate.waitUntilStarted()
        await expect(.busy) { try await box.disconnect() }
        await expect(.busy) { try await box.deleteLocalData {} }
        paused.value = true
        await gate.release()
        let afterPause = try await running.value
        XCTAssertEqual(afterPause.pendingUpload, 1)
        XCTAssertEqual(afterPause.awaitingMac, 0)
        let oldRequests = await fixture.relay.requests
        let resumed = try await box.synchronize(now: now + 1)
        XCTAssertEqual(resumed.awaitingMac, 1)
        let resumedRequests = await fixture.relay.requests
        XCTAssertEqual(oldRequests[0].httpBody, resumedRequests[1].httpBody)
    }

    func testQueueFilesDistinguishMissingFilesFromInvalidSizesAndLinks() async throws {
        let root = try makeFixture().root
        let files = PhoneFiles(root: root)
        let fm = FileManager.default
        XCTAssertEqual(try files.names(), [])
        XCTAssertNil(try files.read("record", limit: 3))
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        XCTAssertNil(try files.read("record", limit: 3))
        await expect(.storageUnavailable) { try files.size(of: "record") }

        let record = root.appendingPathComponent("record")
        let data = Data([1, 2, 3])
        try data.write(to: record)
        XCTAssertEqual(try files.size(of: "record"), data.count)
        XCTAssertEqual(try files.read("record", limit: data.count), data)
        await expect(.storageUnavailable) { try files.read("record", limit: 2) }
        try fm.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: record)
        try fm.createDirectory(at: root.appendingPathComponent("folder"), withIntermediateDirectories: false)
        for name in ["link", "folder"] {
            await expect(.storageUnavailable) { try files.read(name, limit: 4096) }
            await expect(.storageUnavailable) { try files.size(of: name) }
        }
        let linkedRoot = root.appendingPathComponent("linked-root")
        try fm.createSymbolicLink(at: linkedRoot, withDestinationURL: root)
        await expect(.storageUnavailable) { try PhoneFiles(root: linkedRoot).read("record", limit: 3) }
        try Data().write(to: record)
        XCTAssertEqual(try files.size(of: "record"), 0)
        await expect(.storageUnavailable) { try files.read("record", limit: 3) }
    }

    private func makeFixture(resultEnabled: Bool = false) throws -> Fixture {
        let fixture = try Fixture(resultEnabled: resultEnabled)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: fixture.root)
            try? FileManager.default.removeItem(at: fixture.root.appendingPathExtension("results"))
        }
        return fixture
    }

    private func entryState(_ fixture: Fixture, _ id: String) throws -> [String: Any] {
        try XCTUnwrap(PropertyListSerialization.propertyList(
            from: Data(contentsOf: fixture.entry(id)), options: [], format: nil) as? [String: Any])
    }

    private func expect<T>(_ error: PhoneOutboxError, _ action: () async throws -> T,
                           file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await action()
            XCTFail("Expected \(error)", file: file, line: line)
        } catch let failure as PhoneOutboxError {
            XCTAssertEqual(failure, error, file: file, line: line)
        } catch {
            XCTFail("Unexpected error type", file: file, line: line)
        }
    }
}

private struct Fixture: Sendable {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("oha-rm4-unit-" + uuid(), isDirectory: true)
    let keys = MemoryKeys()
    let relay = ScriptedRelay()
    let clock = ManualMonotonicClock()
    let device = Curve25519.Signing.PrivateKey()
    let recipient = Curve25519.KeyAgreement.PrivateKey()
    let receiptKey = Curve25519.Signing.PrivateKey()
    let resultRecipient = Curve25519.KeyAgreement.PrivateKey()
    let resultSigner = Curve25519.Signing.PrivateKey()
    let upload = Data(repeating: 65, count: 32)
    let pairing: PhonePairing

    init(resultEnabled: Bool = false) throws {
        let resultKeys = resultEnabled ? PhoneResultKeys(
            recipientKeyID: uuid(), recipientPublic: resultRecipient.publicKey.rawRepresentation,
            signingKeyID: uuid(), signingPublic: resultSigner.publicKey.rawRepresentation
        ) : nil
        pairing = try PhonePairing(
            origin: XCTUnwrap(URL(string: "https://relay.example")), warehouseID: uuid(), deviceID: uuid(), epoch: uuid(),
            recipientKeyID: uuid(), deviceSigningKeyID: uuid(), receiptKeyID: uuid(), uploadPrincipalID: uuid(),
            uploadKeyID: uuid(), recipientPublic: recipient.publicKey.rawRepresentation,
            devicePublic: device.publicKey.rawRepresentation, receiptPublic: receiptKey.publicKey.rawRepresentation,
            resultKeys: resultKeys
        )
        try keys.saveNew(device.rawRepresentation, warehouseID: pairing.warehouseID, purpose: .deviceSignature,
                         keyID: pairing.deviceSigningKeyID)
        if let resultKeys {
            try keys.saveNew(resultRecipient.rawRepresentation, warehouseID: pairing.warehouseID,
                             purpose: .resultRecipient, keyID: resultKeys.recipientKeyID)
        }
    }

    func batch(_ id: String, padding: Int = 4) -> Data {
        Data(#" { "batch_id":"\#(id)", "device_id":"\#(pairing.deviceID)", "synthetic":"\#(String(repeating: "a", count: padding))" } "#.utf8)
    }

    func entry(_ id: String) -> URL { root.appendingPathComponent(id + ".plist") }

    func outbox(
        countLimit: Int = 1000, bytesLimit: Int = 200 * 1024 * 1024, hooks: PhoneFiles.Hooks = .init(),
        resultHooks: PhoneFiles.Hooks = .init()
    ) -> PhoneOutbox {
        PhoneOutbox(root: root, keys: keys, countLimit: countLimit, bytesLimit: bytesLimit, fileHooks: hooks,
                    resultHooks: resultHooks, monotonicNow: { clock.now }, send: { try await relay.send($0) })
    }

    func replacement(origin: URL? = nil, uploadKeyID: String? = nil) throws -> PhonePairing {
        try PhonePairing(
            origin: origin ?? pairing.origin, warehouseID: pairing.warehouseID, deviceID: pairing.deviceID,
            epoch: pairing.epoch, recipientKeyID: pairing.recipientKeyID, deviceSigningKeyID: pairing.deviceSigningKeyID,
            receiptKeyID: pairing.receiptKeyID, uploadPrincipalID: pairing.uploadPrincipalID,
            uploadKeyID: uploadKeyID ?? pairing.uploadKeyID, recipientPublic: pairing.recipientPublic,
            devicePublic: pairing.devicePublic, receiptPublic: pairing.receiptPublic
        )
    }

    func firstEnvelope() async throws -> Data {
        let requests = await relay.requests
        return try XCTUnwrap(requests.first?.httpBody)
    }

    func receipt(for envelope: Data) throws -> Data {
        try RelayEnvelope.signReceipt(envelope, pairing: pairing.cryptoPairing(), key: receiptKey, commitID: uuid())
    }

    func result(for receipt: Data, readyAt: Date, steps: Int64) throws -> (RelayResultBinding, Data) {
        let fields = try XCTUnwrap(CanonicalJSON.object(receipt) as? [String: String])
        let binding = try RelayResultBinding(warehouseID: pairing.warehouseID, deviceID: pairing.deviceID, epoch: pairing.epoch,
            envelopeID: XCTUnwrap(fields["envelope_id"]), batchID: XCTUnwrap(fields["batch_id"]),
            commitID: XCTUnwrap(fields["commit_id"]), envelopeSHA256: XCTUnwrap(fields["envelope_sha256"]))
        let seconds = Int64(readyAt.timeIntervalSince1970)
        let body = RelayResultBody(binding: binding, completedAt: seconds,
            dailyMetrics: [RelayResultDay(date: "2030-03-17", stepsX100: steps, sleepCentiHours: nil)])
        let resultPairing = try pairing.resultPairing(XCTUnwrap(pairing.resultKeys))
        return (binding, try RelayResultEnvelope.seal(body, pairing: resultPairing, signingKey: resultSigner, expiresAt: seconds + 600))
    }
}

private actor ScriptedRelay {
    enum Reply {
        case accepted, quarantined, committed(Data), rejected(Int), unavailable, rateLimited(TimeInterval?)
    }

    private var reply = Reply.accepted
    private var batchReplies: [String: Reply] = [:]
    private var saved: [String: Data] = [:]
    private var activationStatus = 404
    private(set) var requests: [URLRequest] = []
    private(set) var activationRequests: [URLRequest] = []
    private(set) var resultRequests: [URLRequest] = []
    private var results: [String: Data] = [:]
    private var resultReply: Reply?

    func set(_ reply: Reply) { self.reply = reply }
    func set(_ reply: Reply, forBatchID id: String) { batchReplies[id] = reply }
    func setActivationStatus(_ code: Int) { activationStatus = code }
    func setResult(envelopeID: String, body: Data?) { results[envelopeID] = body }
    func setResultReply(_ reply: Reply) { resultReply = reply }

    func send(_ request: URLRequest) throws -> PhoneHTTPResult {
        if request.url?.lastPathComponent == "result" {
            resultRequests.append(request)
            if case .rateLimited(let delay) = resultReply {
                return PhoneHTTPResult(status: 429, body: Data(), retryAfter: delay)
            }
            let envelopeID = try XCTUnwrap(request.url?.deletingLastPathComponent().lastPathComponent)
            if let result = results[envelopeID] { return PhoneHTTPResult(status: 200, body: result) }
            return PhoneHTTPResult(status: 404, body: Data(#"{"error":"relay_request_rejected"}"#.utf8))
        }
        let id: String
        if let body = request.httpBody {
            id = try envelopeID(body)
            saved[id] = body
        } else {
            id = try XCTUnwrap(request.url?.lastPathComponent)
            if saved[id] == nil {
                activationRequests.append(request)
                return PhoneHTTPResult(status: activationStatus, body: Data(#"{"error":"relay_request_rejected"}"#.utf8))
            }
        }
        requests.append(request)
        let envelope = try XCTUnwrap(saved[id])
        let header = try XCTUnwrap(CanonicalJSON.object(envelope)["header"] as? [String: String])
        let reply = header["batch_id"].flatMap { batchReplies[$0] } ?? self.reply
        switch reply {
        case .unavailable:
            throw PhoneOutboxError.transportUnavailable
        case .rejected(let code):
            return PhoneHTTPResult(status: code, body: Data(#"{"error":"relay_request_rejected"}"#.utf8))
        case .rateLimited(let delay):
            return PhoneHTTPResult(status: 429, body: Data(#"{"error":"relay_request_rejected"}"#.utf8), retryAfter: delay)
        case .accepted, .quarantined, .committed:
            let envelope = try XCTUnwrap(saved[id])
            let hash = PhoneRelayHTTP.digest(envelope)
            let status: String
            let code: Int
            let extra: String
            if case .committed(let receipt) = reply {
                status = "committed"
                code = 200
                extra = #", "receipt": \#(String(decoding: receipt, as: UTF8.self))"#
            } else {
                if case .quarantined = reply { status = "quarantined" } else { status = "queued" }
                code = request.httpMethod == "POST" ? 202 : 200
                extra = ""
            }
            let response = """
            {
              "protocol": "oha-relay-status-v1",
              "status": "\(status)",
              "first_accepted_at": 1900000000,
              "expires_at": 1900259200,
              "envelope_id": "\(id)",
              "envelope_sha256": "\(hash)"\(extra)
            }
            """
            return PhoneHTTPResult(status: code, body: Data(response.utf8))
        }
    }
}

private final class StepRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [PhoneOutboxStep] = []
    var values: [PhoneOutboxStep] { lock.withLock { stored } }
    func append(_ step: PhoneOutboxStep) { lock.withLock { stored.append(step) } }
}

private final class ManualMonotonicClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant = ContinuousClock.now
    var now: ContinuousClock.Instant { lock.withLock { instant } }
    func advance(by seconds: TimeInterval) {
        lock.withLock { instant = instant.advanced(by: .seconds(seconds)) }
    }
}

private final class MemoryKeys: PhoneKeyAccess, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    private var isLocked = false
    private var failUploadDelete = false
    private var loadHook: (@Sendable (RelayKeyPurpose) -> Void)?

    var beforeLoad: (@Sendable (RelayKeyPurpose) -> Void)? {
        get { lock.withLock { loadHook } }
        set { lock.withLock { loadHook = newValue } }
    }

    var locked: Bool {
        get { lock.withLock { isLocked } }
        set { lock.withLock { isLocked = newValue } }
    }

    var failDeletingUpload: Bool {
        get { lock.withLock { failUploadDelete } }
        set { lock.withLock { failUploadDelete = newValue } }
    }

    func saveNew(_ data: Data, warehouseID: String, purpose: RelayKeyPurpose, keyID: String) throws {
        try lock.withLock {
            if isLocked { throw RelayError.unavailableKeychain(errSecInteractionNotAllowed) }
            let key = warehouseID + purpose.rawValue + keyID
            guard values[key] == nil else { throw RelayError.unavailableKeychain(errSecDuplicateItem) }
            values[key] = data
        }
    }

    func load(warehouseID: String, purpose: RelayKeyPurpose, keyID: String) throws -> Data {
        beforeLoad?(purpose)
        return try lock.withLock {
            if isLocked { throw RelayError.unavailableKeychain(errSecInteractionNotAllowed) }
            guard let value = values[warehouseID + purpose.rawValue + keyID] else {
                throw RelayError.unavailableKeychain(errSecItemNotFound)
            }
            return value
        }
    }

    func delete(warehouseID: String, purpose: RelayKeyPurpose, keyID: String) throws {
        try lock.withLock {
            if isLocked || (purpose == .upload && failUploadDelete) {
                throw RelayError.unavailableKeychain(errSecInteractionNotAllowed)
            }
            values[warehouseID + purpose.rawValue + keyID] = nil
        }
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false
    var value: Bool {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

private final class OneShotFault: @unchecked Sendable {
    private let lock = NSLock()
    private var didFail = false
    func trigger() throws {
        try lock.withLock {
            if !didFail {
                didFail = true
                throw PhoneOutboxError.storageUnavailable
            }
        }
    }
}

private actor HeldResponse {
    private var started = false
    private var resume: CheckedContinuation<Void, Never>?
    private var ready: CheckedContinuation<Void, Never>?

    func wait() async {
        if started { return }
        await withCheckedContinuation {
            resume = $0
            started = true
            ready?.resume()
            ready = nil
        }
    }

    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { ready = $0 }
    }

    func release() {
        resume?.resume()
        resume = nil
    }
}

private func uuid() -> String { UUID().uuidString.lowercased() }

private func envelopeID(_ raw: Data) throws -> String {
    let header = try CanonicalJSON.object(raw)["header"] as? [String: String]
    return try XCTUnwrap(header?["envelope_id"])
}
