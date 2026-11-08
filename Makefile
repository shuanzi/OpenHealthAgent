.PHONY: docs-check contract-mirrors health-server-check openclaw-package-check ios-healthbridge-check p6-check test

contract-mirrors:
	python3 scripts/docs_check.py --mirrors-only

docs-check:
	python3 scripts/docs_check.py
	python3 -m pytest scripts/test_docs_check.py -q
	python3 scripts/p0_acceptance.py
	python3 scripts/p6_acceptance.py

health-server-check:
	python3 -m pytest services/health-server/tests scripts/test_rw3_private_protocol.py --ignore=services/health-server/tests/test_rw4_storage.py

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
	$(MAKE) docs-check
	$(MAKE) contract-mirrors
	python3 scripts/p0_acceptance.py
	$(MAKE) health-server-check
	python3 scripts/p1_acceptance.py
	python3 scripts/p2_acceptance.py
	python3 scripts/p3_acceptance.py
	$(MAKE) openclaw-package-check
	python3 scripts/p4_acceptance.py
	$(MAKE) ios-healthbridge-check
	$(MAKE) p6-check

.PHONY: railway-core-check
railway-core-check:
	python3 scripts/railway_core_check.py

.PHONY: railway-synthetic-check
railway-synthetic-check:
	python3 scripts/railway_synthetic_check.py

.PHONY: rw3-private-check
rw3-private-check:
	python3 scripts/rw3_private_check.py

.PHONY: rw4-local-check rw4-storage-tests rw4-remote-images rw4-init-check rw4-build-isolation-check
rw4-local-check:
	python3 scripts/rw4_local_check.py

# Build locally only. Publication and Railway deployment are separate operations.
rw4-remote-images:
	docker build --platform linux/amd64 -f deployment/railway/rw4-secure/Dockerfile -t openhealthagent-rw4-server:local .
	docker build --platform linux/amd64 -f deployment/railway/health-worker/Dockerfile -t openhealthagent-rw4-worker:local .
	docker build --platform linux/amd64 -f deployment/railway/rw3-private/Dockerfile -t openhealthagent-rw4-integration:local .
	python3 scripts/rw4_image_check.py

rw4-init-check:
	python3 scripts/rw4_init_check.py

rw4-build-isolation-check:
	python3 scripts/rw4_build_isolation_check.py

rw4-storage-tests:
	docker build --platform linux/amd64 --target validation -f deployment/railway/rw4-secure/Dockerfile -t openhealthagent-rw4-validation:local .
	docker run --rm --platform linux/amd64 --network none --read-only --cap-drop ALL --security-opt no-new-privileges --tmpfs /tmp:rw,mode=1777 --mount type=bind,src="$(CURDIR)",dst=/src,readonly -w /src openhealthagent-rw4-validation:local python -m pytest -q -p no:cacheprovider services/health-server/tests scripts/test_rw3_private_protocol.py

# Optional native Mac gate. Install deployment/local/relay-mac/requirements.lock explicitly.
# A missing signing identity is a nonzero gate, not a skipped/passed check.
.PHONY: rm1-local-check
rm1-local-check:
	python3 scripts/rm1_local_check.py

.PHONY: rm2-local-check
rm2-local-check:
	python3 scripts/rm2_local_check.py
