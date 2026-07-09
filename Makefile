.PHONY: test

test:
	python3 scripts/p0_acceptance.py
	python3 -m pytest services/health-server/tests
	python3 scripts/p1_acceptance.py
	python3 scripts/p2_acceptance.py
	python3 scripts/p3_acceptance.py
