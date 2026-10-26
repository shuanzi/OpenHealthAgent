# data_mapping_mvp.md

## MVP HealthKit 类型映射原则

iOS HealthBridge 负责把 HealthKit 类型映射为 server 可理解的 `metric_type`。server 再做单位和时区标准化。

## 核心 metric_type

```text
steps
walking_running_distance_m
active_energy_kcal
exercise_minutes
stand_hours
heart_rate_bpm
resting_heart_rate_bpm
hrv_ms
vo2_max_ml_kg_min
walking_heart_rate_avg_bpm
body_mass_kg
bmi
body_fat_percentage
```

## workout

```text
workout_type
start_time
end_time
duration_sec
total_energy_kcal
distance_m
avg_heart_rate
max_heart_rate
```

## sleep_segment

```text
stage: asleep | awake | in_bed | rem | core | deep | unknown
start_time
end_time
source
```

## 暂缓类型

```text
clinical_records
medications
lab_results
ecg_detail
blood_glucose
blood_pressure
menstrual_cycle
mental_health_questionnaire
symptom
location
```

Codex 不得在 MVP 默认权限中加入暂缓类型。
