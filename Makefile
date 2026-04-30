SHELL := /bin/bash
OPENCLAW_HOME ?= $(HOME)/.openclaw
AGENT_ID ?= main
WORKSPACE ?= $(HOME)/.openclaw/workspace
MODE ?= patch
TZ ?= Asia/Singapore

.PHONY: install validate cron-dry-run cron-install package layout

install:
	./scripts/install-openclaw-health.sh --home "$(OPENCLAW_HOME)" --agent-id "$(AGENT_ID)" --workspace "$(WORKSPACE)" --mode "$(MODE)"

validate:
	./scripts/validate-openclaw-health.py --home "$(OPENCLAW_HOME)" --agent-id "$(AGENT_ID)" --workspace "$(WORKSPACE)"

cron-dry-run:
	./scripts/register-openclaw-health-cron.sh --agent-id "$(AGENT_ID)" --tz "$(TZ)" --dry-run

cron-install:
	./scripts/register-openclaw-health-cron.sh --agent-id "$(AGENT_ID)" --tz "$(TZ)"

layout:
	find . -maxdepth 4 -type f | sort

package:
	cd /mnt/data && zip -r openclaw-health-v3.zip openclaw-health-v3 -x "*.DS_Store" "*/__pycache__/*"
