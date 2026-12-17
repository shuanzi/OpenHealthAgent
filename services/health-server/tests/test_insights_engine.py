from datetime import date, datetime, timedelta
import json
from math import erfc, sqrt
import sqlite3

import pytest

from health_server.config import HealthServerConfig
from health_server.database import connect, get_schema_version, initialize_database
from health_server.family_schema import (
    P0_CORE_METRIC_TYPES,
    P1_EXTENDED_METRIC_TYPES,
    P1_METRIC_UNITS,
    SCHEMA_V4,
    ensure_family_schema,
    is_allowed_sample_metric,
    primary_member,
)
from health_server.ingest import IngestRepository, IngestValidationError, normalize_sample_quantity
from health_server.insights_engine import (
    BASELINE_RULES,
    classify_baseline_tier,
    compute_acwr_7d_28d,
    compute_daily_readiness,
    compute_experiment_impacts,
    compute_longevity_summary,
    compute_night_hrv,
    compute_robust_baseline,
    compute_sleep_dimensions,
    compute_workout_hr_zones,
    evaluate_baseline_observation,
    evaluate_vitals_cluster,
    summarize_sleep_night,
)
from health_server.summary import INSIGHTS_SUMMARY_VERSION, SummaryRepository


TARGET = date(2026, 12, 4)
HRV = "night_hrv_ms"
RHR = "resting_heart_rate_bpm"
DURATION = "sleep_duration_h"
EFFICIENCY = "sleep_efficiency_pct"


def day(offset=0):
    return (TARGET + timedelta(days=offset)).isoformat()


def segment(stage, start, end, *, zone="+00:00", **extra):
    return dict(stage=stage, start_time_utc=start, end_time_utc=end, timezone_offset=zone, **extra)


def sample(timestamp, value, **extra):
    return dict(start_time_utc=timestamp, value=value, **extra)


def as_night(offset, hours=8, local_time="06:00", stage="asleep"):
    stop = datetime.fromisoformat(f"{day(offset)}T{local_time}:00+08:00")
    return summarize_sleep_night([segment(stage, stop - timedelta(hours=hours), stop, zone="+08:00")])


def baselines(**metrics):
    return {metric: compute_robust_baseline(metric, TARGET, {day(-i): value for i in range(1, 8)})
            for metric, value in metrics.items()}


def test_hrv_uses_longest_asleep_cluster_and_inclusive_margins():
    sleep = [
        segment("core", f"{day(-1)}T23:00:00Z", f"{day()}T01:00:00Z"),
        segment("deep", f"{day()}T00:30:00Z", f"{day()}T02:00:00Z"),
        segment("rem", f"{day()}T03:30:00Z", f"{day()}T06:00:00Z"),
        segment("asleep", f"{day()}T13:00:00Z", f"{day()}T15:00:00Z"),
        segment("in_bed", f"{day(-1)}T22:00:00Z", f"{day()}T06:30:00Z"),
        segment("asleep", f"{day()}T13:00:00Z", f"{day()}T23:00:00Z", is_deleted=1),
    ]
    candidates = [
        sample(f"{day(-1)}T22:44:59Z", 90),
        sample(f"{day(-1)}T22:45:00Z", 30),
        sample(f"{day()}T01:00:00Z", 40),
        sample(f"{day()}T03:00:00Z", 50),
        sample(f"{day()}T06:15:00Z", 60),
        sample(f"{day()}T06:15:01Z", 80),
        sample(f"{day()}T14:00:00Z", 100),
        sample(f"{day()}T01:01:00Z", 500, is_deleted=1),
        sample(f"{day()}T02:02:00Z", 500, metric_type="heart_rate_bpm"),
    ]
    result = compute_night_hrv(sleep, candidates)
    assert (result["state"], result["value"], result["sample_count"], result["confidence"]) == ("positive", 45, 4, "high")
    assert compute_night_hrv(sleep, candidates[1:3])["confidence"] == "normal"
    zero = compute_night_hrv(sleep, [sample(f"{day()}T00:30:00Z", 0)])
    assert (zero["state"], zero["value"], zero["confidence"]) == ("natural_zero", 0, "low")
    missing = compute_night_hrv(sleep, candidates[6:])
    assert (missing["state"], missing["value"], missing["confidence"], missing["sample_count"]) == ("missing", None, "none", 0)
    assert compute_night_hrv([], candidates)["value"] is None


def test_hrv_selects_total_sleep_time_over_cluster_wall_clock_span():
    sleep = [
        segment("asleep", f"{day(-1)}T23:00:00Z", f"{day()}T00:30:00Z"),
        segment("asleep", f"{day()}T02:00:00Z", f"{day()}T03:30:00Z"),
        segment("asleep", f"{day()}T10:00:00Z", f"{day()}T14:00:00Z"),
    ]
    assert compute_night_hrv(sleep, [sample(f"{day()}T03:00:00Z", 80),
                                    sample(f"{day()}T12:00:00Z", 40)])["value"] == 40


