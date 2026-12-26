MAKEFLAGS += --warn-undefined-variables

.ONESHELL:
.SHELLFLAGS := -o errtrace -o pipefail -o noclobber -o errexit -o nounset -c
SHELL := bash

PRE_COMMIT_VERSION ?= 4.7
PRE_COMMIT ?= uvx pre-commit@$(PRE_COMMIT_VERSION)
ARGS ?=

# every shell script whatever its name: the init script and vpnc-script carry
# a shebang, lib.sh a shell directive. -x follows the `. lib.sh` (source=
# directive in vpn-auth*.sh), so the variables they set for it count as used
SHELL_SCRIPTS := csd-post.sh deploy.sh lib.sh profile.sh vpn-auth.sh vpn-auth-sso.sh tests/*.sh tests/bats/*.bats \
	etc/init.d/oc-vpn.init etc/openconnect-vpn/run.sh etc/openconnect-vpn/vpnc-script

.DEFAULT_GOAL := help
.PHONY: help
help: ## Display this help screen
	@awk 'BEGIN {FS = ":.*##"; printf "\nUsage:\n  make \033[36m<target>\033[0m\n\n"} \
		/^[a-zA-Z_0-9\-\\.%]+:.*?##/ { printf "  \033[36m%-20s\033[0m %s\n", $$1, $$2 }' $(MAKEFILE_LIST)

.PHONY: lint
lint: lint.shellcheck lint.pre-commit ## Run all linters

.PHONY: lint.shellcheck
lint.shellcheck: ## shellcheck every script, the ones under etc/ included
	shellcheck --format=gcc -x $(SHELL_SCRIPTS)

.PHONY: lint.pre-commit
lint.pre-commit: ## pre-commit hooks: ruff, gitleaks, actionlint, renovate config, whitespace
	$(PRE_COMMIT) run --all-files $(ARGS)

.PHONY: test
test: test.bats ## Run offline tests with synthetic profiles and a mock SSH client
	tests/config.sh

.PHONY: test.bats
test.bats: ## Check deployment and reconnection handling with Bats
	bats $(ARGS) tests/bats
