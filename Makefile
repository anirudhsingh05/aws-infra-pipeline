TERRAFORM  ?= terraform
TERRAGRUNT ?= terragrunt
PYTHON     ?= python3

TF_DIRS := $(wildcard modules/*) infra/pipeline

.PHONY: help fmt fmt-check validate lint check

help:
	@echo "fmt        format Terraform and Terragrunt files"
	@echo "fmt-check  fail if anything is not formatted"
	@echo "validate   terraform validate every module and infra/pipeline"
	@echo "lint       yamllint, and bash/python syntax of the buildspecs and ci/scripts"
	@echo "check      fmt-check + validate + lint (what CI runs)"

fmt:
	$(TERRAFORM) fmt -recursive
	$(TERRAGRUNT) hcl fmt

fmt-check:
	$(TERRAFORM) fmt -check -recursive -diff
	$(TERRAGRUNT) hcl fmt --check

validate:
	@set -e; for d in $(TF_DIRS); do \
		echo "== $$d"; \
		$(TERRAFORM) -chdir=$$d init -backend=false -input=false -no-color >/dev/null; \
		$(TERRAFORM) -chdir=$$d validate -no-color; \
	done

lint:
	yamllint -c .yamllint.yml ci/buildspecs .github
	$(PYTHON) tools/check_buildspecs.py

check: fmt-check validate lint