def test_robust_baseline_excludes_current_outside_and_missing_dates():
    values = {day(-offset): value for offset, value in zip((28, 21, 14, 8, 5, 3, 1), (10, 20, 30, 40, 50, 60, 70))}
    values.update({day(-29): -1000, day(): 1000, day(1): 900, day(-2): {"state": "missing", "value": 500}})
    result = compute_robust_baseline(HRV, TARGET, values)
    assert result["observed_days"] == 7
    assert result["window"] == {"start_date": day(-28), "end_date": day(-1)}
    assert (result["p25"], result["p50"], result["p75"], result["iqr"]) == (25, 40, 55, 30)
    assert result["robust_sigma"] == pytest.approx(30 / 1.349)
    del values[day(-28)]
    result = compute_robust_baseline(HRV, TARGET, values)
    assert (result["status"], result["observed_days"], result["p50"]) == ("calibrating", 6, None)


@pytest.mark.parametrize("metric,sigma", [
    (HRV, 4.0), (RHR, 1.5), (DURATION, 0.4), (EFFICIENCY, 3.0),
    ("respiratory_rate_bpm", 0.6), ("wrist_temperature_delta_c", 0.15),
    ("oxygen_saturation_pct", 0.6),
])
def test_sigma_floors_directions_and_z_caps(metric, sigma):
    baseline = baselines(**{metric: 0})[metric]
    assert baseline["robust_sigma"] == sigma
    higher = evaluate_baseline_observation(100, baseline)
    lower = evaluate_baseline_observation(-100, baseline)
    direction = BASELINE_RULES[metric][1]
    assert higher["z_score"] == (2.0 if direction == "higher" else -2.5)
    assert lower["z_score"] == (2.0 if direction == "lower" else -2.5)


@pytest.mark.parametrize("z_score,expected", [
    (None, None), (0.75001, "favorable"), (0.75, "typical"), (-1.0, "typical"),
    (-1.00001, "slightly_off"), (-1.75, "slightly_off"), (-1.75001, "notably_off"),
])
def test_baseline_tier_thresholds(z_score, expected):
    assert classify_baseline_tier(z_score) == expected


def test_cluster_requires_two_off_metrics_or_persistent_core_metric():
    one = {HRV: "slightly_off", RHR: "typical"}
    assert evaluate_vitals_cluster(one)["vitals_cluster_status"] == "normal"
    moderate = evaluate_vitals_cluster(one | {"oxygen_saturation_pct": "slightly_off"})
    assert (moderate["vitals_cluster_status"], moderate["cluster_penalty"]) == ("moderate_cluster", 1.5)
    assert moderate["message"]
    notable = evaluate_vitals_cluster(one | {"wrist_temperature_delta_c": "notably_off"})
    assert (notable["vitals_cluster_status"], notable["cluster_penalty"]) == ("notable_cluster", 2.5)
    assert evaluate_vitals_cluster({HRV: "notably_off"})["cluster_penalty"] == 0
    assert evaluate_vitals_cluster({HRV: "notably_off"}, {HRV: "notably_off"})["persistent_metrics"] == [HRV]
    assert evaluate_vitals_cluster({"respiratory_rate_bpm": "notably_off"},
                                   {"respiratory_rate_bpm": "notably_off"})["cluster_penalty"] == 0


def test_readiness_weights_debt_clusters_and_hide_scores():
    history = baselines(**{HRV: 40, RHR: 60, DURATION: 7, EFFICIENCY: 90})
    observations = {HRV: {"value": 44, "sample_count": 1, "confidence": "low"},
                    RHR: 58.5, DURATION: 7.4, EFFICIENCY: 87}
    cluster = evaluate_vitals_cluster({HRV: "slightly_off", RHR: "slightly_off"})
    result = compute_daily_readiness(TARGET, observations, history, sleep_debt_7d_h=5,
                                     vitals_cluster=cluster, hide_scores_mode=True)
    assert result["hide_scores_mode"] is True
    assert result["status"] == "ready"
    assert result["action_tier"] == "steady"
    assert result["coverage"]["core_factors_ready"] == 3
    hrv, resting, sleep = result["factors"]
    assert hrv["sample_count"] == 1
    assert hrv["effective_weight"] == pytest.approx(0.25)
    assert resting["effective_weight"] == pytest.approx(0.375)
    assert sleep["z_score"] == pytest.approx(0.4)
    assert result["readiness_raw"] == pytest.approx(6.5 + 1.8 * 0.775 - 0.5 - 1.5)
    assert result["readiness_score"] == 6
    assert [item["insight_key"] for item in result["derived_insights"]] == [
        "sleep_debt", "physiologic_strain_cluster",
    ]


def test_readiness_missing_and_calibrating_days_do_not_invent_scores():
    history = baselines(**{RHR: 60, DURATION: 7})
    typical = compute_daily_readiness(TARGET, {RHR: 60, DURATION: 7}, history)
    assert (typical["readiness_raw"], typical["readiness_score"], typical["action_tier"]) == (6.5, 7, "steady")
    assert type(typical["readiness_score"]) is int
    one = {RHR: 59}
    two = one | {HRV: 42}
    for values, status in [(one, "insufficient_data"), (two, "calibrating")]:
        outcome = compute_daily_readiness(TARGET, values, history)
        assert outcome["status"] == status
        assert outcome["readiness_score"] is outcome["readiness_raw"] is outcome["action_tier"] is None
        assert len(outcome["factors"]) == 3
    ready = compute_daily_readiness(TARGET, one | {DURATION: 7.4}, history)
    assert ready["factors"][2]["z_score"] == pytest.approx(1.0)
    assert ready["factors"][1]["effective_weight"] == 0.5
    assert ready["action_tier"] == "primed"
    worst = compute_daily_readiness(TARGET, {RHR: 100, DURATION: 4}, history, sleep_debt_7d_h=50,
                                    vitals_cluster={"cluster_penalty": 9})
    assert (worst["readiness_raw"], worst["readiness_score"], worst["action_tier"]) == (0, 0, "prioritize_rest")
    assert worst["adjustments"]["cluster_penalty"] == 3
    assert worst["adjustments"]["debt_buffer"] == 1
    slowed = compute_daily_readiness(TARGET, {RHR: 61.5, DURATION: 6.6}, history, sleep_debt_7d_h=6)
    assert slowed["action_tier"] == "pace_down"


