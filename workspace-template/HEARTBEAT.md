# HEARTBEAT.md

Heartbeat should stay lightweight.

Do not run health reports from heartbeat by default. Health routines are handled by cron.

If asked to check health data during heartbeat, run only a data-quality check and reply briefly.
