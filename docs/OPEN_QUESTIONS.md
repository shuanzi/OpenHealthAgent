# OPEN_QUESTIONS.md

Questions to confirm against your actual OpenClaw deployment:

1. Do you want this installed into the existing `main` workspace, or as a dedicated `health` agent workspace?
2. Is `exec` allowed for the target agent? The current MVP uses `python3 bin/healthctl.py` via `exec`.
3. Should cron jobs announce to a chat channel, post to a webhook, or run silently?
4. Do you want `healthctl.py` to be replaced by a true plugin/MCP typed tool later?
5. Should health summaries be written into workspace `memory/`, external reports, or both?