def test_sleep_dimensions_unions_covered_bedtime_and_clips_awake():
    sleep = [
        segment("in_bed", f"{day(-1)}T22:30:00Z", f"{day()}T07:30:00Z"),
        segment("in_bed", f"{day(-1)}T23:30:00Z", f"{day()}T01:30:00Z"),
        segment("asleep", f"{day(-1)}T23:00:00Z", f"{day()}T01:00:00Z"),
        segment("deep", f"{day()}T00:30:00Z", f"{day()}T02:00:00Z"),
        segment("awake", f"{day()}T02:00:00Z", f"{day()}T02:30:00Z"),
        segment("awake", f"{day()}T02:15:00Z", f"{day()}T03:00:00Z"),
        segment("core", f"{day()}T03:00:00Z", f"{day()}T06:00:00Z"),
        segment("rem", f"{day()}T06:00:00Z", f"{day()}T07:00:00Z"),
        segment("awake", f"{day()}T08:00:00Z", f"{day()}T09:00:00Z"),
        segment("asleep", f"{day()}T12:00:00Z", f"{day()}T13:00:00Z"),
    ]
    today = summarize_sleep_night(sleep)
    dimensions = compute_sleep_dimensions(TARGET, {day(): today})
    assert dimensions["duration_adequacy"] == {
        "sleep_duration_h": 8.0, "target_h": 7.5, "target_basis": "default", "fraction_of_target": 8 / 7.5,
    }
    assert dimensions["efficiency_pct"] == pytest.approx(8 / 9 * 100)
    assert dimensions["efficiency_basis"] == "in_bed"
    assert dimensions["fragmentation_awake_count"] == 1
    assert dimensions["fragmentation_awake_min"] == 60
    assert dimensions["restorative_pct"] == pytest.approx(2.5 / 8 * 100)
    assert dimensions["suggested_bedtime_window"] is None


def test_sleep_debt_excludes_missing_and_limits_credit_and_bedtime_advance():
    nights = {day(-6): as_night(-6, 5), day(-5): as_night(-5, 5), day(-3): as_night(-3, 5),
              day(-2): as_night(-2, 5), day(): as_night(0, 12)}
    result = compute_sleep_dimensions(TARGET, nights, sleep_target_min=480)
    assert result["missing_sleep_nights_7d"] == 2
    assert result["sleep_debt_7d_h"] == 10.5
    assert result["suggested_bedtime_window"] == {"start_local": "21:00", "end_local": "21:30", "advance_min": 45}
    assert result["efficiency_basis"] == "main_sleep_span"
    assert result["restorative_pct"] is None
    assert compute_sleep_dimensions(TARGET, {day(-1): as_night(-1, 3)})["duration_adequacy"]["target_h"] == 6.5
    assert compute_sleep_dimensions(TARGET, {day(-1): as_night(-1, 10)})["duration_adequacy"]["target_h"] == 9
    assert compute_sleep_dimensions(TARGET, {})["sleep_debt_7d_h"] is None


def test_sleep_consistency_handles_midnight_in_local_time():
    nights = {day(-i): as_night(-i, 8, time)
              for i, time in enumerate(("07:50", "08:10", "07:50", "08:10", "08:00"))}
    result = compute_sleep_dimensions(TARGET, nights)
    assert result["onset_mad_min"] == result["wake_mad_min"] == 8
    assert result["consistency_14d_mad_min"] == 8
    assert result["consistency_tier"] == "regular"
    assert result["suggested_bedtime_window"] == {"start_local": "23:45", "end_local": "00:15", "advance_min": 0}
    del nights[day(-4)]
    assert compute_sleep_dimensions(TARGET, nights)["consistency_status"] == "calibrating"


def test_restorative_share_compares_only_staged_historical_nights():
    nights = {day(-i): as_night(-i, stage="core") for i in range(1, 8)}
    nights[day()] = as_night(0, stage="deep")
    sleep = compute_sleep_dimensions(TARGET, nights)
    assert (sleep["restorative_pct"], sleep["restorative_baseline_pct"], sleep["restorative_delta_pct"]) == (100, 0, 100)
    nights[day()] = as_night(0)
    assert compute_sleep_dimensions(TARGET, nights)["restorative_delta_pct"] is None


