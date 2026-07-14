.PHONY: contract-mirrors openclaw-package-check ios-healthbridge-check p6-check test

contract-mirrors:
	cmp contracts/openapi_mvp.yaml mvp_task_package/contracts/openapi_mvp.yaml
	cmp contracts/schema_contract_v1.sql mvp_task_package/contracts/schema_contract_v1.sql
	cmp contracts/schema_contract_v2.sql mvp_task_package/contracts/schema_contract_v2.sql
	cmp contracts/insight_contract.md mvp_task_package/contracts/insight_contract.md
	cmp contracts/test_fixtures_spec.md mvp_task_package/contracts/test_fixtures_spec.md
	cmp fixtures/context_sample.json mvp_task_package/fixtures/context_sample.json

openclaw-package-check:
	npm --prefix packages/openclaw-health test
	npm --prefix packages/openclaw-health run check
	npm --prefix packages/openclaw-health run test:openclaw-runtime
	npm pack ./packages/openclaw-health --dry-run

ios-healthbridge-check:
	@if [ "$$(uname -s)" = "Darwin" ] && command -v xcodebuild >/dev/null 2>&1; then \
		xcodebuild test -project apps/ios-healthbridge/HealthBridge.xcodeproj -scheme HealthBridge -destination 'platform=iOS Simulator,OS=17.2,name=iPhone 15 Pro'; \
	else \
		echo "Skipping iOS Simulator tests: requires macOS with xcodebuild."; \
	fi
	PYTHONPATH=scripts python3 -m pytest scripts/test_p5_acceptance.py -v
	python3 scripts/p5_acceptance.py

p6-check:
	sh -n scripts/run_p6_local.sh
	python3 -m pytest services/health-server/tests/test_security.py services/health-server/tests/test_logging.py scripts/test_p6_diagnostics.py scripts/test_p6_acceptance.py -v
	python3 scripts/p6_acceptance.py

test:
	$(MAKE) contract-mirrors
	python3 scripts/p0_acceptance.py
	python3 -m pytest services/health-server/tests
	python3 scripts/p1_acceptance.py
	python3 scripts/p2_acceptance.py
	python3 scripts/p3_acceptance.py
	$(MAKE) openclaw-package-check
	python3 scripts/p4_acceptance.py
	$(MAKE) ios-healthbridge-check
	$(MAKE) p6-check
