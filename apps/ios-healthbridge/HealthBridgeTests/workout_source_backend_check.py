"""用真实 Swift JSONEncoder、测试 SQLite 和 Mac 读取实现验证训练来源。

本地复跑需要 macOS 的 Xcode 工具链（xcrun swiftc）、可写的 /tmp，以及已安装
health-server 依赖（包括 cryptography）的 Python 3.12 环境。在该环境中，从仓库
根目录运行：

    python apps/ios-healthbridge/HealthBridgeTests/workout_source_backend_check.py

Swift 编译产物和测试 SQLite 均位于 /tmp 临时目录，测试结束后自动清理。
"""

import json
from pathlib import Path
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest


ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "services/health-server"))

from health_server.config import HealthServerConfig
from health_server.database import connect, initialize_database
from health_server.family_schema import primary_member
from health_server.ingest import IngestRepository
from health_server.mac_desktop_read import MacDesktopRead


SWIFT_FIXTURE = r'''
import Foundation

@main
struct WorkoutSourceFixture {
    static func main() throws {
        func workout(_ id: String, hour: Int, name: String? = nil, device: String? = nil,
                     bundle: String? = nil) throws -> WorkoutPayload {
            let start = try RFC3339Timestamp(String(format: "2026-06-22T%02d:00:00+08:00", hour))
            let end = try RFC3339Timestamp(String(format: "2026-06-22T%02d:30:00+08:00", hour))
            return WorkoutPayload(externalUUID: id, workoutType: "running", operation: .upsert,
                startTime: start, endTime: end, durationSec: 1800, totalEnergyKcal: 220.5,
                distanceM: 5000, averageHeartRate: 140, maxHeartRate: 165,
                sourceName: name, sourceDevice: device, sourceBundleID: bundle)
        }
        let batch = IngestBatch(deviceID: "workout-source-test-device", batchID: "workout-source-test-batch",
            sentAt: try RFC3339Timestamp("2026-06-22T10:30:00+08:00"), source: .healthkit, samples: [], workouts: [
                try workout("watch", hour: 8, name: "Apple Watch", device: "Apple Watch Series 10", bundle: "com.apple.health"),
                try workout("third-party", hour: 9, name: "Strava", device: "Apple Watch", bundle: "com.strava.stravaride"),
                try workout("legacy", hour: 10)
            ], sleepSegments: [])
        FileHandle.standardOutput.write(try JSONEncoder().encode(batch))
    }
}
'''


class WorkoutSourceBackendCheck(unittest.TestCase):
    def test_swift_workout_sources_reach_database_and_mac_read(self):
        with tempfile.TemporaryDirectory(prefix="workout-source-", dir="/tmp") as scratch:
            directory = Path(scratch)
            executable = directory / "encode-workouts"
            fixture = directory / "WorkoutSourceFixture.swift"
            fixture.write_text(SWIFT_FIXTURE)
            subprocess.run(
                ["xcrun", "swiftc", str(ROOT / "apps/ios-healthbridge/HealthBridge/Domain/IngestModels.swift"),
                 str(fixture), "-o", str(executable)], check=True,
            )
            batch = json.loads(subprocess.check_output([str(executable)]))
            expected = {
                "watch": ("Apple Watch", "Apple Watch Series 10", "com.apple.health"),
                "third-party": ("Strava", "Apple Watch", "com.strava.stravaride"),
                "legacy": (None, None, None),
            }
            config = HealthServerConfig(
                db_path=directory / "health.db", environment="test", encryption_mode="plaintext",
                allow_plaintext_storage=True, allowed_devices={batch["device_id"]: "synthetic-test-secret"},
            )
            initialize_database(config)
            result = IngestRepository(config.db_path).ingest_batch(batch)
            self.assertEqual(result.affected_dates, ["2026-06-22"])
            with connect(config) as db:
                member = primary_member(db)
                rows = db.execute(
                    "SELECT w.external_uuid,s.source_name,s.source_device,s.source_bundle_id,w.local_date "
                    "FROM health_workouts w LEFT JOIN health_sources s "
                    "ON w.source_id=s.id AND w.member_id=s.member_id WHERE w.member_id=?", (member,),
                ).fetchall()
                self.assertEqual(len(rows), 3)
                for external_uuid, *values in rows:
                    with self.subTest(external_uuid=external_uuid):
                        self.assertEqual(tuple(values[:3]), expected[external_uuid])
                        self.assertEqual(values[3], "2026-06-22")
                db.create_function("desktop_member", 0, lambda: member)
                warehouse = SimpleNamespace(
                    db_path=config.db_path, config=SimpleNamespace(root=directory, timezone="UTC"),
                    clock=lambda: 1782086400,
                )
                response = MacDesktopRead(warehouse, None).workouts(
                    db, {"from": "2026-06-22", "to": "2026-06-22"}, "/local/v2/workouts",
                )
                expected_by_start = {
                    "2026-06-22T08:00:00+08:00": "Apple Watch",
                    "2026-06-22T09:00:00+08:00": "Strava",
                    "2026-06-22T10:00:00+08:00": "未标注来源",
                }
                self.assertCountEqual([item["start_time_local"] for item in response["items"]], expected_by_start)
                for item in response["items"]:
                    with self.subTest(start_time_local=item["start_time_local"]):
                        self.assertEqual(item["source_name"], expected_by_start[item["start_time_local"]])
                self.assertTrue(all("source_device" not in item and "source_bundle_id" not in item
                                    for item in response["items"]))


if __name__ == "__main__":
    unittest.main(verbosity=2)