def test_longevity_windows_seven_axes_and_health_age_weights():
    days = {day(i): {"steps": 8000, "stand_hours": 8, "vo2_max_ml_kg_min": 40, "exercise_minutes": 30,
                     "aerobic_zone_minutes": 20, RHR: 60, HRV: 40}
            for i in range(-119, 1)}
    for i in range(-29, 1):
        days[day(i)].update(steps=12000, stand_hours=10, walking_speed_mps=1.5,
                            vo2_max_ml_kg_min=35 + (i + 29) / 29, aerobic_zone_minutes=12)
    for i in range(-119, -29):
        days[day(i)]["walking_speed_mps"] = 1.2
    nights = {day(i): as_night(i, 7 if i < -29 else 8) for i in range(-119, 1)}
    workouts = {key: [{"workout_type": "core_training", "duration_sec": 1200},
                      {"workout_type": "running", "duration_sec": 3600},
                      {"workout_type": "functional_strength_training", "duration_sec": 100, "is_deleted": 1}]
                for key in days}
    result = compute_longevity_summary(TARGET, days, sleep_by_date=nights, workouts_by_date=workouts,
                                       step_target=10000, elder_mobility_enabled=True, health_age_opt_in=True,
                                       age_years=51)
    assert result["slow_window"] == {"start_date": day(-119), "end_date": day(-30), "days": 90}
    assert result["recent_window"] == {"start_date": day(-29), "end_date": day(), "days": 30}
    dimensions = {item["dimension_key"]: item for item in result["dimensions"]}
    assert len(dimensions) == 7
    assert dimensions["sleep_rhythm"]["status"] == "ready"
    activity = dimensions["daily_activity"]
    assert activity["velocity"] == "accelerating"
    assert activity["factors"][0]["recent_target_days"] == 30
    aerobic = dimensions["aerobic_fitness"]
    assert aerobic["aerobic_minutes_basis"] == "zones_2_to_5"
    assert aerobic["factors"][0]["recent_slope_per_30d"] == pytest.approx(30 / 29)
    assert aerobic["velocity"] in {"softening", "declining"}
    assert dimensions["strength_maintenance"]["factors"][0]["recent_weekly_minutes"] == 140
    assert dimensions["body_composition"]["status"] == "missing"
    assert dimensions["mobility"]["coverage"]["partial"] is True
    assert result["positive_pillars"][0] == "daily_activity"
    assert result["improvement_levers"] == ["aerobic_fitness"]
    age = result["health_age"]
    assert age["status"] == "ready"
    assert len(age["factors"]) == 5
    assert sum(item["effective_weight"] for item in age["factors"]) == pytest.approx(1)
    assert sum(item["offset_years"] for item in age["factors"]) == age["offset_years"]
    assert age["disclaimer"]


def test_longevity_partial_weight_and_health_age_lock_states():
    data = {day(i): {"steps": 4500, "body_mass_kg": 85, "exercise_minutes": 22}
            for i in range(-90, 1)}
    result = compute_longevity_summary(TARGET, data, elder_mobility_enabled=True)
    dims = {item["dimension_key"]: item for item in result["dimensions"]}
    assert len(dims) == 6
    assert dims["body_composition"]["composition_basis"] == "weight_only"
    assert dims["body_composition"]["velocity"] is None
    assert dims["aerobic_fitness"]["coverage"]["partial"]
    assert result["health_age"]["enabled"] is False
    assert compute_longevity_summary(TARGET, data, health_age_opt_in=True)["health_age"]["locked_reason"] == "age_required"
    assert compute_longevity_summary(TARGET, data, health_age_opt_in=True, age_years=60)["health_age"]["locked_reason"] == "insufficient_dimensions"
    few = {day(-30): {"steps": 100}, day(): {"steps": 200}}
    assert compute_longevity_summary(TARGET, few, health_age_opt_in=True, age_years=60)["health_age"]["locked_reason"] == "insufficient_slow_baseline"
    data[day(-30)].update(body_fat_percentage=20)
    data[day()].update(body_fat_percentage=10)
    comp = compute_longevity_summary(TARGET, data)["dimensions"][5]
    assert comp["factors"][0]["metric"] == "lean_mass_kg"
    assert comp["factors"][0]["recent"] == 76.5


def test_experiment_aligns_next_day_applies_ties_and_suppresses_small_samples():
    offsets = (-90, -85, -80, -75, -70, -25, -20, -15, -10, -1)
    logs = [{"local_date": day(i), "tag_key": "stretch", "occurred": j < 5} for j, i in enumerate(offsets)]
    observations = {day(i + 1): {HRV: 48 if j < 5 else 40} for j, i in enumerate(offsets)}
    observations.update({day(i): {HRV: -100 if j < 5 else 100}
                         for j, i in enumerate(offsets)})
    logs.extend([dict(local_date=day(-91), tag_key="stretch", occurred=True),
                 dict(local_date=day(-2), tag_key="late_caffeine", occurred=True)])
    result = compute_experiment_impacts(TARGET, logs, observations, target_metric=HRV, tag_key="stretch")
    assert result["status"] == "notable_association"
    assert (result["yes_count"], result["no_count"], result["difference"], result["mann_whitney_u"]) == (5, 5, 8, 25)
    sigma = sqrt(25 / 12 * (11 - (120 + 120) / (10 * 9)))
    assert result["p_value"] == pytest.approx(erfc(12 / sigma / sqrt(2)))
    assert result["disclaimer"]
    observations[day()] = {HRV: {"state": "missing", "value": 500}}
    gated = compute_experiment_impacts(TARGET, logs, observations, target_metric=HRV, tag_key="stretch")
    assert (gated["status"], gated["yes_count"], gated["no_count"]) == ("insufficient_samples", 5, 4)
    assert gated["difference"] is gated["p_value"] is gated["mann_whitney_u"] is None
    all_tied = {key: {HRV: 0} for key in observations}
    result = compute_experiment_impacts(TARGET, logs, all_tied, target_metric=HRV, tag_key="stretch")
    assert (result["status"], result["difference"], result["p_value"]) == ("no_clear_pattern", 0, 1)


