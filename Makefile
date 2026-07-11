.PHONY: contract-mirrors openclaw-package-check test

contract-mirrors:
	cmp contracts/openapi_mvp.yaml mvp_task_package/contracts/openapi_mvp.yaml
	cmp contracts/schema_contract_v1.sql mvp_task_package/contracts/schema_contract_v1.sql
	cmp contracts/schema_contract_v2.sql mvp_task_package/contracts/schema_contract_v2.sql

openclaw-package-check:
	npm --prefix packages/openclaw-health test
	npm --prefix packages/openclaw-health run check
	npm --prefix packages/openclaw-health run test:openclaw-runtime
	npm pack ./packages/openclaw-health --dry-run

test:
	$(MAKE) contract-mirrors
	python3 scripts/p0_acceptance.py
	python3 -m pytest services/health-server/tests
	python3 scripts/p1_acceptance.py
	python3 scripts/p2_acceptance.py
	python3 scripts/p3_acceptance.py
	$(MAKE) openclaw-package-check
	python3 scripts/p4_acceptance.py
