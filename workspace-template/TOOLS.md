# TOOLS.md — local tool guidance

`TOOLS.md` is guidance only. It does not register tools.

For openclaw-health, use the built-in `exec` tool to run the workspace script:

```bash
python3 bin/healthctl.py context --days 7
python3 bin/healthctl.py daily --date YYYY-MM-DD
python3 bin/healthctl.py workouts --days 7
python3 bin/healthctl.py sync-status
python3 bin/healthctl.py aggregate --date YYYY-MM-DD
```

Environment/config lookup order used by `healthctl.py`:

1. process environment
2. `~/.openclaw/openclaw-health.env`
3. `<workspace>/openclaw-health/.env`

Required values:

```text
OPENCLAW_HEALTH_API_BASE
OPENCLAW_HEALTH_API_KEY
```

Never print API keys. Never store raw Apple Health exports in the workspace.