def test_workout_zones_boundaries_gap_cap_and_effort_annotation():
    start = datetime.fromisoformat(f"{day()}T06:00:00Z")
    samples = [sample(start + timedelta(seconds=offset), hr) for offset, hr in
               [(0, 100), (60, 120), (240, 140), (300, 160), (360, 180), (420, 200), (480, 140)]]
    samples += [sample(start + timedelta(seconds=30), 200, is_deleted=1),
                sample(start - timedelta(seconds=30), 175),
                sample(start + timedelta(seconds=500), 175)]
    zones = compute_workout_hr_zones(start, start + timedelta(seconds=480), samples,
                                    max_hr_override=200, age_years=65, workout_effort_score=8)
    assert zones["status"] == "ready"
    assert zones["estimated_hr_max"] is False
    assert zones["hr_max"] == 200
    assert zones["hr_zones_minutes"] == {"zone_1": 1, "zone_2": 2, "zone_3": 1, "zone_4": 1, "zone_5": 2}
    assert zones["trimp"] == 22
    assert zones["coverage"] == {"sample_count": 7, "covered_minutes": 7}
    assert zones["workout_effort_score"] == 8
    faster = [dict(item, value=item["value"] + 40) for item in samples]
    higher = compute_workout_hr_zones(start, start + timedelta(seconds=480), faster, age_years=40)
    assert higher["estimated_hr_max"] is True and higher["hr_max"] == 180
    assert zones["training_load"] < higher["training_load"] < 21
    missing = compute_workout_hr_zones(start, start + timedelta(seconds=480), samples)
    assert missing["hr_zones_minutes"] is missing["training_load"] is None
    sparse = compute_workout_hr_zones(start, start + timedelta(seconds=480), samples[:1], age_years=40)
    assert sparse["reason"] == "insufficient_heart_rate_intervals"
    easy = compute_workout_hr_zones(start, start + timedelta(seconds=480),
                                    [dict(item, value=80) for item in samples], max_hr_override=200)
    assert easy["status"] == "ready" and easy["training_load"] == 0


@pytest.mark.parametrize("recent_load,expected_band", [(0, "reduced"), (12, "in_range"), (25, "elevated")])
def test_acwr_calendar_windows_coverage_and_bands(recent_load, expected_band):
    loads = {day(-27): 12, day(-15): 12, day(-8): 12, day(-6): recent_load, day(-28): 500, day(1): 500}
    result = compute_acwr_7d_28d(TARGET, loads)
    assert result["status"] == "ready"
    assert result["acwr"] == pytest.approx(recent_load / ((36 + recent_load) / 4))
    assert result["band"] == expected_band
    del loads[day(-27)]
    result = compute_acwr_7d_28d(TARGET, loads)
    assert (result["status"], result["acwr"], result["band"]) == ("calibrating", None, None)


@pytest.fixture
def warehouse(tmp_path):
    config = HealthServerConfig(db_path=tmp_path / "health.db", environment="test", encryption_mode="plaintext",
                                allow_plaintext_storage=True, allowed_devices={"phone": "device-secret"})
    initialize_database(config)
    return config.db_path


def test_family_v4_upgrade_from_v3_is_atomic_idempotent_and_preserves_legacy_version(warehouse):
    tables = ("member_preferences", "member_experiments", "member_behavior_logs")
    with connect(warehouse) as db:
        for table in tables:
            db.execute(f"DROP TABLE {table}")
        db.execute("DELETE FROM schema_version WHERE version=?", (SCHEMA_V4,))
        owner = primary_member(db)
    assert get_schema_version(warehouse, physical=True) == "schema_contract_v3"
    with pytest.raises(RuntimeError, match="rollback"):
        with connect(warehouse) as db:
            db.execute("BEGIN EXCLUSIVE")
            ensure_family_schema(db)
            raise RuntimeError("rollback")
    with connect(warehouse) as db:
        assert not db.execute("SELECT 1 FROM schema_version WHERE version=?", (SCHEMA_V4,)).fetchone()
        assert not db.execute("SELECT 1 FROM sqlite_master WHERE name='member_preferences'").fetchone()
        db.execute("BEGIN EXCLUSIVE")
        ensure_family_schema(db)
        assert primary_member(db) == owner
        db.execute("INSERT INTO family_members VALUES ('other','other','Other','member',0,'now','now')")
        db.execute("INSERT INTO member_preferences(member_id,sleep_target_min,updated_at) VALUES ('other',450,'now')")
        db.execute("INSERT INTO member_experiments VALUES ('exp','other','stretch','Title',?,'active',?,NULL,'now','now')",
                   (HRV, day()))
        db.execute("INSERT INTO member_behavior_logs VALUES ('log','other',?,'stretch',1,NULL,NULL,'agent_chat','now','now')",
                   (day(),))
        ensure_family_schema(db)
        assert db.execute("SELECT sleep_target_min,elder_mobility_enabled FROM member_preferences").fetchone() == (450, 0)
        assert db.execute("SELECT COUNT(*) FROM schema_version WHERE version=?", (SCHEMA_V4,)).fetchone() == (1,)
        assert db.execute("PRAGMA foreign_key_check").fetchall() == []
        with pytest.raises(sqlite3.IntegrityError, match="UNIQUE constraint failed"):
            db.execute("INSERT INTO member_behavior_logs VALUES ('new','other',?,'stretch',0,NULL,NULL,'mac_correction','now','now')",
                       (day(),))
        db.execute("DELETE FROM family_members WHERE member_id='other'")
        for table in tables:
            assert db.execute(f"SELECT * FROM {table}").fetchall() == []


