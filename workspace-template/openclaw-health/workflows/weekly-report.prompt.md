Generate the weekly health report.

Steps:
1. Aggregate recent days if needed.
2. Run `python3 bin/healthctl.py context --days 14`.
3. Compare the current week against the previous week.
4. Produce a concise weekly report: goal completion, training load, recovery trend, notable changes, next-week recommendation.
