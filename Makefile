# Common local tasks. Targets that need secrets load them from the cash-v3
# 1Password Environment through `op run`; see "Environment Setup" in README.md.
# The test shards match .github/workflows/test.yml.

OP_ENV ?= 4uilaxsehc43c2ehzjslmb5nda
OP     := op run --environment $(OP_ENV) --

# Lend (Aave v4) tests run against an Optimism fork.
LEND_FORK := TEST_CHAIN=10 TEST_RPC="$$OPTIMISM_RPC"

.PHONY: help install build sizes clean test test-safe test-rest test-deployed test-lend test-soak test-match script

help: ## List targets
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  %-14s %s\n", $$1, $$2}'

install: ## Install Forge and pnpm dependencies
	forge install
	pnpm install

build: ## Compile contracts
	forge build

sizes: ## Compile and check contract sizes (CI size gate)
	forge build --sizes

clean: ## Remove build artifacts and cache
	forge clean

test: ## Run every default-profile test
	$(OP) forge test -vvv

test-safe: ## CI shard: test/safe/**
	$(OP) forge test -vvv --match-path 'test/safe/**'

test-rest: ## CI shard: everything outside safe, deployed-sanity and bytecode verification
	$(OP) forge test -vvv --no-match-path 'test/{safe,deployed-sanity,upgrade-bytecode-verification}/**'

test-deployed: ## CI shard: deployed-sanity and upgrade-bytecode-verification fork tests
	$(OP) forge test -vvv --match-path 'test/{deployed-sanity,upgrade-bytecode-verification}/**'

test-lend: ## CI shard: lend (Aave v4) tests on an Optimism fork
	$(OP) sh -c 'FOUNDRY_PROFILE=lend $(LEND_FORK) forge test -vvv --match-path "test/safe/modules/cash/lend/**"'

test-soak: ## Longer lend invariant campaign (local only, not in CI)
	$(OP) sh -c 'FOUNDRY_PROFILE=soak $(LEND_FORK) forge test -vvv --match-path "test/safe/modules/cash/lend/*Invariant*"'

test-match: ## Run tests in one path: make test-match MATCH=test/path/File.t.sol
	@test -n "$(MATCH)" || { echo "Set MATCH, e.g. make test-match MATCH=test/path/File.t.sol"; exit 1; }
	$(OP) forge test -vvv --match-path '$(MATCH)'

script: ## Run a Forge script: make script SCRIPT=scripts/X.s.sol:X RPC=optimism [ARGS="--broadcast --verify"]
	@test -n "$(SCRIPT)" -a -n "$(RPC)" || { echo "Set SCRIPT and RPC (an alias from [rpc_endpoints] in foundry.toml)"; exit 1; }
	$(OP) forge script $(SCRIPT) --rpc-url $(RPC) -vvvv $(ARGS)