def batch(batch_id, *, samples=(), sleep=()):
    return {"batch_id": batch_id, "device_id": "phone", "sent_at": f"{day(1)}T12:00:00+08:00",
            "source": "healthkit", "samples": list(samples), "sleep_segments": list(sleep)}


def ingest_sample(metric, identifier, when, value, unit):
    return dict(external_uuid=identifier, metric_type=metric, original_type=metric, operation="upsert",
                start_time=when, end_time=when, value=value, unit=unit)


def test_p1_catalog_and_units_are_accepted_by_actual_ingest(warehouse):
    assert len(P0_CORE_METRIC_TYPES) == 13 and len(P1_EXTENDED_METRIC_TYPES) == 9
    assert not (P0_CORE_METRIC_TYPES & P1_EXTENDED_METRIC_TYPES)
    timestamp = f"{day()}T06:00:00+08:00"
    values = {metric: 36.5 if metric == "wrist_temperature_delta_c" else 1.2 for metric in P1_METRIC_UNITS}
    samples = [ingest_sample(metric, metric, timestamp, values[metric], f" {unit.upper()} ")
               for metric, unit in P1_METRIC_UNITS.items()]
    with connect(warehouse) as db:
        repository = IngestRepository(warehouse, member_id=primary_member(db))
    with pytest.raises(IngestValidationError, match="outside MVP wellness scope"):
        IngestRepository(warehouse).ingest_batch(batch("legacy-rejects-p1", samples=samples))
    repository.ingest_batch(batch("new-catalog", samples=samples))
    with connect(warehouse) as db:
        rows = db.execute("SELECT metric_type,unit,value FROM health_samples ORDER BY metric_type").fetchall()
    assert rows == [(metric, P1_METRIC_UNITS[metric], values[metric]) for metric in sorted(P1_METRIC_UNITS)]
    assert all(is_allowed_sample_metric(metric) for metric in P0_CORE_METRIC_TYPES | P1_EXTENDED_METRIC_TYPES)
    assert not is_allowed_sample_metric("unknown_metric")
    with pytest.raises(IngestValidationError, match="outside MVP wellness scope"):
        repository.ingest_batch(batch("unknown", samples=[ingest_sample("unknown_metric", "bad", timestamp, 1, "mg")]))
    assert normalize_sample_quantity(0.98, "ratio", "oxygen_saturation_pct").value == 98
    assert normalize_sample_quantity(0.98, "%", "oxygen_saturation_pct").value == 0.98
    assert normalize_sample_quantity(0.78, "percent", "walking_steadiness_pct").value == 0.78
    with pytest.raises(IngestValidationError, match="unit is unsupported"):
        normalize_sample_quantity(1, "celsius", "wrist_temperature_delta_c")


def test_wrist_temperature_ingests_only_absolute_celsius(warehouse):
    metric = "wrist_temperature_delta_c"
    values = [25.0, 36.5, 45.0]
    with connect(warehouse) as db:
        repository = IngestRepository(warehouse, member_id=primary_member(db))
    for index, value in enumerate((-0.2, 0.2, 24.99, 45.01)):
        invalid = ingest_sample(metric, "invalid", f"{day()}T06:00:00+08:00", value, "degC")
        with pytest.raises(IngestValidationError, match="must be absolute"):
            repository.ingest_batch(batch(f"invalid-wrist-{index}", samples=[invalid]))
    samples = [ingest_sample(metric, f"wrist-{index}", f"{day()}T06:{index:02d}:00+08:00", value, "degC")
               for index, value in enumerate(values)]
    repository.ingest_batch(batch("wrist-values", samples=samples))
    with connect(warehouse) as db:
        rows = db.execute(
            "SELECT value,unit FROM health_samples WHERE metric_type=? ORDER BY start_time_utc",
            (metric,),
        ).fetchall()
    assert rows == [(value, "degC") for value in values]


