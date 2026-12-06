import XCTest
@testable import OpenHealthMacCore

final class AgentScheduleWireTests: XCTestCase {
    func testDefaultConfigAndExactWritablePayload() throws {
        let config = try WireJSON.decode(AgentScheduleConfig.self, from: Data(ScheduleFixtures.config.utf8))
        XCTAssertFalse(config.enabled)
        XCTAssertNil(config.webhookId)
        XCTAssertEqual(config.morningStartLocal, "07:00")
        XCTAssertEqual(config.morningEndLocal, "10:30")
        XCTAssertEqual(config.morningLateCutoffLocal, "11:00")
        XCTAssertEqual(config.eveningStartLocal, "21:30")
        XCTAssertEqual(config.eveningEndLocal, "22:00")
        XCTAssertEqual(config.eveningLateCutoffLocal, "22:15")
        XCTAssertEqual(config.quietStartLocal, "22:30")
        XCTAssertEqual(config.quietEndLocal, "07:00")
        XCTAssertEqual(config.missingDataAction, .silent)
        XCTAssertTrue(config.morningEnabled && config.eveningEnabled && config.weeklyMondayEnabled)
        XCTAssertNil(config.updatedAt)
        let client = try ScheduleFixtures.admin(FixtureTransport())
        let request = try client.request(for: .saveAgentSchedule(memberId: ScheduleFixtures.member, config: config))
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(Set(payload.keys), ScheduleFixtures.writableKeys)
        XCTAssertTrue(payload["webhook_id"] is NSNull)
        XCTAssertEqual(request.url?.path, "/local/v2/members/\(ScheduleFixtures.member)/agent-schedule")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertNil(request.url?.query)
    }

    func testSnapshotPreviewRunAndSaveResponseMatchContractExactly() throws {
        let snapshot = try WireJSON.decode(AgentScheduleSnapshot.self, from: Data(ScheduleFixtures.snapshot().utf8))
        XCTAssertEqual(snapshot.memberId, ScheduleFixtures.member)
        XCTAssertEqual(snapshot.timezone, "Asia/Shanghai")
        XCTAssertEqual(snapshot.schedule, AgentScheduleConfig())
        let hook = try XCTUnwrap(snapshot.availableWebhooks.first)
        XCTAssertEqual(hook.webhookId, ScheduleFixtures.hook)
        XCTAssertEqual(hook.label, "Hermes")
        XCTAssertEqual(hook.targetUrl, "https://hooks.example.test/openhealth")
        XCTAssertTrue(hook.enabled && hook.signed && hook.compatible)
        XCTAssertEqual(hook.requiredEventTypes, snapshot.schedule.requiredEventTypes)
        XCTAssertEqual(hook.missingEventTypes, [])
        XCTAssertEqual(hook.eventTypes, FamilyWebhookEvent.scheduledEvents.map(\.rawValue).sorted())
        try assertRoundTrip(snapshot, source: ScheduleFixtures.snapshot())
        XCTAssertEqual(try object(snapshot).keys.sorted(), ["available_webhooks", "member_id", "recent_runs", "schedule", "timezone"])
        XCTAssertEqual(try object(hook).count, 9)

        let preview = try WireJSON.decode(AgentSchedulePreview.self, from: Data(ScheduleFixtures.preview.utf8))
        XCTAssertEqual(preview.localDate, "2026-12-07")
        XCTAssertEqual(preview.timezone, "Asia/Shanghai")
        XCTAssertEqual(preview.slot, .morningOutlook)
        XCTAssertFalse(preview.wouldTrigger)
        XCTAssertEqual(preview.plannedEventTypes, ["morning_outlook_due", "weekly_review_due"])
        XCTAssertEqual(preview.reason, "settling")
        XCTAssertEqual(preview.dataReadiness.rows.map(\.1), [true, true, false, true, true, false, false])
        XCTAssertEqual(try object(preview).count, 7)
        try assertRoundTrip(preview, source: ScheduleFixtures.preview)

        let result = try WireJSON.decode(AgentScheduleRunResponse.self, from: Data(ScheduleFixtures.runResponse.utf8))
        XCTAssertEqual(result.memberId, ScheduleFixtures.member)
        XCTAssertEqual(result.localDate, "2026-12-07")
        XCTAssertEqual(result.timezone, "Asia/Shanghai")
        XCTAssertEqual(result.eventId, "11111111-1111-4111-8111-111111111111")
        XCTAssertEqual(result.eventType, "batch")
        XCTAssertEqual(result.eventTypes, ["morning_outlook_due", "weekly_review_due"])
        XCTAssertEqual(result.runs.map(\.scheduleSlot), [.morningOutlook, .weeklyReview])
        try assertRoundTrip(result, source: ScheduleFixtures.runResponse)
        let run = try XCTUnwrap(result.runs.first)
        XCTAssertEqual(try object(run).count, 11)
        XCTAssertEqual(run.deliveryState, .queued)
        XCTAssertEqual(run.triggerKind, "manual_test")
        XCTAssertEqual(run.reason, "manual_test")
        XCTAssertNil(run.recordId)
        XCTAssertNil(run.httpStatus)
        XCTAssertEqual(run.eligibleAt, "2026-12-06T23:00:00Z")
        XCTAssertEqual(run.validUntil, "2026-12-07T03:00:00Z")
        XCTAssertEqual(run.updatedAt, "2026-12-06T23:00:00Z")

        let saved = try WireJSON.decode(AgentScheduleSaveResponse.self, from: Data(ScheduleFixtures.saveResponse.utf8))
        XCTAssertEqual(saved.memberId, ScheduleFixtures.member)
        XCTAssertEqual(saved.timezone, "Asia/Shanghai")
        XCTAssertTrue(saved.schedule.enabled)
        XCTAssertEqual(saved.schedule.webhookId, ScheduleFixtures.hook)
        XCTAssertEqual(saved.schedule.updatedAt, "2026-12-06T23:00:00Z")
        XCTAssertEqual(try object(saved).count, 3)
        try assertRoundTrip(saved, source: ScheduleFixtures.saveResponse)
    }

    func testSevenDeliveryStatesAndReceiverIgnoredText() throws {
        XCTAssertEqual(Set(AgentScheduleDeliveryState.allCases.map(\.rawValue)),
                       Set(["queued", "delivered", "archived", "failed", "expired", "missed_window", "cancelled"]))
        for state in AgentScheduleDeliveryState.allCases {
            let run = try WireJSON.decode(AgentScheduleRun.self, from: Data(ScheduleFixtures.run(state: state.rawValue).utf8))
            XCTAssertEqual(run.deliveryState, state)
            XCTAssertFalse(state.label.isEmpty)
            try assertRoundTrip(run, source: ScheduleFixtures.run(state: state.rawValue))
        }
        XCTAssertEqual(AgentScheduleDeliveryState.delivered.label, "接收端已受理（HTTP 2xx），等待归档")
        XCTAssertTrue(AgentScheduleText.reason("receiver_ignored").contains("batch"))
        XCTAssertTrue(AgentScheduleText.reason("receiver_ignored").contains("Hermes"))
        for reason in ["schedule_disabled", "slot_disabled", "not_monday", "webhook_unavailable", "webhook_events_missing", "quiet_hours", "already_ran_today", "missed_window", "outside_window", "waiting_for_data", "settling", "morning_ready", "morning_partial", "evening_updated", "evening_snapshot", "weekly_ready", "weekly_merged", "morning_missing_data", "evening_missing_data", "manual_test", "delivery_failed", "window_expired", "webhook_changed", "configuration_changed", "member_unavailable"] {
            XCTAssertFalse(AgentScheduleText.reason(reason).contains("执行原因："), reason)
        }
    }

