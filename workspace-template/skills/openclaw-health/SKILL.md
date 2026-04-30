---
name: openclaw-health
description: Query local Apple Health / Apple Watch metrics from openclaw-health server using the workspace healthctl client.
metadata: { "openclaw": { "requires": { "bins": ["python3"] } } }
---

# openclaw-health skill

Use this skill when the user asks about:

- today's or yesterday's activity
- Apple Watch workouts
- sleep and recovery
- HRV, resting heart rate, readiness, training load
- health reports
- health-data sync status
- daily / weekly health summaries

## Commands

Run commands from the workspace root.

### Multi-day context

```bash
python3 bin/healthctl.py context --days 7
```

Use this for most analysis and advice.

### One-day summary

```bash
python3 bin/healthctl.py daily --date YYYY-MM-DD
```

### Recent workouts

```bash
python3 bin/healthctl.py workouts --days 14
```

### Trend

```bash
python3 bin/healthctl.py trend --metric sleep_duration_h --start YYYY-MM-DD --end YYYY-MM-DD
```

Common metrics:

- steps
- active_energy_kcal
- exercise_minutes
- sleep_duration_h
- resting_hr
- hrv_ms
- readiness_score
- recovery_score
- activity_score

### Aggregate

```bash
python3 bin/healthctl.py aggregate --date YYYY-MM-DD
```

### Sync status

```bash
python3 bin/healthctl.py sync-status
```

## Output handling

The command returns JSON. Summarize it; do not dump large JSON unless the user asks.

Always mention data-quality limitations when fields are missing.

Never make medical diagnoses.