def test_summary_rebuilds_legacy_row_and_respects_member_scoping_and_delayed_hrv(warehouse, tmp_path):
    sleep, samples = [], []
    for i in range(-7, 1):
        sleep.append(dict(stage="core", external_uuid=f"night-{i}", operation="upsert",
                          start_time=f"{day(i - 1)}T23:30:00+08:00", end_time=f"{day(i)}T07:30:00+08:00"))
        when = f"{day(i - 1)}T23:15:00+08:00"
        samples.extend([ingest_sample("hrv_ms", f"night-hrv-{i}", when, 50, "ms"),
                        ingest_sample("hrv_ms", f"day-hrv-{i}", f"{day(i)}T14:00:00+08:00", 90, "ms"),
                        ingest_sample(RHR, f"rhr-{i}", f"{day(i)}T08:00:00+08:00", 60, "bpm"),
                        ingest_sample("respiratory_rate_bpm", f"breath-{i}", when, 17 if i == 0 else 15, "count/min"),
                        ingest_sample("oxygen_saturation_pct", f"oxygen-{i}", when, 94 if i == 0 else 98, "%")])
    with connect(warehouse) as db:
        repository = IngestRepository(warehouse, member_id=primary_member(db))
    repository.ingest_batch(batch("sleep-history", samples=samples, sleep=sleep))
    with connect(warehouse) as db:
        owner = primary_member(db)
        db.execute("INSERT INTO family_members VALUES ('other','other','Other','member',0,'now','now')")
        db.execute("INSERT INTO member_preferences(member_id,sleep_target_min,hide_scores_mode,updated_at) VALUES (?,480,1,'now')", (owner,))
        db.execute("INSERT INTO member_preferences(member_id,sleep_target_min,updated_at) VALUES ('other',420,'now')")
        db.execute("INSERT INTO health_daily_summary VALUES (?,?,'{}','{}','{}','then','p3_summary_v1')", (owner, day()))
    repo = SummaryRepository(warehouse, tmp_path)
    assert repo.daily_insights(day())['readiness']['status'] == 'ready'
    with connect(warehouse) as db:
        assert db.execute("SELECT summary_json,version FROM health_daily_summary WHERE member_id=? AND local_date=?",
                          (owner, day())).fetchone() == ('{}', 'p3_summary_v1')
    legacy = repo.rebuild_daily_summary(day())
    assert legacy["version"] == "p3_summary_v1"
    assert set(legacy["summary"]) == {"date", "metrics", "recent_workouts"}
    assert legacy["summary"]["metrics"]["hrv_ms"] == 90
    insights = repo.daily_insights(day())
    assert insights["night_hrv_ms"] == 50 and insights["night_hrv_sample_count"] == 1
    assert insights["sleep_dimensions"]["duration_adequacy"]["target_basis"] == "member_preference"
    assert insights["readiness"]["hide_scores_mode"] and insights["readiness"]["status"] == "ready"
    assert insights["vitals_cluster"]["vitals_cluster_status"] == "notable_cluster"
    assert insights["readiness"]["adjustments"]["cluster_penalty"] == 2.5
    assert repo.rebuild_daily_summary(day(), include_insights=True)["summary"]["readiness"] == insights["readiness"]
    rebuilt = repo.rebuild_baseline(HRV, day(-28), day(-1))
    assert rebuilt["baseline"]["p50"] == 50 and rebuilt["baseline"]["observed_days"] == 7
    other = SummaryRepository(warehouse, tmp_path, member_id="other").daily_insights(day())
    assert other["sleep_dimensions"]["duration_adequacy"]["target_h"] == 7
    assert other["night_hrv_ms"] is None and other["readiness"]["status"] == "insufficient_data"

    correction = ingest_sample("hrv_ms", "night-hrv-0", f"{day(-1)}T23:15:00+08:00", 70, "ms")
    with connect(warehouse) as db:
        db.execute("BEGIN IMMEDIATE")
        result = IngestRepository(warehouse, publish_outbox=False).ingest_batch(
            batch("correct-hrv", samples=[correction]), connection=db,
        )
        assert result.affected_dates == [day(-1)]
        SummaryRepository(warehouse, tmp_path, connection=db).refresh_ingest_windows(result.affected_dates, result.server_time)
    with connect(warehouse) as db:
        raw, version = db.execute("SELECT summary_json,version FROM health_daily_summary WHERE member_id=? AND local_date=?",
                                  (owner, day())).fetchone()
        baseline = db.execute("SELECT baseline_json FROM health_baseline WHERE member_id=? AND metric_type=?",
                              (owner, HRV)).fetchone()[0]
    stored = json.loads(raw)
    assert version == INSIGHTS_SUMMARY_VERSION
    assert stored["night_hrv_ms"] == 70
    assert stored["readiness"]["factors"][0]["baseline_p50"] == 50
    assert json.loads(baseline)["robust_sigma"] == 4


def test_split_sleep_uses_all_sleep_and_bed_intervals():
    segments = [
        ("core", "2026-12-03T23:00:00Z", "2026-12-04T05:00:00Z"),
        ("deep", "2026-12-04T05:00:00Z", "2026-12-04T07:00:00Z"),
        ("asleep", "2026-12-04T13:00:00Z", "2026-12-04T15:00:00Z"),
        ("in_bed", "2026-12-03T22:00:00Z", "2026-12-04T07:00:00Z"),
        ("in_bed", "2026-12-04T13:00:00Z", "2026-12-04T15:00:00Z"),
    ]
    night = summarize_sleep_night(dict(stage=stage, start_time_utc=start, end_time_utc=end)
                                  for stage, start, end in segments)
    assert night.duration_h == 10
    assert night.efficiency_pct == pytest.approx(90.90909)
    assert night.restorative_pct == 20
    assert night.main_window[1].hour == 7


def test_ingested_sleep_retains_wake_offset_across_dst_fallback(warehouse, tmp_path):
    segment = dict(stage="core", external_uuid="dst-sleep", operation="upsert",
                   start_time="2026-10-31T23:00:00-07:00", end_time="2026-11-01T07:00:00-08:00")
    IngestRepository(warehouse).ingest_batch(batch("dst-sleep", sleep=[segment]))
    nights, _ = SummaryRepository(warehouse, tmp_path).get_insight_observations("2026-11-01", "2026-11-01")
    night = nights["2026-11-01"]
    assert night.duration_h == 9
    assert night.onset_clock_min == 660
    assert night.wake_clock_min == 1140