    func testErrorsAndPreciseDetails() throws {
        let invalid = try WireJSON.decode(AgentScheduleSaveError.self, from: Data(#"{"error":"schedule_invalid_time_window","field":"morning_late_cutoff_local"}"#.utf8))
        XCTAssertEqual(invalid.field, "morning_late_cutoff_local")
        XCTAssertTrue(invalid.localizedDescription.contains("晨间最迟补触"))
        let missing = try WireJSON.decode(AgentScheduleSaveError.self, from: Data(#"{"error":"schedule_webhook_events_missing","missing_event_types":["weekly_review_due"]}"#.utf8))
        XCTAssertEqual(missing.missingEventTypes, ["weekly_review_due"])
        let conflict = try WireJSON.decode(AgentScheduleRunConflict.self, from: Data(ScheduleFixtures.conflict.utf8))
        XCTAssertEqual(conflict.error, "schedule_slot_already_used")
        XCTAssertEqual(conflict.scheduleSlot, .morningOutlook)
        XCTAssertEqual(conflict.localDate, "2026-12-07")
        XCTAssertEqual(conflict.recordId, ScheduleFixtures.record)
        XCTAssertEqual(conflict.deliveryState, .archived)
        try assertRoundTrip(conflict, source: ScheduleFixtures.conflict)
        let queuedJSON = #"{"error":"schedule_slot_already_used","schedule_slot":"morning_outlook","local_date":"2026-12-07","record_id":null,"delivery_state":"queued"}"#
        let queued = try WireJSON.decode(AgentScheduleRunConflict.self, from: Data(queuedJSON.utf8))
        XCTAssertNil(queued.recordId)
        try assertRoundTrip(queued, source: queuedJSON)
    }

    func testWebhookAtomicEventsSecretsRotationAndRedaction() throws {
        XCTAssertTrue(Set(FamilyWebhookEvent.scheduledEvents.map(\.rawValue)).isSubset(of: Set(FamilyWebhookEvent.allCases.map(\.rawValue))))
        XCTAssertEqual(FamilyWebhookEvent.scheduledEvents.count, 5)
        XCTAssertNil(FamilyWebhookEvent(rawValue: "batch"))
        let json = #"{"webhook_id":"33333333-3333-4333-8333-333333333333","enabled":true,"secret_hmac_b64":"synthetic_original","signing_secret":"synthetic_original","standard_webhook_secret":"whsec_synthetic_standard"}"#
        let secret = try WireJSON.decode(WebhookCreateResult.self, from: Data(json.utf8))
        XCTAssertEqual(secret.secretHmacB64, "synthetic_original")
        XCTAssertEqual(secret.signingSecret, secret.secretHmacB64)
        XCTAssertEqual(secret.standardWebhookSecret, "whsec_synthetic_standard")
        XCTAssertFalse(String(describing: secret).contains("synthetic"))
        XCTAssertFalse(String(reflecting: secret).contains("synthetic"))
        XCTAssertFalse(String(describing: secret.customMirror.children.map(\.value)).contains("synthetic"))
        let old = try WireJSON.decode(FamilyWebhookSave.self, from: Data(#"{"webhook_id":"33333333-3333-4333-8333-333333333333","enabled":true,"secret_hmac_b64":"old"}"#.utf8))
        XCTAssertNil(old.standardWebhookSecret)
        XCTAssertNil(old.signingSecret)
        let client = try ScheduleFixtures.admin(FixtureTransport())
        for rotation in [nil, false, true] as [Bool?] {
            let request = try client.request(for: .saveWebhook(memberId: ScheduleFixtures.member, webhookId: ScheduleFixtures.hook,
                label: "Hermes", targetURL: "https://hooks.example.test/openhealth", events: FamilyWebhookEvent.scheduledEvents,
                debounceSeconds: 60, enabled: true, sign: true, rotateSecret: rotation))
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
            XCTAssertEqual(body["rotate_secret"] as? Bool, rotation)
            XCTAssertEqual(body["sign"] as? Bool, true)
            XCTAssertEqual((body["event_types"] as? [String])?.count, 5)
        }
        XCTAssertTrue(FamilyWebhookSave.hermesSubscribeTemplate.contains("--skills openhealth-personal-agent"))
        XCTAssertTrue(FamilyWebhookSave.hermesSubscribeTemplate.contains("--signature generic"))
        XCTAssertTrue(FamilyWebhookSave.hermesSubscribeTemplate.contains(",batch"))
        XCTAssertFalse(FamilyWebhookSave.hermesSubscribeTemplate.contains("synthetic_original"))
    }

    func testReadAndRunRoutesOnlyUseContractParameters() throws {
        let client = try DesktopClient(config: ScheduleFixtures.readConfig(), transport: FixtureTransport())
        let request = try client.request(for: .agentSchedulePreview(.eveningReview), query: DesktopQuery(memberId: ScheduleFixtures.member))
        let query = URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(Set(query.map(\.name)), ["member_id", "slot"])
        XCTAssertEqual(query.first(where: { $0.name == "slot" })?.value, "evening_review")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-store")
        let run = try ScheduleFixtures.admin(FixtureTransport()).request(for: .runAgentSchedule(memberId: ScheduleFixtures.member, slot: .weeklyReview))
        let body = try JSONSerialization.jsonObject(with: XCTUnwrap(run.httpBody)) as? [String: String]
        XCTAssertEqual(body, ["slot": "weekly_review"])
        XCTAssertEqual(run.url?.path, "/local/v2/members/\(ScheduleFixtures.member)/agent-schedule/run")
        XCTAssertNil(run.url?.query)
    }

    func testScheduleGETSharedErrorsRetainContractCodes() async throws {
        let failures: [(Int, String, DesktopError)] = [
            (429, "busy", .busy), (429, "rate_limited", .rateLimited),
            (503, "local_storage_unavailable", .localStorageUnavailable), (503, "paused_key", .pausedKey)
        ]
        for preview in [false, true] {
            for (status, code, expected) in failures {
                let transport = ScheduleTransport()
                let path = "/local/v2/agent-schedules" + (preview ? "/preview" : "")
                await transport.respond(path: path, code: status, body: "{\"error\":\"\(code)\"}")
                let client = DesktopClient(config: try ScheduleFixtures.readConfig(), transport: transport)
                do {
                    if preview { _ = try await client.previewAgentSchedule(memberID: ScheduleFixtures.member, slot: .morningOutlook) }
                    else { _ = try await client.agentSchedules(memberID: ScheduleFixtures.member) }
                    XCTFail("Expected \(code) for \(path)")
                } catch let error as DesktopError { XCTAssertEqual(error, expected) }
            }
        }
    }

    func testMondayMergedRunConfirmationExplainsBothSlotsAndSingleDelivery() {
        var config = AgentScheduleConfig()
        for slot in [AgentScheduleSlot.morningOutlook, .weeklyReview] {
            let text = AgentScheduleText.runConfirmation(slot: slot, config: config)
            XCTAssertTrue(text.contains("同时占用今日晨间展望与周复盘两个槽位名额"))
            XCTAssertTrue(text.contains("同一次投递触达"))
            XCTAssertTrue(text.contains("周一合并开启时"))
        }
        XCTAssertFalse(AgentScheduleText.runConfirmation(slot: .eveningReview, config: config).contains("两个槽位"))
        config.morningEnabled = false
        XCTAssertFalse(AgentScheduleText.runConfirmation(slot: .weeklyReview, config: config).contains("两个槽位"))
        config.morningEnabled = true
        config.weeklyMondayEnabled = false
        XCTAssertFalse(AgentScheduleText.runConfirmation(slot: .morningOutlook, config: config).contains("两个槽位"))
    }

    private func object<T: Encodable>(_ value: T) throws -> [String: JSONValue] {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return try JSONDecoder().decode([String: JSONValue].self, from: encoder.encode(value))
    }
    private func assertRoundTrip<T: Codable & Equatable>(_ value: T, source: String, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(try object(value), try JSONDecoder().decode([String: JSONValue].self, from: Data(source.utf8)), file: file, line: line)
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        XCTAssertEqual(try WireJSON.decode(T.self, from: encoder.encode(value)), value, file: file, line: line)
    }
}

@MainActor final class AgentScheduleWorkspaceTests: XCTestCase {
    private func model(_ transport: ScheduleTransport, admin: Bool = true) throws -> WorkspaceModel {
        let read = try ScheduleFixtures.readConfig()
        let adminClient = try ScheduleFixtures.admin(transport)
        return WorkspaceModel(clientProvider: { DesktopClient(config: read, transport: transport) },
            adminClientProvider: { if admin { return adminClient }; throw DesktopAdminError.configurationMissing })
    }

    func testLoadDefaultsAndOldBackendGracefulFallback() async throws {
        for unavailable in [false, true] {
            let transport = ScheduleTransport()
            if unavailable { await transport.respond(path: "/local/v2/agent-schedules", code: 404, body: #"{"error":"not_found"}"#) }
            let model = try model(transport)
            model.section = .agentRecords
            await model.refresh()
            XCTAssertNil(model.error)
            XCTAssertEqual(model.agentScheduleUnavailable, unavailable)
            if unavailable {
                XCTAssertNil(model.agentSchedule)
                XCTAssertEqual(model.agentScheduleError, "当前后台服务暂未支持每日协作任务")
            } else {
                XCTAssertEqual(model.agentScheduleDraft, AgentScheduleConfig())
                XCTAssertFalse(model.agentScheduleHasUnsavedChanges)
                XCTAssertEqual(model.agentSchedule?.memberId, ScheduleFixtures.member)
            }
            XCTAssertNotNil(model.records)
        }
    }

    func testSuccessfulSaveAndPreviewUseSavedConfigWithoutChangingRuns() async throws {
        let transport = ScheduleTransport()
        let model = try model(transport)
        model.section = .agentRecords
        await model.refresh()
        model.agentScheduleDraft?.enabled = true
        model.agentScheduleDraft?.webhookId = ScheduleFixtures.hook
        XCTAssertTrue(model.agentScheduleHasUnsavedChanges)
        await model.previewAgentSchedule(slot: .morningOutlook)
        await model.runAgentSchedule(slot: .morningOutlook)
        let dirtyRequests = await transport.requests
        XCTAssertFalse(dirtyRequests.contains { $0.url?.path.hasSuffix("/preview") == true || $0.url?.path.hasSuffix("/run") == true })
        await model.saveAgentSchedule()
        XCTAssertTrue(model.agentSchedule?.schedule.enabled == true)
        XCTAssertEqual(model.agentScheduleDraft?.updatedAt, "2026-12-06T23:00:00Z")
        XCTAssertFalse(model.agentScheduleHasUnsavedChanges)
        XCTAssertNil(model.agentScheduleError)
        XCTAssertFalse(model.agentScheduleBusy)
        XCTAssertFalse(model.isSubmittingFamilyChange)
        let runs = model.agentSchedule?.recentRuns
        await model.previewAgentSchedule(slot: .morningOutlook)
        XCTAssertEqual(model.agentSchedulePreview?.reason, "settling")
        XCTAssertEqual(model.agentSchedule?.recentRuns, runs)
        XCTAssertNil(model.agentScheduleRunResponse)
        let requests = await transport.requests
        XCTAssertEqual(requests.filter { $0.httpMethod == "POST" }.count, 1)
    }

    func testFailedSaveKeepsDraftAndOldDisabledSnapshot() async throws {
        let failures = [
            #"{"error":"schedule_webhook_events_missing","missing_event_types":["weekly_review_due"]}"#,
            #"{"error":"schedule_invalid_time_window","field":"morning_end_local"}"#
        ]
        for failure in failures {
            let transport = ScheduleTransport()
            let model = try model(transport)
            model.section = .agentRecords
            await model.refresh()
            model.agentScheduleDraft?.enabled = true
            model.agentScheduleDraft?.morningEndLocal = "06:00"
            let draft = model.agentScheduleDraft
            await transport.respond(path: "/local/v2/members/\(ScheduleFixtures.member)/agent-schedule", code: 400, body: failure)
            await model.saveAgentSchedule()
            XCTAssertEqual(model.agentScheduleDraft, draft)
            XCTAssertEqual(model.agentSchedule?.schedule.enabled, false)
            XCTAssertTrue(model.agentScheduleHasUnsavedChanges)
            XCTAssertNotNil(model.agentScheduleSaveError)
            XCTAssertNotNil(model.agentScheduleError)
            XCTAssertFalse(model.agentScheduleBusy)
            XCTAssertFalse(model.isSubmittingFamilyChange)
            await model.refreshFully()
            XCTAssertEqual(model.agentScheduleDraft, draft)
        }
    }

    func testSharedErrorsPreserveTypedCodeAndDraft() async throws {
        for (code, status) in [("paused_key", 503), ("local_storage_unavailable", 503), ("busy", 429), ("rate_limited", 429), ("schedule_disabled", 409), ("schedule_quiet_hours", 409), ("schedule_window_expired", 409)] {
            let transport = ScheduleTransport()
            let model = try model(transport)
            model.section = .agentRecords
            await model.refresh()
            let draft = model.agentScheduleDraft
            await transport.respond(path: "/local/v2/members/\(ScheduleFixtures.member)/agent-schedule/run", code: status, body: "{\"error\":\"\(code)\"}")
            await model.runAgentSchedule(slot: .morningOutlook)
            XCTAssertEqual(model.agentScheduleSaveError?.error ?? model.agentScheduleRunConflict?.error, code)
            XCTAssertEqual(model.agentScheduleDraft, draft)
            XCTAssertNil(model.agentScheduleRunResponse)
            XCTAssertFalse(model.isSubmittingFamilyChange)
        }
    }

    func testRun202And409ConflictNavigatesArchiveOutsideCurrentPage() async throws {
        let transport = ScheduleTransport()
        let model = try model(transport)
        model.section = .agentRecords
        await model.refresh()
        await model.runAgentSchedule(slot: .morningOutlook)
        XCTAssertEqual(model.agentScheduleRunResponse?.runs.count, 2)
        XCTAssertEqual(model.agentSchedule?.recentRuns.count, 2)
        XCTAssertEqual(model.agentSchedule?.recentRuns.map(\.deliveryState), [.queued, .queued])
        await transport.respond(path: "/local/v2/members/\(ScheduleFixtures.member)/agent-schedule/run", code: 409, body: ScheduleFixtures.conflict)
        await model.runAgentSchedule(slot: .morningOutlook)
        let conflict = try XCTUnwrap(model.agentScheduleRunConflict)
        XCTAssertEqual(conflict.deliveryState, .archived)
        XCTAssertTrue(model.agentScheduleError?.contains("已归档") == true)
        await transport.respond(path: "/local/v2/records", code: 200, body: ScheduleFixtures.archiveRecords)
        await model.viewAgentScheduleArchive(recordID: try XCTUnwrap(conflict.recordId),
            slot: try XCTUnwrap(conflict.scheduleSlot), localDate: try XCTUnwrap(conflict.localDate))
        XCTAssertEqual(model.selectedRecordId, ScheduleFixtures.record)
        XCTAssertEqual(model.selectedRecord?.title, "合成归档")
        XCTAssertTrue(model.agentScheduleRecordNotice?.contains("已定位") == true)
        let requests = await transport.requests
        let archive = try XCTUnwrap(requests.last(where: { $0.url?.path == "/local/v2/records" }))
        let query = URLComponents(url: try XCTUnwrap(archive.url), resolvingAgainstBaseURL: false)?.queryItems
        XCTAssertEqual(query?.first(where: { $0.name == "from" })?.value, "2026-12-07")
        XCTAssertEqual(query?.first(where: { $0.name == "member_id" })?.value, ScheduleFixtures.member)
    }

    func test409ReloadCompletesWithoutOverwritingArchiveInEitherCompletionOrder() async throws {
        try await assertArchiveWinsBothCompletionOrders(fromConflict: true)
    }

    func testRecentRunArchiveSupersedesOrdinaryPaginationInEitherCompletionOrder() async throws {
        try await assertArchiveWinsBothCompletionOrders(fromConflict: false)
    }

    func test409ReloadPreservesInFlightWeeklyFilter() async throws {
        let transport = ScheduleTransport()
        let model = try await loadedArchiveModel(transport)
        let runPath = "/local/v2/members/\(ScheduleFixtures.member)/agent-schedule/run"
        await transport.respond(path: runPath, code: 409, body: ScheduleFixtures.conflict)
        await transport.delayNext(path: runPath)
        let run = Task { await model.runAgentSchedule(slot: .morningOutlook) }
        await transport.waitUntilDelayed()
        await transport.respond(path: "/local/v2/records", code: 200, body: ScheduleFixtures.weeklyRecords)
        await transport.delayNext(path: "/local/v2/records")
        model.setRecordFilter(.weekly)
        let filter = Task { await model.refresh() }
        await transport.waitUntilDelayed()
        let key = model.loadKey
        await transport.respond(path: "/local/v2/agent-schedules", code: 200, body: ScheduleFixtures.reloadedSnapshot)
        await transport.release(path: runPath)
        await run.value
        XCTAssertEqual(model.loadKey, key)
        assertConflictReload(model)
        await transport.release(path: "/local/v2/records")
        await filter.value
        try await assertWeeklyFilter(model, transport: transport)
        assertConflictReload(model)
    }

    func test409ReloadPreservesQueuedWeeklyFilterBeforeAndDuringConsumption() async throws {
        for consumeDuringReload in [false, true] {
            let transport = ScheduleTransport()
            let model = try await loadedArchiveModel(transport)
            let runPath = "/local/v2/members/\(ScheduleFixtures.member)/agent-schedule/run"
            await transport.respond(path: runPath, code: 409, body: ScheduleFixtures.conflict)
            await transport.delayNext(path: runPath)
            let run = Task { await model.runAgentSchedule(slot: .morningOutlook) }
            await transport.waitUntilDelayed()
            let recordsBefore = await transport.requests.filter { $0.url?.path == "/local/v2/records" }.count
            model.setRecordFilter(.weekly)
            let key = model.loadKey
            await transport.respond(path: "/local/v2/records", code: 200, body: ScheduleFixtures.weeklyRecords)
            await transport.respond(path: "/local/v2/agent-schedules", code: 200, body: ScheduleFixtures.reloadedSnapshot)
            await transport.delayNext(path: "/local/v2/agent-schedules")
            await transport.release(path: runPath)
            await transport.waitUntilDelayed(path: "/local/v2/agent-schedules")
            let recordsWhileQueued = await transport.requests.filter { $0.url?.path == "/local/v2/records" }.count
            XCTAssertEqual(recordsWhileQueued, recordsBefore)
            XCTAssertEqual(model.loadKey, key)
            if consumeDuringReload {
                // Consuming .page(.records) advances loadGeneration while the 409 snapshot is still in flight.
                await model.refresh()
                try await assertWeeklyFilter(model, transport: transport)
            }
            await transport.release(path: "/local/v2/agent-schedules")
            await run.value
            assertConflictReload(model)
            if !consumeDuringReload { await model.refresh() }
            try await assertWeeklyFilter(model, transport: transport)
            assertConflictReload(model)
        }
    }

    func test409ReloadPreservesInFlightSecondRecordPage() async throws {
        let transport = ScheduleTransport()
        let model = try await loadedArchiveModel(transport,
            records: ScheduleFixtures.recordsPage(id: ScheduleFixtures.record, title: "第一页", nextCursor: "records-page-2"))
        let runPath = "/local/v2/members/\(ScheduleFixtures.member)/agent-schedule/run"
        await transport.respond(path: runPath, code: 409, body: ScheduleFixtures.conflict)
        await transport.delayNext(path: runPath)
        let run = Task { await model.runAgentSchedule(slot: .morningOutlook) }
        await transport.waitUntilDelayed()
        await transport.respond(path: "/local/v2/records", code: 200,
            body: ScheduleFixtures.recordsPage(id: ScheduleFixtures.weeklyRecord, title: "第二页"))
        await transport.delayNext(path: "/local/v2/records")
        model.movePage(.records, forward: true)
        let page = Task { await model.refresh() }
        await transport.waitUntilDelayed()
        await transport.respond(path: "/local/v2/agent-schedules", code: 200, body: ScheduleFixtures.reloadedSnapshot)
        await transport.release(path: runPath)
        await run.value
        assertConflictReload(model)
        await transport.release(path: "/local/v2/records")
        await page.value
        XCTAssertEqual(model.page(.records).cursor, "records-page-2")
        XCTAssertEqual(model.page(.records).pageNumber, 2)
        XCTAssertEqual(model.page(.records).itemCount, 1)
        XCTAssertFalse(model.page(.records).isLoading)
        XCTAssertEqual(model.records?.items.map(\.id), [ScheduleFixtures.weeklyRecord])
        XCTAssertEqual(model.records?.items.first?.title, "第二页")
        let request = await transport.requests.last { $0.url?.path == "/local/v2/records" }
        let query = URLComponents(url: try XCTUnwrap(request?.url), resolvingAgainstBaseURL: false)?.queryItems
        XCTAssertEqual(query?.first { $0.name == "cursor" }?.value, "records-page-2")
    }

    private func loadedArchiveModel(_ transport: ScheduleTransport,
                                    records: String = ScheduleFixtures.archiveRecords) async throws -> WorkspaceModel {
        await transport.respond(path: "/local/v2/agent-schedules", code: 200,
            body: ScheduleFixtures.snapshot(runs: "[\(ScheduleFixtures.run(state: "archived", recordID: ScheduleFixtures.record))]"))
        await transport.respond(path: "/local/v2/records", code: 200, body: records)
        let model = try model(transport)
        model.section = .agentRecords
        await model.refresh()
        XCTAssertNotNil(model.records?.items.first)
        XCTAssertEqual(model.agentSchedule?.recentRuns.first?.recordId, ScheduleFixtures.record)
        return model
    }

    private func assertConflictReload(_ model: WorkspaceModel, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(model.agentSchedule?.recentRuns.map(\.scheduleSlot), [.weeklyReview], file: file, line: line)
        XCTAssertEqual(model.agentSchedule?.recentRuns.first?.recordId, ScheduleFixtures.record, file: file, line: line)
        XCTAssertEqual(model.agentScheduleRunConflict?.recordId, ScheduleFixtures.record, file: file, line: line)
        XCTAssertTrue(model.agentScheduleError?.contains("已归档") == true, file: file, line: line)
        XCTAssertFalse(model.agentScheduleBusy, file: file, line: line)
    }

    private func assertWeeklyFilter(_ model: WorkspaceModel, transport: ScheduleTransport,
                                    file: StaticString = #filePath, line: UInt = #line) async throws {
        XCTAssertEqual(model.recordFilter, .weekly, file: file, line: line)
        XCTAssertEqual(model.records?.items.map(\.id), [ScheduleFixtures.weeklyRecord], file: file, line: line)
        XCTAssertEqual(model.records?.items.first?.title, "筛选周复盘", file: file, line: line)
        XCTAssertFalse(model.page(.records).isLoading, file: file, line: line)
        let request = await transport.requests.last { $0.url?.path == "/local/v2/records" }
        let query = URLComponents(url: try XCTUnwrap(request?.url, file: file, line: line), resolvingAgainstBaseURL: false)?.queryItems
        XCTAssertEqual(query?.first { $0.name == "record_type" }?.value, "monitoring_record", file: file, line: line)
        XCTAssertEqual(query?.first { $0.name == "record_key_prefix" }?.value, "weekly_review_", file: file, line: line)
    }

    private func assertArchiveWinsBothCompletionOrders(fromConflict: Bool) async throws {
        for archiveFirst in [true, false] {
            let transport = ScheduleTransport()
            let archivedRun = ScheduleFixtures.run(state: "archived", recordID: ScheduleFixtures.record)
            await transport.respond(path: "/local/v2/agent-schedules", code: 200,
                body: ScheduleFixtures.snapshot(runs: "[\(archivedRun)]"))
            let model = try model(transport)
            model.section = .agentRecords
            await model.refresh()
            XCTAssertFalse(model.records?.items.contains(where: { $0.id == ScheduleFixtures.record }) == true)
            await transport.delayNext(path: "/local/v2/records", archive: false)
            model.requestRefresh(scope: .page(.records))
            let ordinary = Task { await model.refresh() }
            await transport.waitUntilDelayed()
            if fromConflict {
                await transport.respond(path: "/local/v2/members/\(ScheduleFixtures.member)/agent-schedule/run", code: 409, body: ScheduleFixtures.conflict)
                let previousKey = model.loadKey
                let countBefore = await transport.requests.filter { $0.url?.path == "/local/v2/records" }.count
                // The 409 snapshot reload completes inside run; there is no queued refresh to consume.
                await model.runAgentSchedule(slot: .morningOutlook)
                XCTAssertEqual(model.loadKey, previousKey)
                let countAfter = await transport.requests.filter { $0.url?.path == "/local/v2/records" }.count
                XCTAssertEqual(countAfter, countBefore, "409 must refresh runs without another ordinary records GET")
                XCTAssertEqual(model.agentScheduleRunConflict?.recordId, ScheduleFixtures.record)
            }
            let run = try XCTUnwrap(model.agentSchedule?.recentRuns.first)
            await transport.respondWithArchive(ScheduleFixtures.archiveRecords)
            await transport.delayNext(path: "/local/v2/records", archive: true)
            let archive = Task {
                await model.viewAgentScheduleArchive(recordID: run.recordId!, slot: run.scheduleSlot, localDate: run.localDate)
            }
            await transport.waitUntilDelayed()
            if archiveFirst {
                await transport.release(path: "/local/v2/records", archive: true)
                await archive.value
                XCTAssertEqual(model.selectedRecordId, ScheduleFixtures.record)
                await transport.release(path: "/local/v2/records", archive: false)
                await ordinary.value
            } else {
                await transport.release(path: "/local/v2/records", archive: false)
                await ordinary.value
                await transport.release(path: "/local/v2/records", archive: true)
                await archive.value
            }
            XCTAssertEqual(model.selectedRecordId, ScheduleFixtures.record)
            XCTAssertEqual(model.selectedRecord?.id, ScheduleFixtures.record)
            XCTAssertEqual(model.records?.items.map(\.id), [ScheduleFixtures.record])
            XCTAssertEqual(model.page(.records).itemCount, 1)
            XCTAssertFalse(model.page(.records).isLoading)
            XCTAssertFalse(model.isLoading)
            XCTAssertTrue(model.agentScheduleRecordNotice?.contains("已定位") == true)
            // A later explicit page refresh resumes the ordinary record list.
            model.requestRefresh(scope: .page(.records))
            await model.refresh()
            XCTAssertEqual(model.records?.items.count, 0)
            XCTAssertNil(model.selectedRecordId)
            XCTAssertNil(model.agentScheduleRecordNotice)
            model.setRecordType(.monitoringRecord)
            await model.refresh()
            XCTAssertEqual(model.records?.items.count, 0)
            await model.refreshFully()
            XCTAssertFalse(model.agentScheduleBusy)
        }
    }

    func testExplicitRefreshSupersedesPendingArchiveLookup() async throws {
        let transport = ScheduleTransport()
        let model = try model(transport)
        model.section = .agentRecords
        await model.refresh()
        await transport.respondWithArchive(ScheduleFixtures.archiveRecords)
        await transport.delayNext(path: "/local/v2/records", archive: true)
        let archive = Task {
            await model.viewAgentScheduleArchive(recordID: ScheduleFixtures.record, slot: .morningOutlook, localDate: "2026-12-07")
        }
        await transport.waitUntilDelayed()
        model.requestRefresh(scope: .page(.records))
        await model.refresh()
        await transport.release()
        await archive.value
        XCTAssertNil(model.selectedRecordId)
        XCTAssertEqual(model.records?.items.count, 0)
        XCTAssertNil(model.agentScheduleRecordNotice)
        XCTAssertFalse(model.agentScheduleBusy)
    }

    func testLoadedSchedule404ChecksActiveMemberAndClearsAllControlsForOldBackend() async throws {
        for preview in [false, true] {
            for legacyDirectory in [false, true] {
                let transport = ScheduleTransport()
                let model = try model(transport)
                model.section = .agentRecords
                await model.refresh()
                await model.runAgentSchedule(slot: .morningOutlook)
                await model.refresh()
                await model.previewAgentSchedule(slot: .morningOutlook)
                XCTAssertNotNil(model.agentSchedulePreview)
                XCTAssertNotNil(model.agentScheduleRunResponse)
                await transport.respond(path: "/local/v2/members/\(ScheduleFixtures.member)/agent-schedule/run", code: 409, body: ScheduleFixtures.conflict)
                await model.runAgentSchedule(slot: .morningOutlook)
                await model.refresh()
                XCTAssertNotNil(model.agentScheduleRunConflict)
                if !preview { model.agentScheduleDraft?.morningStartLocal = "08:00" }
                if legacyDirectory {
                    await transport.respond(path: "/local/v2/members", code: 404, body: #"{"error":"not_found"}"#)
                }
                let path = "/local/v2/agent-schedules" + (preview ? "/preview" : "")
                await transport.respond(path: path, code: 404, body: #"{"error":"not_found"}"#)
                let before = await transport.requests.filter { $0.url?.path == "/local/v2/members" }.count
                if preview { await model.previewAgentSchedule(slot: .morningOutlook) }
                else { model.requestRefresh(scope: .section); await model.refresh() }
                let after = await transport.requests.filter { $0.url?.path == "/local/v2/members" }.count
                XCTAssertEqual(after, before + 1)
                assertScheduleControlsCleared(model)
                XCTAssertEqual(model.selectedMemberId, ScheduleFixtures.member)
                XCTAssertTrue(model.agentScheduleUnavailable)
                XCTAssertEqual(model.agentScheduleError, "当前后台服务暂未支持每日协作任务")
                XCTAssertNil(model.error)
                let posts = await transport.requests.filter { $0.httpMethod == "POST" }.count
                await model.saveAgentSchedule()
                await model.runAgentSchedule(slot: .morningOutlook)
                let postsAfter = await transport.requests.filter { $0.httpMethod == "POST" }.count
                XCTAssertEqual(posts, postsAfter)
            }
        }
    }

    func testDeletedOrDeletingMemberScheduleGET404ClearsStateAndRefreshesDirectory() async throws {
        for preview in [false, true] {
            for deleting in [false, true] {
                let transport = ScheduleTransport()
                let model = try model(transport)
                model.section = .agentRecords
                await model.refresh()
                model.selectMember(ScheduleFixtures.other)
                await model.refresh()
                await transport.respond(path: "/local/v2/members/\(ScheduleFixtures.other)/agent-schedule/run", code: 202,
                    body: ScheduleFixtures.runResponse.replacingOccurrences(of: ScheduleFixtures.member, with: ScheduleFixtures.other))
                await model.runAgentSchedule(slot: .morningOutlook)
                await model.refresh()
                await model.previewAgentSchedule(slot: .morningOutlook)
                XCTAssertEqual(model.agentSchedule?.memberId, ScheduleFixtures.other)
                XCTAssertNotNil(model.agentScheduleRunResponse)
                await transport.respond(path: "/local/v2/members/\(ScheduleFixtures.other)/agent-schedule/run", code: 409, body: ScheduleFixtures.conflict)
                await model.runAgentSchedule(slot: .morningOutlook)
                await model.refresh()
                XCTAssertNotNil(model.agentScheduleRunConflict)
                if !preview { model.agentScheduleDraft?.morningStartLocal = "08:00" }
                var directory = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(ScheduleFixtures.directory.utf8)) as? [String: Any])
                var items = try XCTUnwrap(directory["items"] as? [[String: Any]])
                if deleting { items[1]["deleting"] = true }
                else { items.removeLast() }
                directory["items"] = items
                await transport.respond(path: "/local/v2/members", code: 200,
                    body: String(decoding: try JSONSerialization.data(withJSONObject: directory), as: UTF8.self))
                let path = "/local/v2/agent-schedules" + (preview ? "/preview" : "")
                await transport.respond(path: path, code: 404, body: #"{"error":"not_found"}"#)
                let previousKey = model.loadKey
                if preview { await model.previewAgentSchedule(slot: .morningOutlook) }
                else { model.requestRefresh(scope: .section); await model.refresh() }
                assertScheduleControlsCleared(model)
                XCTAssertFalse(model.agentScheduleUnavailable)
                XCTAssertNil(model.agentScheduleError)
                XCTAssertEqual(model.selectedMemberId, ScheduleFixtures.member)
                XCTAssertFalse(model.members.contains { $0.id == ScheduleFixtures.other })
                XCTAssertNotEqual(model.loadKey, previousKey)
                await transport.respond(path: "/local/v2/agent-schedules", code: 200, body: ScheduleFixtures.snapshot())
                let statusBefore = await transport.requests.filter { $0.url?.path == "/local/v2/status" }.count
                await model.refresh()
                let statusAfter = await transport.requests.filter { $0.url?.path == "/local/v2/status" }.count
                XCTAssertEqual(statusAfter, statusBefore + 1, "Invalid member schedules must request a full refresh")
                XCTAssertEqual(model.agentSchedule?.memberId, ScheduleFixtures.member)
                XCTAssertNil(model.agentScheduleRunConflict)
            }
        }
    }

    private func assertScheduleControlsCleared(_ model: WorkspaceModel, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNil(model.agentSchedule, file: file, line: line)
        XCTAssertNil(model.agentScheduleDraft, file: file, line: line)
        XCTAssertNil(model.agentSchedulePreview, file: file, line: line)
        XCTAssertNil(model.agentScheduleRunResponse, file: file, line: line)
        XCTAssertNil(model.agentScheduleSaveError, file: file, line: line)
        XCTAssertNil(model.agentScheduleRunConflict, file: file, line: line)
        XCTAssertNil(model.agentScheduleRecordNotice, file: file, line: line)
        XCTAssertFalse(model.agentScheduleBusy, file: file, line: line)
        XCTAssertFalse(model.agentScheduleLoading, file: file, line: line)
        XCTAssertFalse(model.isSubmittingFamilyChange, file: file, line: line)
    }

    func testSchedule404DirectoryProbeCannotPublishAfterMemberSwitch() async throws {
        for preview in [false, true] {
            let transport = ScheduleTransport()
            let model = try model(transport)
            model.section = .agentRecords
            await model.refresh()
            await transport.respond(path: "/local/v2/agent-schedules" + (preview ? "/preview" : ""),
                code: 404, body: #"{"error":"not_found"}"#)
            await transport.delayNext(path: "/local/v2/members")
            let missing = Task {
                if preview { await model.previewAgentSchedule(slot: .morningOutlook) }
                else { model.requestRefresh(scope: .section); await model.refresh() }
            }
            await transport.waitUntilDelayed()
            XCTAssertNil(model.agentSchedule)
            XCTAssertNil(model.agentScheduleDraft)
            XCTAssertNil(model.agentScheduleRunConflict)
            model.selectMember(ScheduleFixtures.other)
            await transport.respond(path: "/local/v2/agent-schedules", code: 200,
                body: ScheduleFixtures.snapshot(member: ScheduleFixtures.other))
            await model.refresh()
            let key = model.loadKey
            await transport.release()
            await missing.value
            XCTAssertEqual(model.selectedMemberId, ScheduleFixtures.other)
            XCTAssertEqual(model.agentSchedule?.memberId, ScheduleFixtures.other)
            XCTAssertFalse(model.agentScheduleUnavailable)
            XCTAssertNil(model.agentScheduleError)
            XCTAssertEqual(model.loadKey, key)
        }
    }

    func testSchedule404InvalidatesOtherInFlightReadResponses() async throws {
        for snapshotMissing in [false, true] {
            let transport = ScheduleTransport()
            let model = try model(transport)
            model.section = .agentRecords
            await model.refresh()
            let delayedPath = "/local/v2/agent-schedules" + (snapshotMissing ? "/preview" : "")
            await transport.delayNext(path: delayedPath)
            let late = Task {
                if snapshotMissing { await model.previewAgentSchedule(slot: .morningOutlook) }
                else { model.requestRefresh(scope: .section); await model.refresh() }
            }
            await transport.waitUntilDelayed()
            await transport.respond(path: "/local/v2/agent-schedules" + (snapshotMissing ? "" : "/preview"),
                code: 404, body: #"{"error":"not_found"}"#)
            if snapshotMissing { model.requestRefresh(scope: .section); await model.refresh() }
            else { await model.previewAgentSchedule(slot: .morningOutlook) }
            await transport.release()
            await late.value
            assertScheduleControlsCleared(model)
            XCTAssertTrue(model.agentScheduleUnavailable)
            XCTAssertEqual(model.agentScheduleError, "当前后台服务暂未支持每日协作任务")
        }
    }

    func testLatePreview404ProbeCannotReplaceNewSnapshotAndDraftForSameMember() async throws {
        let transport = ScheduleTransport()
        let model = try model(transport)
        model.section = .agentRecords
        await model.refresh()
        await transport.respond(path: "/local/v2/agent-schedules/preview", code: 404, body: #"{"error":"not_found"}"#)
        await transport.delayNext(path: "/local/v2/members")
        let preview = Task { await model.previewAgentSchedule(slot: .morningOutlook) }
        await transport.waitUntilDelayed()
        XCTAssertNil(model.agentSchedule)
        let snapshot = ScheduleFixtures.snapshot(config: ScheduleFixtures.enabledConfig,
            runs: "[\(ScheduleFixtures.run(state: "archived", recordID: ScheduleFixtures.record))]")
        await transport.respond(path: "/local/v2/agent-schedules", code: 200, body: snapshot)
        model.requestRefresh(scope: .section)
        await model.refresh()
        let expected = try WireJSON.decode(AgentScheduleSnapshot.self, from: Data(snapshot.utf8))
        XCTAssertEqual(model.agentSchedule, expected)
        model.agentScheduleDraft?.morningStartLocal = "08:00"
        let draft = try XCTUnwrap(model.agentScheduleDraft)
        await transport.release(path: "/local/v2/members")
        await preview.value
        XCTAssertFalse(model.agentScheduleUnavailable)
        XCTAssertNil(model.agentScheduleError)
        XCTAssertEqual(model.agentSchedule, expected)
        XCTAssertEqual(model.agentScheduleDraft, draft)
        XCTAssertTrue(model.agentScheduleHasUnsavedChanges)
        XCTAssertFalse(model.agentScheduleBusy)
        XCTAssertFalse(model.agentScheduleLoading)
    }

    func testLateSnapshotCannotReplaceCompletedPreview404Probe() async throws {
        let transport = ScheduleTransport()
        let model = try model(transport)
        model.section = .agentRecords
        await model.refresh()
        await transport.respond(path: "/local/v2/agent-schedules", code: 200, body: ScheduleFixtures.reloadedSnapshot)
        await transport.delayNext(path: "/local/v2/agent-schedules")
        model.requestRefresh(scope: .section)
        let snapshot = Task { await model.refresh() }
        await transport.waitUntilDelayed()
        await transport.respond(path: "/local/v2/agent-schedules/preview", code: 404, body: #"{"error":"not_found"}"#)
        await model.previewAgentSchedule(slot: .morningOutlook)
        XCTAssertTrue(model.agentScheduleUnavailable)
        await transport.release(path: "/local/v2/agent-schedules")
        await snapshot.value
        assertScheduleControlsCleared(model)
        XCTAssertTrue(model.agentScheduleUnavailable)
        XCTAssertEqual(model.agentScheduleError, "当前后台服务暂未支持每日协作任务")
    }

    func testPreview404PreservesInFlightWeeklyFilter() async throws {
        let transport = ScheduleTransport()
        let model = try await loadedArchiveModel(transport)
        await transport.respond(path: "/local/v2/records", code: 200, body: ScheduleFixtures.weeklyRecords)
        await transport.delayNext(path: "/local/v2/records")
        model.setRecordFilter(.weekly)
        let filter = Task { await model.refresh() }
        await transport.waitUntilDelayed()
        let key = model.loadKey
        await transport.respond(path: "/local/v2/agent-schedules/preview", code: 404, body: #"{"error":"not_found"}"#)
        await transport.respond(path: "/local/v2/members", code: 404, body: #"{"error":"not_found"}"#)
        await model.previewAgentSchedule(slot: .morningOutlook)
        XCTAssertTrue(model.agentScheduleUnavailable)
        XCTAssertEqual(model.loadKey, key)
        await transport.release(path: "/local/v2/records")
        await filter.value
        try await assertWeeklyFilter(model, transport: transport)
        XCTAssertTrue(model.agentScheduleUnavailable)
        XCTAssertEqual(model.agentScheduleError, "当前后台服务暂未支持每日协作任务")
    }

    func testScheduleGETSharedFailuresShowDistinctMessagesAndKeepDraft() async throws {
        for preview in [false, true] {
            for (status, code, hint) in [(429, "busy", "稍后重试"), (429, "rate_limited", "稍后重试"),
                                          (503, "local_storage_unavailable", "存储暂不可用"), (503, "paused_key", "已暂停")] {
                let transport = ScheduleTransport()
                let model = try model(transport)
                model.section = .agentRecords
                await model.refresh()
                let draft = model.agentScheduleDraft
                await transport.respond(path: "/local/v2/agent-schedules" + (preview ? "/preview" : ""),
                    code: status, body: "{\"error\":\"\(code)\"}")
                if preview { await model.previewAgentSchedule(slot: .morningOutlook) }
                else { model.requestRefresh(scope: .section); await model.refresh() }
                XCTAssertTrue(model.agentScheduleError?.contains(hint) == true, code)
                XCTAssertEqual(model.agentScheduleDraft, draft)
                XCTAssertNotNil(model.agentSchedule)
                XCTAssertFalse(model.agentScheduleUnavailable)
                XCTAssertNil(model.error)
            }
        }
    }

    func testReadOnlyCanPreviewAndCannotSaveOrRun() async throws {
        let transport = ScheduleTransport()
        let model = try model(transport, admin: false)
        model.section = .agentRecords
        await model.refresh()
        XCTAssertFalse(model.canManageFamily)
        await model.previewAgentSchedule(slot: .morningOutlook)
        XCTAssertNotNil(model.agentSchedulePreview)
        await model.saveAgentSchedule()
        await model.runAgentSchedule(slot: .morningOutlook)
        let requests = await transport.requests
        XCTAssertFalse(requests.contains { $0.httpMethod == "POST" })
    }

    func testMemberSwitchClearsDraftPreviewRunsAndErrors() async throws {
        let transport = ScheduleTransport()
        let model = try model(transport)
        model.section = .agentRecords
        await model.refresh()
        await model.previewAgentSchedule(slot: .morningOutlook)
        await model.runAgentSchedule(slot: .morningOutlook)
        model.agentScheduleDraft?.enabled = true
        await transport.respond(path: "/local/v2/members/\(ScheduleFixtures.member)/agent-schedule", code: 400,
            body: #"{"error":"schedule_invalid_time_window","field":"quiet_end_local"}"#)
        await model.saveAgentSchedule()
        model.selectMember(ScheduleFixtures.other)
        XCTAssertNil(model.agentSchedule)
        XCTAssertNil(model.agentScheduleDraft)
        XCTAssertNil(model.agentSchedulePreview)
        XCTAssertNil(model.agentScheduleRunResponse)
        XCTAssertNil(model.agentScheduleSaveError)
        XCTAssertNil(model.agentScheduleRunConflict)
        XCTAssertNil(model.agentScheduleError)
        await model.refresh()
        XCTAssertEqual(model.agentSchedule?.memberId, ScheduleFixtures.other)
        XCTAssertFalse(model.agentSchedule?.schedule.enabled == true)
    }

    func testLateLoadPreviewSaveAndRunCannotWriteAfterMemberSwitch() async throws {
        for operation in ["load", "preview", "save", "run"] {
            let transport = ScheduleTransport()
            let model = try model(transport)
            model.section = .agentRecords
            await model.refresh()
            let path: String
            switch operation {
            case "load": path = "/local/v2/agent-schedules"
            case "preview": path = "/local/v2/agent-schedules/preview"
            case "save": path = "/local/v2/members/\(ScheduleFixtures.member)/agent-schedule"
            default: path = "/local/v2/members/\(ScheduleFixtures.member)/agent-schedule/run"
            }
            await transport.delayNext(path: path)
            let pending = Task {
                switch operation {
                case "load": await model.refreshFully()
                case "preview": await model.previewAgentSchedule(slot: .morningOutlook)
                case "save": await model.saveAgentSchedule()
                default: await model.runAgentSchedule(slot: .morningOutlook)
                }
            }
            await transport.waitUntilDelayed()
            XCTAssertTrue(model.canNavigateWorkspace)
            model.selectMember(ScheduleFixtures.other)
            XCTAssertEqual(model.selectedMemberId, ScheduleFixtures.other, operation)
            XCTAssertNil(model.agentSchedule)
            await model.refresh()
            let revision = model.revision
            await transport.release()
            await pending.value
            XCTAssertEqual(model.agentSchedule?.memberId, ScheduleFixtures.other, operation)
            XCTAssertEqual(model.agentScheduleDraft, AgentScheduleConfig(), operation)
            XCTAssertNil(model.agentSchedulePreview, operation)
            XCTAssertNil(model.agentScheduleRunResponse, operation)
            XCTAssertNil(model.agentScheduleError, operation)
            XCTAssertEqual(model.revision, revision, operation)
            XCTAssertFalse(model.agentScheduleBusy, operation)
            XCTAssertFalse(model.isSubmittingFamilyChange, operation)
        }
    }

    func testLeavingPageCancelsPreviewAndSave() async throws {
        for saving in [false, true] {
            let transport = ScheduleTransport()
            let model = try model(transport)
            model.section = .agentRecords
            await model.refresh()
            let path = saving ? "/local/v2/members/\(ScheduleFixtures.member)/agent-schedule" : "/local/v2/agent-schedules/preview"
            await transport.delayNext(path: path)
            let pending = Task {
                if saving { await model.saveAgentSchedule() }
                else { await model.previewAgentSchedule(slot: .morningOutlook) }
            }
            await transport.waitUntilDelayed()
            model.showPersonalMemory(true)
            let revision = model.revision
            await transport.release()
            await pending.value
            XCTAssertNil(model.agentSchedulePreview)
            XCTAssertNil(model.agentSchedule?.schedule.updatedAt)
            XCTAssertEqual(model.revision, revision)
            XCTAssertFalse(model.agentScheduleBusy)
            XCTAssertFalse(model.isSubmittingFamilyChange)
        }
    }

    func testOtherTabsAndPersonalMemoryNeverRequestSchedules() async throws {
        for section in DesktopSection.allCases.filter({ $0 != .agentRecords }) {
            let transport = ScheduleTransport()
            let model = try model(transport)
            model.section = section
            await model.refresh()
            let requests = await transport.requests
            XCTAssertFalse(requests.contains { $0.url?.path.contains("agent-schedules") == true }, section.rawValue)
        }
        let transport = ScheduleTransport()
        let model = try model(transport)
        model.section = .agentRecords
        model.showPersonalMemory(true)
        await model.refresh()
        let requests = await transport.requests
        XCTAssertFalse(requests.contains { $0.url?.path.contains("agent-schedules") == true })
    }

    func testRuntimeConfigurationSwitchRejectsLatePreviewSaveAndRunForSameMember() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let configURL = directory.appendingPathComponent("desktop-read.json")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "ScheduleTests-\(UUID().uuidString)"))
        for operation in ["preview", "save", "run"] {
            func writeConfig(port: Int) throws {
                let body: [String: String] = ["protocol": "oha-desktop-read-v2", "origin": "http://127.0.0.1:\(port)",
                    "token": Fixtures.token, "token_id": "synthetic", "issued_at": "2026-12-06T23:00:00Z"]
                try JSONSerialization.data(withJSONObject: body).write(to: configURL)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
            }
            try writeConfig(port: 18789)
            let transport = ScheduleTransport()
            let admin = try ScheduleFixtures.admin(transport)
            let model = WorkspaceModel(adminClientProvider: { admin }, setupDefaults: defaults,
                setupEnvironment: ["OHA_DESKTOP_CONFIG": configURL.path], transportProvider: { transport })
            model.section = .agentRecords
            await model.refresh()
            XCTAssertEqual(model.agentSchedule?.memberId, ScheduleFixtures.member)
            let path = operation == "preview" ? "/local/v2/agent-schedules/preview"
                : "/local/v2/members/\(ScheduleFixtures.member)/agent-schedule\(operation == "run" ? "/run" : "")"
            await transport.delayNext(path: path)
            let pending = Task {
                switch operation {
                case "preview": await model.previewAgentSchedule(slot: .morningOutlook)
                case "save": await model.saveAgentSchedule()
                default: await model.runAgentSchedule(slot: .morningOutlook)
                }
            }
            await transport.waitUntilDelayed()
            try writeConfig(port: 18790)
            await model.refreshFully()
            let revision = model.revision
            await transport.release()
            await pending.value
            XCTAssertEqual(model.selectedMemberId, ScheduleFixtures.member)
            XCTAssertEqual(model.agentScheduleDraft, AgentScheduleConfig(), operation)
            XCTAssertNil(model.agentSchedulePreview, operation)
            XCTAssertNil(model.agentScheduleRunResponse, operation)
            XCTAssertNil(model.agentScheduleError, operation)
            XCTAssertEqual(model.revision, revision, operation)
            XCTAssertFalse(model.agentScheduleBusy)
            XCTAssertFalse(model.isSubmittingFamilyChange)
        }
    }

    func testManagementClientRechecksPendingUpgradeBeforeSending() async throws {
        let transport = ScheduleTransport()
        let read = try ScheduleFixtures.readConfig()
        let admin = try ScheduleFixtures.admin(transport)
        let upgrade = ScheduleUpgradeState()
        let model = WorkspaceModel(clientProvider: { DesktopClient(config: read, transport: transport) },
            adminClientProvider: { admin }, pendingUpgradeProbe: { upgrade.pending })
        model.section = .agentRecords
        await model.refresh()
        XCTAssertTrue(model.canManageFamily)
        upgrade.pending = true
        await model.saveAgentSchedule()
        XCTAssertTrue(model.hasPendingUpgrade)
        XCTAssertEqual(model.agentScheduleDraft, AgentScheduleConfig())
        XCTAssertNotNil(model.agentScheduleError)
        let requests = await transport.requests
        XCTAssertFalse(requests.contains { $0.httpMethod == "POST" })
    }

    func testLiveScheduleDefaultPreviewAndDisabledSaveUseActualBackendWire() async throws {
        let backend = try InsightsBackendFixture()
        try await backend.connect()
        let member = try XCTUnwrap(backend.owner)
        let snapshot = try await backend.reader.agentSchedules(memberID: member)
        XCTAssertEqual(snapshot.memberId, member)
        XCTAssertEqual(snapshot.schedule, AgentScheduleConfig())
        XCTAssertEqual(snapshot.recentRuns, [])
        let preview = try await backend.reader.previewAgentSchedule(memberID: member, slot: .morningOutlook)
        XCTAssertEqual(preview.reason, "schedule_disabled")
        XCTAssertFalse(preview.wouldTrigger)
        XCTAssertEqual(preview.dataReadiness.rows.count, 7)
        let saved = try await backend.admin.saveAgentSchedule(memberID: member, config: snapshot.schedule)
        XCTAssertEqual(saved.schedule.writableFields, snapshot.schedule.writableFields)
        XCTAssertNotNil(saved.schedule.updatedAt)
        var invalid = saved.schedule
        invalid.morningEndLocal = invalid.morningStartLocal
        do {
            _ = try await backend.admin.saveAgentSchedule(memberID: member, config: invalid)
            XCTFail("Expected invalid time window")
        } catch let error as AgentScheduleSaveError {
            XCTAssertEqual(error.error, "schedule_invalid_time_window")
            XCTAssertEqual(error.field, "morning_end_local")
        }
        do {
            _ = try await backend.admin.runAgentSchedule(memberID: member, slot: .morningOutlook)
            XCTFail("Expected disabled schedule conflict")
        } catch let error as AgentScheduleRunConflict { XCTAssertEqual(error.error, "schedule_disabled") }
    }
}

@MainActor private final class ScheduleUpgradeState { var pending = false }

private actor ScheduleTransport: DesktopTransport {
    private(set) var requests: [URLRequest] = []
    private var responses: [String: (Int, String)] = [:]
    private var archiveRecords: String?
    private var delayRules: [String: (String, Bool?)] = [:]
    private var delayed: [String: CheckedContinuation<Void, Never>] = [:]
    private var started: [String: CheckedContinuation<Void, Never>] = [:]
    private var lastDelayKey = ""
    func respond(path: String, code: Int, body: String) { responses[path] = (code, body) }
    func respondWithArchive(_ body: String) { archiveRecords = body }
    private func delayKey(_ path: String, archive: Bool?) -> String { path + (archive.map { $0 ? ":archive" : ":ordinary" } ?? "") }
    func delayNext(path: String, archive: Bool? = nil) {
        let key = delayKey(path, archive: archive)
        lastDelayKey = key
        delayRules[key] = (path, archive)
    }
    func waitUntilDelayed(path: String? = nil, archive: Bool? = nil) async {
        let key = path.map { delayKey($0, archive: archive) } ?? lastDelayKey
        if delayed[key] == nil { await withCheckedContinuation { started[key] = $0 } }
    }
    func release(path: String? = nil, archive: Bool? = nil) {
        let key = path.map { delayKey($0, archive: archive) } ?? lastDelayKey
        delayed.removeValue(forKey: key)?.resume()
    }
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        let url = request.url!
        let path = url.path
        let isArchive = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(where: { $0.name == "from" }) == true
        let member = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "member_id" })?.value ?? ScheduleFixtures.member
        let code: Int
        let body: String
        if path == "/local/v2/records", isArchive, let archiveRecords { (code, body) = (200, archiveRecords) }
        else if let response = responses[path] { (code, body) = response }
        else {
            switch path {
            case "/local/v2/status": (code, body) = (200, Fixtures.status)
            case "/local/v2/members": (code, body) = (200, ScheduleFixtures.directory)
            case "/local/v2/agent-schedules": (code, body) = (200, ScheduleFixtures.snapshot(member: member))
            case "/local/v2/agent-schedules/preview": (code, body) = (200, ScheduleFixtures.preview)
            case "/local/v2/records": (code, body) = (200, ScheduleFixtures.emptyRecords)
            case "/local/v2/overview": (code, body) = (200, Fixtures.overview)
            case "/local/v2/days": (code, body) = (200, Fixtures.days)
            case "/local/v2/sleep/segments": (code, body) = (200, Fixtures.sleep)
            case "/local/v2/workouts": (code, body) = (200, Fixtures.workouts)
            case "/local/v2/metrics/catalog": (code, body) = (200, Fixtures.catalog)
            case "/local/v2/sync/pipeline": (code, body) = (200, Fixtures.pipeline)
            case "/local/v2/audit/events": (code, body) = (200, Fixtures.audit)
            case let value where value.hasSuffix("/agent-schedule"):
                var config = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
                config["updated_at"] = "2026-12-06T23:00:00Z"
                let configJSON = String(decoding: try JSONSerialization.data(withJSONObject: config), as: UTF8.self)
                (code, body) = (200, "{\"member_id\":\"\(ScheduleFixtures.member)\",\"timezone\":\"Asia/Shanghai\",\"schedule\":\(configJSON)}")
            case let value where value.hasSuffix("/agent-schedule/run"): (code, body) = (202, ScheduleFixtures.runResponse)
            default: (code, body) = (404, #"{"error":"not_found"}"#)
            }
        }
        if let key = delayRules.first(where: { $0.value.0 == path && ($0.value.1 == nil || $0.value.1 == isArchive) })?.key {
            delayRules.removeValue(forKey: key)
            // Intentionally ignores transport cancellation to exercise late callback guards.
            await withCheckedContinuation { delayed[key] = $0; started.removeValue(forKey: key)?.resume() }
        }
        return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!)
    }
}

enum ScheduleFixtures {
    static let member = "22222222-2222-4222-8222-222222222222"
    static let other = "44444444-4444-4444-8444-444444444444"
    static let hook = "33333333-3333-4333-8333-333333333333"
    static let record = "55555555-5555-4555-8555-555555555555"
    static let weeklyRecord = "66666666-6666-4666-8666-666666666666"
    static var reloadedSnapshot: String {
        snapshot(runs: "[\(run(state: "archived", slot: "weekly_review", recordID: record))]")
    }
    static var weeklyRecords: String {
        recordsPage(id: weeklyRecord, title: "筛选周复盘")
            .replacingOccurrences(of: "daily_brief", with: "monitoring_record")
            .replacingOccurrences(of: "morning_outlook", with: "weekly_review_2026-11-30")
    }
    static func recordsPage(id: String, title: String, nextCursor: String? = nil) -> String {
        archiveRecords.replacingOccurrences(of: record, with: id)
            .replacingOccurrences(of: "合成归档", with: title)
            .replacingOccurrences(of: #""next_cursor":null"#, with: #""next_cursor":"# + (nextCursor.map { "\"\($0)\"" } ?? "null"))
            .replacingOccurrences(of: #""has_more":false"#, with: #""has_more":"# + String(nextCursor != nil))
    }
    static let config = #"{"enabled":false,"webhook_id":null,"morning_enabled":true,"morning_start_local":"07:00","morning_end_local":"10:30","morning_late_cutoff_local":"11:00","evening_enabled":true,"evening_start_local":"21:30","evening_end_local":"22:00","evening_late_cutoff_local":"22:15","weekly_monday_enabled":true,"quiet_start_local":"22:30","quiet_end_local":"07:00","missing_data_action":"silent","updated_at":null}"#
    static let writableKeys: Set<String> = ["enabled", "webhook_id", "morning_enabled", "morning_start_local", "morning_end_local", "morning_late_cutoff_local", "evening_enabled", "evening_start_local", "evening_end_local", "evening_late_cutoff_local", "weekly_monday_enabled", "quiet_start_local", "quiet_end_local", "missing_data_action"]
    static func admin(_ transport: any DesktopTransport) throws -> DesktopAdminClient {
        try DesktopAdminClient(config: DesktopAdminConfig(protocolName: "oha-desktop-admin-v1", origin: "http://127.0.0.1:18789", token: Fixtures.token), transport: transport)
    }
    static func readConfig() throws -> DesktopConfig {
        try DesktopConfig(protocolName: "oha-desktop-read-v2", origin: "http://127.0.0.1:18789", token: Fixtures.token)
    }
    static var enabledConfig: String {
        config.replacingOccurrences(of: #""enabled":false"#, with: #""enabled":true"#)
            .replacingOccurrences(of: #""webhook_id":null"#, with: #""webhook_id":"33333333-3333-4333-8333-333333333333""#)
            .replacingOccurrences(of: #""updated_at":null"#, with: #""updated_at":"2026-12-06T23:00:00Z""#)
    }
    static func snapshot(member: String = member, config: String = config, runs: String = "[]") -> String {
        let events = FamilyWebhookEvent.scheduledEvents.map(\.rawValue).sorted().map { "\"\($0)\"" }.joined(separator: ",")
        let required = ["evening_review_due", "morning_outlook_due", "weekly_review_due"].map { "\"\($0)\"" }.joined(separator: ",")
        return """
        {"member_id":"\(member)","timezone":"Asia/Shanghai","schedule":\(config),"available_webhooks":[
        {"webhook_id":"\(hook)","label":"Hermes","target_url":"https://hooks.example.test/openhealth","enabled":true,"signed":true,"event_types":[\(events)],"required_event_types":[\(required)],"missing_event_types":[],"compatible":true}],"recent_runs":\(runs)}
        """
    }
    static func run(state: String = "queued", slot: String = "morning_outlook", recordID: String? = nil) -> String {
        let recordJSON = recordID.map { "\"\($0)\"" } ?? "null"
        return """
        {"schedule_slot":"\(slot)","local_date":"2026-12-07","trigger_kind":"manual_test","delivery_state":"\(state)","event_type":"batch","reason":"manual_test","http_status":null,"record_id":\(recordJSON),"eligible_at":"2026-12-06T23:00:00Z","valid_until":"2026-12-07T03:00:00Z","updated_at":"2026-12-06T23:00:00Z"}
        """
    }
    static let preview = #"{"local_date":"2026-12-07","timezone":"Asia/Shanghai","slot":"morning_outlook","would_trigger":false,"planned_event_types":["morning_outlook_due","weekly_review_due"],"reason":"settling","data_readiness":{"has_sleep_today":true,"has_recovery_today":true,"has_activity_today":false,"has_weekly_data":true,"in_window":true,"in_quiet_hours":false,"already_ran_today":false}}"#
    static var saveResponse: String { "{\"member_id\":\"\(member)\",\"timezone\":\"Asia/Shanghai\",\"schedule\":\(enabledConfig)}" }
    static var runResponse: String {
        "{\"member_id\":\"\(member)\",\"local_date\":\"2026-12-07\",\"timezone\":\"Asia/Shanghai\",\"event_id\":\"11111111-1111-4111-8111-111111111111\",\"event_type\":\"batch\",\"event_types\":[\"morning_outlook_due\",\"weekly_review_due\"],\"runs\":[\(run()),\(run(slot: "weekly_review"))]}"
    }
    static var conflict: String { "{\"error\":\"schedule_slot_already_used\",\"schedule_slot\":\"morning_outlook\",\"local_date\":\"2026-12-07\",\"record_id\":\"\(record)\",\"delivery_state\":\"archived\"}" }
    static var directory: String {
        let items = [(member, "owner", true), (other, "family", false)].map { id, slug, primary in
            "{\"member_id\":\"\(id)\",\"slug\":\"\(slug)\",\"display_name\":\"\(slug)\",\"role\":\"\(primary ? "owner" : "member")\",\"is_primary\":\(primary),\"device_count\":0,\"last_ingested_at\":\"2026-12-06T23:00:00Z\",\"agent_token_count\":0,\"webhook_status\":\"enabled\"}"
        }
        return "{\"items\":[\(items.joined(separator: ","))]}"
    }
    static let emptyRecords = #"{"items":[],"next_cursor":null,"prev_cursor":null,"limit":30,"has_more":false}"#
    static var archiveRecords: String {
        """
        {"items":[{"record_id":"\(record)","record_type":"daily_brief","local_date":"2026-12-07","record_key":"morning_outlook","title":"合成归档","summary_markdown":"合成记录","payload_json":{},"model_label":null,"created_at":"2026-12-06T23:00:00Z","updated_at":"2026-12-06T23:00:00Z"}],"next_cursor":null,"prev_cursor":null,"limit":30,"has_more":false}
        """
    }
}
