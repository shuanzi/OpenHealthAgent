Check health data sync quality.

Steps:
1. Run `python3 bin/healthctl.py sync-status`.
2. If key metrics are missing or sync appears stale, report the issue and a minimal action.
3. If nothing actionable, reply with NO_REPLY.
