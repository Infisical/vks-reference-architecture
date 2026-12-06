# Infisical on vSphere Kubernetes Service: install and validation targets.
# Settings come from config.env (copy config.env.example). Run `make help` for the list.

SHELL := /usr/bin/env bash
SCRIPTS := scripts

.DEFAULT_GOAL := help
.PHONY: help all preflight mirror-images platform install configure integrations validate report teardown kind-up kind-down lint

help: ## Show the available targets
	@awk 'BEGIN {FS = ":.*## "} /^[a-z-]+:.*## / {printf "  %-14s %s\n", $$1, $$2}' $(MAKEFILE_LIST)

all: preflight platform install configure integrations validate report ## Install, validate, and write the report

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

report: ## Write evidence/ra-evidence.md with the reference architecture tables
	@$(SCRIPTS)/report.sh

teardown: ## Remove everything the scripts installed
	@$(SCRIPTS)/teardown.sh

kind-up: ## Create the local kind cluster that behaves like VKS
	@hack/kind/up.sh

kind-down: ## Delete the local kind cluster
	@hack/kind/down.sh

lint: ## Check shell scripts and YAML
	@bash -n $(SCRIPTS)/*.sh $(SCRIPTS)/lib/*.sh hack/kind/*.sh
	@command -v shellcheck >/dev/null && shellcheck -S warning $(SCRIPTS)/*.sh $(SCRIPTS)/lib/*.sh || echo "shellcheck not installed; syntax check only"
	@command -v yamllint >/dev/null && yamllint -d relaxed manifests || echo "yamllint not installed; skipped YAML lint"
