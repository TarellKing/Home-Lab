# =============================================================================
# detection-lab honeynet -- two layers, applied in order.
# =============================================================================
#   platform  = persistent (log groups + IAM). You rarely destroy this.
#   honeynet  = disposable (security group + EC2). Tear down freely; logs stay.
#
# Everyday loop:
#   make up            # bring the whole lab online
#   ...attack it, query logs...
#   make down          # kill the EC2/SG, KEEP all logs + history
#   make up            # rebuild -- same log groups, pipeline still works
# =============================================================================

ORG      := terraform/org
PLATFORM := terraform/layers/platform
HONEYNET := terraform/layers/honeynet
TF := terraform

# State backend lives in S3 (created by terraform/bootstrap). For local use,
# export these first -- they are the same values as the GitHub secrets:
#   export TF_STATE_BUCKET=home-lab-honeynet-tfstate-<acct>-<suffix>
#   export TF_LOCK_TABLE=home-lab-honeynet-tflock
# (`cd terraform/bootstrap && terraform output` prints them.)
AWS_REGION      ?= us-east-1
TF_STATE_BUCKET ?=
TF_LOCK_TABLE   ?=

BACKEND = -backend-config="bucket=$(TF_STATE_BUCKET)" \
          -backend-config="region=$(AWS_REGION)" \
          -backend-config="dynamodb_table=$(TF_LOCK_TABLE)" \
          -backend-config="encrypt=true"

# honeynet reads the platform layer's state; tell it where.
export TF_VAR_platform_state_bucket = $(TF_STATE_BUCKET)
export TF_VAR_aws_region            = $(AWS_REGION)

# Detection-as-code. The rules read the same catalog the Terraform does, so a
# rule can never name a log group that does not exist. Credentials for the
# Elastic stack come from the environment -- see detections/README.md.
DAC := python3 detections/dac.py

.PHONY: help fmt validate \
        org-init org-plan org-apply \
        platform-init platform-plan platform-apply platform-destroy \
        honeynet-init honeynet-plan honeynet-apply honeynet-destroy \
        up down status destroy-all \
        detections-validate detections-groups detections-pipeline \
        detections-deploy detections-status detections-preview \
        fleet-apply fleet-status \
        detonate-list

help:
	@echo "Org guardrails:      make org-init org-plan org-apply  (once, mgmt acct)"
	@echo "Setup (run once):    make platform-init honeynet-init"
	@echo "Bring lab up:        make up"
	@echo "Tear lab down:       make down        (keeps logs)"
	@echo "Status/outputs:      make status"
	@echo "Nuke everything:     make destroy-all (deletes logs too)"
	@echo ""
	@echo "Detections:"
	@echo "  make detections-validate   lint rules (no network)"
	@echo "  make detections-groups     show derived log groups"
	@echo "  make detections-pipeline   install the ingest pipeline"
	@echo "  make detections-deploy     upsert rules into Kibana"
	@echo "  make detections-status     git vs deployed"
	@echo "  make fleet-apply           upsert Fleet package policies"
	@echo "  make fleet-status          Fleet: git vs live"
	@echo "  make detections-preview    dry-run rules against real data"
	@echo "  make detonate-list         approved emulation techniques"

fmt:
	$(TF) -chdir=$(ORG) fmt -recursive
	$(TF) -chdir=$(PLATFORM) fmt -recursive
	$(TF) -chdir=$(HONEYNET) fmt -recursive

validate:
	$(TF) -chdir=$(ORG) validate
	$(TF) -chdir=$(PLATFORM) validate
	$(TF) -chdir=$(HONEYNET) validate

# --- org (management account: guardrails, budgets, the honeynet account) -----
# Runs against the ORGANIZATION MANAGEMENT account, not the honeynet account,
# and keeps local state (it creates the account the other layers live in).
#
# Credentials: `aws login` stores a session the Terraform AWS provider cannot
# read, so each recipe below mints temporary env credentials from that session
# via `aws configure export-credentials`. Nothing is written to disk and no
# static access keys are created. If a recipe reports "no valid credential
# sources", the login session has expired -- run `aws login` and retry.
#
# Inputs come from terraform/org/terraform.tfvars, which is gitignored because
# this repository is public. Copy terraform.tfvars.example and fill it in first.
org-init:
	$(TF) -chdir=$(ORG) init -input=false

org-plan:
	@eval "$$(aws configure export-credentials --format env)"; $(TF) -chdir=$(ORG) plan

org-apply:
	@eval "$$(aws configure export-credentials --format env)"; $(TF) -chdir=$(ORG) apply

# --- platform ---------------------------------------------------------------
platform-init:
	$(TF) -chdir=$(PLATFORM) init $(BACKEND) -backend-config="key=honeynet/platform/dev.tfstate"

platform-plan:
	$(TF) -chdir=$(PLATFORM) plan

platform-apply:
	$(TF) -chdir=$(PLATFORM) apply

platform-destroy:
	$(TF) -chdir=$(PLATFORM) destroy

# --- honeynet ---------------------------------------------------------------
honeynet-init:
	$(TF) -chdir=$(HONEYNET) init $(BACKEND) -backend-config="key=honeynet/honeynet/dev.tfstate"

honeynet-plan:
	$(TF) -chdir=$(HONEYNET) plan

honeynet-apply:
	$(TF) -chdir=$(HONEYNET) apply

honeynet-destroy:
	$(TF) -chdir=$(HONEYNET) destroy

# --- convenience ------------------------------------------------------------
# Platform must exist before the honeynet can read its outputs.
up: platform-apply honeynet-apply

# Tears down only the disposable layer. Log groups and history survive.
down: honeynet-destroy

status:
	@echo "=== honeynet ===" && $(TF) -chdir=$(HONEYNET) output || true

# Full teardown, logs included. Order matters: honeynet depends on platform.
destroy-all: honeynet-destroy platform-destroy

# --- detections -------------------------------------------------------------
# validate needs nothing but the repo. Everything below it needs a reachable
# Kibana and ELASTIC_PASSWORD in the environment.
detections-validate:
	$(DAC) validate

detections-groups:
	$(DAC) groups

detections-pipeline:
	$(DAC) pipeline

detections-deploy: detections-validate
	$(DAC) deploy

detections-status:
	$(DAC) status

detections-preview:
	$(DAC) preview

# The Fleet inputs that feed the rules. Validated by detections-validate
# alongside them, because a rule is only as good as the input behind it.
fleet-apply: detections-validate
	$(DAC) fleet-apply

fleet-status:
	$(DAC) fleet-status

detonate-list:
	@echo "=== Atomic Red Team (runs on the honeynet host) ==="
	@./detections/detonate/atomic.sh --list
	@echo ""
	@echo "=== Stratus Red Team (runs against the AWS account) ==="
	@./detections/detonate/stratus.sh --list
