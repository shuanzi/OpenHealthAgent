import Foundation
import XCTest
@testable import OpenHealthMacCore

/// Starts the repository's actual Mac API over loopback against an isolated SQLCipher warehouse.
final class InsightsBackendFixture {
    let directory: URL
    let process = Process()
    private let stderr = Pipe()
    private(set) var reader: DesktopClient!
    private(set) var admin: DesktopAdminClient!
    private(set) var owner: String!
    private(set) var other: String!
    private(set) var weeklyWithHRV: String!
    private(set) var weeklyWithoutHRV: String!

    init(ingestedOwner: Bool = false, weeklyReview: Bool = false) throws {
        let environment = ProcessInfo.processInfo.environment
        let configuredPython = environment["OPENHEALTH_PYTHON"].flatMap { $0.isEmpty ? nil : $0 }
        let pathPython = environment["PATH"]?.split(separator: ":")
            .map { URL(fileURLWithPath: String($0)).appendingPathComponent("python3.12").path }
            .first(where: FileManager.default.isExecutableFile(atPath:))
        guard let python = configuredPython ?? pathPython else {
            throw XCTSkip("Set OPENHEALTH_PYTHON or put the health-server Python 3.12 environment on PATH to run the live SQLCipher tests.")
        }
        let server = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("services/health-server", isDirectory: true)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("openhealth-swift-wire-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        process.executableURL = URL(fileURLWithPath: python)
        process.currentDirectoryURL = server
        process.environment = environment.merging([
            "PYTHONDONTWRITEBYTECODE": "1",
            "PYTHONPATH": server.path + ":" + server.appendingPathComponent("tests").path
        ]) { _, fixtureValue in fixtureValue }
        process.arguments = ["-c", Self.pythonFixture, directory.path, ingestedOwner ? "1" : "0", weeklyReview ? "1" : "0"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = stderr
        do { try process.run() }
        catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    @MainActor func connect() async throws {
        let manager = FileManager.default
        let ready = directory.appendingPathComponent("ready.json")
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(25)
        while clock.now < deadline {
            if manager.fileExists(atPath: ready.path) {
                let readConfig = try DesktopConfig.decode(Data(contentsOf: directory.appendingPathComponent("desktop-read.json")))
                let adminConfig = try DesktopAdminConfig.decode(Data(contentsOf: directory.appendingPathComponent("desktop-admin.json")))
                let client = DesktopClient(config: readConfig)
                if (try? await client.fetch(SystemStatusModel.self, .status))?.databaseReady == true {
                    let metadata = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: ready))
                    owner = try XCTUnwrap(metadata["owner"])
                    other = try XCTUnwrap(metadata["other"])
                    weeklyWithHRV = metadata["weekly_with_hrv"]
                    weeklyWithoutHRV = metadata["weekly_without_hrv"]
                    reader = client
                    admin = DesktopAdminClient(config: adminConfig)
                    return
                }
            }
            if !process.isRunning {
                let log = String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                throw FixtureError.startup(log)
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw FixtureError.startup("SQLCipher fixture did not become ready within 25 seconds.")
    }

    deinit {
        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
        try? FileManager.default.removeItem(at: directory)
    }

    private enum FixtureError: LocalizedError {
        case startup(String)
        var errorDescription: String? {
            switch self { case .startup(let details): "Live backend startup failed: \(details)" }
        }
    }

    // Reuse the Python integration tests' isolated warehouse and ingestion helpers.
    // The subprocess serves the real ASGI app. Swift uses its normal URLSession transport.
    private static let pythonFixture = #"""
    from dataclasses import replace
    from datetime import datetime, timedelta, timezone
    import json
    from pathlib import Path
    import socket
    import sys

    import uvicorn
    from health_server.ingest import IngestRepository
    from health_server.memory_store import MarkdownMemoryStore
    from test_fm1_family_warehouse import attach, fact_batch, family, seal_batch, uid
    from test_p0_p1_desktop_routes import TODAY, NOW, day, ingest_insights, sample, response

    root = Path(sys.argv[1])
    state = family.__wrapped__(root)
    warehouse, app, client, admin, read, times = next(state)
    times[0] = datetime(2026, 12, 4, 12, tzinfo=timezone.utc).timestamp()
    owner = response(client.get('/local/v2/members', headers=read))['items'][0]['member_id']
    other = response(client.post('/local/v2/members', headers=admin, json={'slug': 'parent', 'display_name': 'Parent'}), 201)['member_id']
    listener = socket.socket()
    listener.bind(('127.0.0.1', 0))
    listener.listen()
    port = listener.getsockname()[1]
    warehouse.config = replace(warehouse.config, memory_root=str(root / 'memory'), timezone='UTC', port=port)

    ingest_insights(warehouse, owner, [*range(-16, 1), *range(-100, -29)])
    ingest_insights(warehouse, other, range(-4, 1))
    response(client.post(f'/local/v2/members/{owner}/preferences', headers=admin,
                         json=dict(sleep_target_min=540, max_hr_override=200, age_years=50,
                                   elder_mobility_enabled=True, health_age_opt_in=True)))
    with warehouse.transaction() as db:
        pairing, _ = attach(db, warehouse.config, warehouse.keys, owner)
        batch = fact_batch(pairing.device_id, 10)
        batch.update(samples=[], sleep_segments=[], workouts=[])
        for offset in (-23, -16, -9, 0):
            stamp = day(offset)
            batch['workouts'].append(dict(external_uuid=uid(), workout_type='running', operation='upsert',
                duration_sec=600, start_time=stamp+'T05:59:00Z', end_time=stamp+'T06:09:00Z'))
            batch['samples'] += [sample('heart_rate_bpm', 'bpm', 141, stamp, '06:00:00'),
                                 sample('heart_rate_bpm', 'bpm', 142, stamp, '06:01:00'),
                                 sample('workout_effort_score', 'score', 8, stamp, '06:00:00')]
        batch['samples'] += [sample('exercise_minutes', 'min', 30, day(-47)),
                             sample('exercise_minutes', 'min', 40, day(-4))]
        IngestRepository(warehouse.db_path, member_id=owner, publish_outbox=False).ingest_batch(batch, connection=db)
        records = [('daily_brief', 'morning_outlook', day(), '晨间正文含准备度 3/10', '2026-12-04T11:00:00Z'),
                   ('daily_brief', 'evening_review', day(), '晚间正文', NOW),
                   ('daily_brief', 'default', day(), '默认键正文', '2026-12-04T12:01:00Z'),
                   ('daily_brief', 'default', day(-1), '前一日默认键正文', NOW),
                   ('daily_brief', 'morning_outlook', day(-2), '旧日晨间正文', NOW),
                   ('monitoring_record', 'evening_review', day(-2), '同键监测记录', NOW),
                   ('monitoring_record', 'weekly_review_2026_W49', day(-1), '周复盘', NOW),
                   ('monitoring_record', 'monitor-01', day(-1), '监测', NOW)]
        db.executemany(
            "INSERT INTO member_agent_records(record_id,member_id,record_type,local_date,record_key,title,"
            "summary_markdown,payload_json,created_at,updated_at) VALUES (?,?,?,?,?,?,?,'{}',?,?)",
            [(uid(), owner, kind, stamp, key, key, text, updated, updated)
             for kind, key, stamp, text, updated in records])
        for tag, offsets in [('synthetic_locked', range(-9, 0)), ('synthetic_ready', range(-10, 0))]:
            db.executemany(
                "INSERT INTO member_behavior_logs(log_id,member_id,local_date,tag_key,occurred,source,created_at,updated_at)"
                " VALUES (?,?,?,?,?,'agent_chat',?,?)",
                [(uid(), owner, day(offset), tag, offset < -5, NOW, NOW) for offset in offsets])

    if sys.argv[2] == '1':
        # The UI's warehouse readiness is based on committed relay batches, not direct fact inserts.
        with warehouse.transaction() as db:
            paired_owner, owner_device = attach(db, warehouse.config, warehouse.keys, owner)
        warehouse.accept(seal_batch(fact_batch(paired_owner.device_id, 10), paired_owner, owner_device))

    weekly_members = {}
    if sys.argv[3] == '1':
        from test_weekly_review_context import sample as weekly_sample, sleep as weekly_sleep
        report_start = TODAY - timedelta(days=TODAY.weekday())
        for has_hrv, key in [(True, 'weekly_with_hrv'), (False, 'weekly_without_hrv')]:
            member = response(client.post('/local/v2/members', headers=admin,
                json={'slug': key.replace('_', '-'), 'display_name': key}), 201)['member_id']
            weekly_members[key] = member
            with warehouse.transaction() as db:
                for week_offset in range(-11, 1):
                    if week_offset == -6:
                        continue  # One genuinely missing week across every metric.
                    start = report_start + timedelta(weeks=week_offset)
                    for day_offset in range(7):
                        stamp = start + timedelta(days=day_offset)
                        if stamp > TODAY:
                            break  # Current Friday report has five elapsed/observed days.
                        zero = week_offset == -5
                        weekly_sample(db, member, stamp, 0 if zero else 7000 + day_offset * 100)
                        weekly_sample(db, member, stamp, 0 if zero else 30, 'exercise_minutes')
                        weekly_sample(db, member, stamp, 60 + day_offset % 2, 'resting_heart_rate_bpm')
                        weekly_sleep(db, member, stamp)
                        if has_hrv:
                            weekly_sample(db, member, stamp, 42, 'hrv_ms')

    store = MarkdownMemoryStore(root / 'memory')
    memory = store.get_member_memory('parent', today=TODAY, member_id=other)
    proposal = store.upsert_memory_entry('parent', doc_type='active_context', section='proposed', fact='合成记忆提议',
                                        status='proposed', expected_etag=memory['etag'], today=TODAY, member_id=other)
    store.upsert_memory_entry('parent', doc_type='active_context', section='events', fact='合成过期项',
                              valid_from=day(-2), expires_at=day(-1), expected_etag=proposal['new_etag'],
                              today=TODAY, member_id=other)
    warehouse.issue_desktop_token(root / 'desktop-read.json', rotate=True)
    warehouse.issue_desktop_token(root / 'desktop-admin.json', rotate=True, purpose='desktop_admin')
    metadata = root / 'ready.tmp'
    metadata.write_text(json.dumps(dict(owner=owner, other=other, **weekly_members)))
    metadata.replace(root / 'ready.json')
    uvicorn.Server(uvicorn.Config(app, lifespan='off', access_log=False, log_level='critical')).run(sockets=[listener])
    """#
}
