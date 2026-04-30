Generate the morning health report.

Steps:
1. Run `python3 bin/healthctl.py aggregate --date <yesterday>`.
2. Run `python3 bin/healthctl.py aggregate --date <today>`.
3. Run `python3 bin/healthctl.py context --days 7`.
4. Produce: yesterday summary, recovery/readiness interpretation, and one practical training suggestion for today.
