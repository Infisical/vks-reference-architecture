# Infisical on vSphere Kubernetes Service: install and validation targets.
# Settings come from config.env (copy config.env.example). Run `make help` for the list.

SHELL := /usr/bin/env bash
SCRIPTS := scripts

.DEFAULT_GOAL := help
# The stages share credentials and cluster state; never run them in parallel.
.NOTPARALLEL:
.PHONY: help all preflight mirror-images platform install configure integrations validate report kind-up kind-down lint

help: ## Show the available targets
	@awk 'BEGIN {FS = ":.*## "} /^[a-z-]+:.*## / {printf "  %-14s %s\n", $$1, $$2}' $(MAKEFILE_LIST)

# Stages that record a failed test exit 3: the run continues and exits non-zero at the end.
# Any other error stops the run.
all: ## Install, validate, and write the report (limit tests with TESTS="ROT ISO"; exits non-zero if a test fails)
	@rc=0; for stage in preflight platform install configure integrations validate; do \
	  if [ $$stage = validate ]; then $(SCRIPTS)/validate.sh $(TESTS); else $(SCRIPTS)/$$stage.sh; fi; status=$$?; \
	  if [ $$status -eq 3 ]; then rc=3; elif [ $$status -ne 0 ]; then exit $$status; fi; \
	done; $(SCRIPTS)/report.sh || rc=$$?; exit $$rc

preflight: ## Record cluster facts, Pod Security defaults, and outbound access
	@$(SCRIPTS)/preflight.sh

mirror-images: ## List required images and copy them to MIRROR_REGISTRY
	@$(SCRIPTS)/mirror-images.sh

platform: ## Create namespaces (default profile) or the production data tier and ingress
	@$(SCRIPTS)/platform.sh

install: ## Install and bootstrap Infisical
	@$(SCRIPTS)/install.sh

configure: ## Create projects, machine identities with Kubernetes Auth, and the private CA
	@$(SCRIPTS)/configure.sh

integrations: ## Deploy the Secrets Operator, Agent Injector, CSI provider, and PKI Issuer
	@$(SCRIPTS)/integrations.sh

validate: ## Run the validation tests (limit with TESTS="ROT ISO")
	@$(SCRIPTS)/validate.sh $(TESTS)

report: ## Write $$STATE_DIR/evidence/ra-evidence.md with the reference architecture tables
	@$(SCRIPTS)/report.sh

kind-up: ## Create the local kind cluster that behaves like VKS
	@hack/kind/up.sh

kind-down: ## Delete the local kind cluster
	@hack/kind/down.sh

lint: ## Check shell scripts and YAML
	@for f in $(SCRIPTS)/*.sh $(SCRIPTS)/lib/*.sh hack/kind/*.sh; do bash -n "$$f" || exit 1; done
	@if command -v shellcheck >/dev/null; then shellcheck -S warning -x $(SCRIPTS)/*.sh $(SCRIPTS)/lib/*.sh hack/kind/*.sh; else echo "shellcheck not installed; syntax check only"; fi
	@if command -v yamllint >/dev/null; then yamllint -d relaxed manifests; else echo "yamllint not installed; skipped YAML lint"; fi