def test_sleep_consistency_uses_fixed_noon_cut():
    nights = {day(-i): as_night(-i, 8, time)
              for i, time in enumerate(("11:50", "11:55", "12:00", "12:05", "12:10"))}
    result = compute_sleep_dimensions(TARGET, nights)
    assert result["wake_mad_min"] == 572


def test_existing_v4_preferences_gain_nullable_step_target(warehouse):
    with connect(warehouse) as db:
        db.execute("ALTER TABLE member_preferences DROP COLUMN step_target")
        member = primary_member(db)
        db.execute("INSERT INTO member_preferences(member_id,sleep_target_min,updated_at) VALUES (?,450,'then')", (member,))
        ensure_family_schema(db)
        assert db.execute("SELECT sleep_target_min,step_target FROM member_preferences").fetchone() == (450, None)


@pytest.mark.parametrize("gap,minutes", [(90, 420), (91, 389)])
def test_sleep_gap_limit_overlap_nap_and_member_isolation(warehouse, tmp_path, gap, minutes):
    anchor = datetime.fromisoformat(f"{day()}T00:00:00+08:00")

    def stamp(offset):
        return (anchor + timedelta(minutes=offset)).isoformat()

    spans = [("core", -60, -30), ("awake", -30, gap-30), ("deep", gap-30, 420),
             ("rem", 300, 410), ("in_bed", -70, 860), ("asleep", 820, 850)]
    sleep = [dict(stage=stage, external_uuid=f"sleep-{i}", operation="upsert",
                  start_time=stamp(start), end_time=stamp(end)) for i, (stage, start, end) in enumerate(spans)]
    hrv = [ingest_sample("hrv_ms", f"hrv-{i}", stamp(t), value, "ms")
           for i, (t, value) in enumerate([(-50, 40), (150, 60), (820, 110)])]
    IngestRepository(warehouse).ingest_batch(batch("split", samples=hrv, sleep=sleep))
    with connect(warehouse) as db:
        db.execute("INSERT INTO family_members VALUES ('other','other','Other','member',0,'now','now')")
        # A different member's sleep cannot bridge an interruption or extend the wake time.
        db.execute("INSERT INTO health_sleep_segments(id,member_id,external_uuid,stage,start_time_utc,end_time_utc,"
                   "local_date,device_id,metadata_json,created_at,updated_at) VALUES "
                   "('other','other','other','core',?,?,?,'synthetic','{}','now','now')", (stamp(-60), stamp(600), day()))
    repo = SummaryRepository(warehouse, tmp_path)
    nights, observed = repo.get_insight_observations(day(-1), day())
    assert nights[day()].duration_h * 60 == pytest.approx(minutes)
    assert nights[day()].wake_clock_min == 19 * 60
    assert observed[day()]["night_hrv_ms"]["value"] == (50 if gap == 90 else 60)
    if gap == 90:
        assert day(-1) not in nights
    else:
        assert nights[day(-1)].duration_h == .5


def test_first_ingest_materializes_wake_day_across_midnight_offset_change(warehouse, tmp_path):
    # Nuuk jumps from 22:59 to 00:00. In the start offset the sample ends on Saturday.
    row = dict(external_uuid='nuuk', stage='core', operation='upsert',
               start_time='2026-03-28T22:30:00-02:00', end_time='2026-03-29T00:30:00-01:00')
    with connect(warehouse) as db:
        db.execute('BEGIN IMMEDIATE')
        store = IngestRepository(warehouse, publish_outbox=False)
        result = store.ingest_batch(batch('nuuk', sleep=[row]), connection=db)
        assert result.affected_dates == ['2026-03-28']
        repo = SummaryRepository(warehouse, tmp_path, connection=db)
        repo.refresh_ingest_windows(result.affected_dates, result.server_time)
        daily = {d: json.loads(raw)['metrics'].get('sleep_duration_h')
                 for d, raw in db.execute('SELECT local_date,summary_json FROM health_daily_summary')}
        assert daily == {'2026-03-28': None, '2026-03-29': 1}
        assert repo._sleep_nights(db, '2026-03-29', '2026-03-29')['2026-03-29'].duration_h == 1


def test_first_ingest_materializes_previous_week_when_wake_offset_moves_west(warehouse, tmp_path):
    row = dict(external_uuid='west', stage='deep', operation='upsert',
               start_time='2026-11-09T00:00:00+08:00', end_time='2026-11-08T23:30:00+07:00')
    with connect(warehouse) as db:
        db.execute('BEGIN IMMEDIATE')
        result = IngestRepository(warehouse, publish_outbox=False).ingest_batch(batch('west', sleep=[row]), connection=db)
        assert result.affected_dates == ['2026-11-09']
        SummaryRepository(warehouse, tmp_path, connection=db).refresh_ingest_windows(
            result.affected_dates, result.server_time)
        weekly = {w: json.loads(raw)['averages'].get('sleep_duration_h')
                  for w, raw in db.execute('SELECT week_id,summary_json FROM health_weekly_summary')}
        assert weekly == {'2026-W45': .5, '2026-W46': None}
