# PostgreSQL Image Makefile

# Configuration
TARGET ?= cnpg-postgres-plus-18
REGISTRY ?= localhost/postgres-images
IMAGE_TAG ?= test
# Published image to replace in test-cnpg; empty skips the replacement check
OLD_IMAGE ?=

# GitHub token for private repository access
GITHUB_TOKEN ?= $(shell echo $$GITHUB_TOKEN)

# Validate GitHub token is available
ifndef GITHUB_TOKEN
$(warning GITHUB_TOKEN is not set - this will cause builds to fail when accessing private pgprivs repository)
endif

# Derived variables
FULL_IMAGE_NAME := $(REGISTRY)/$(TARGET)
# The test scripts need the major, security library and manifest directory of
# TARGET. They are read from Bake so that docker-bake.hcl stays the only place
# that sets them.
BAKE_TARGET_ARGS = docker buildx bake --print $(TARGET) | jq -r \
	'.target["$(TARGET)"].args | [.PG_MAJOR, .SECURITY_LIB, (.MANIFEST_DIR // "docker/custom-postgres")] | @sh'

# Default target
.PHONY: help
help: ## Show this help message
	@echo "PostgreSQL Image Build"
	@echo "Available targets:"
	@awk 'BEGIN {FS = ":.*?## "} /^[a-zA-Z_-]+:.*?## / {printf "  %-20s %s\n", $$1, $$2}' $(MAKEFILE_LIST)

.PHONY: check-github-token
check-github-token: ## Check if GitHub token is set
	@if [ -z "$(GITHUB_TOKEN)" ]; then \
		echo "ERROR: GITHUB_TOKEN environment variable is required for accessing private pgprivs repository"; \
		echo "Please set GITHUB_TOKEN with a token that has read access to the ClickHouse/pgprivs repository"; \
		echo ""; \
		echo "Example:"; \
		echo "  export GITHUB_TOKEN=\"ghp_your_token_here\""; \
		echo "  make build-local"; \
		echo ""; \
		echo "Token requirements:"; \
		echo "  - 'repo' scope for private repository access"; \
		echo "  - Read access to ClickHouse/pgprivs repository"; \
		exit 1; \
	else \
		echo "✓ GitHub token is set (length: $$(echo '$(GITHUB_TOKEN)' | wc -c) chars)"; \
		echo "✓ Ready to access private pgprivs repository"; \
	fi

.PHONY: build-local
build-local: check-github-token ## Build image locally for testing
	@echo "Building $(TARGET) as $(FULL_IMAGE_NAME):$(IMAGE_TAG)..."
	docker buildx bake --load --set '*.tags=$(FULL_IMAGE_NAME):$(IMAGE_TAG)' $(TARGET)

.PHONY: test
test: test-compat ## Run tests on the built image

.PHONY: test-compat
test-compat: ## Check extensions, locales and backup/restore offline
	@args="$$($(BAKE_TARGET_ARGS))"; \
	[ -n "$$args" ] || { echo "ERROR: cannot read Bake target $(TARGET)"; exit 1; }; \
	eval "set -- $$args"; \
	test/run.sh "$(FULL_IMAGE_NAME):$(IMAGE_TAG)" "$$1" "$$2" "$$3"

.PHONY: test-cnpg
test-cnpg: ## Test on kind (set OLD_IMAGE to check image replacement)
	@args="$$($(BAKE_TARGET_ARGS))"; \
	[ -n "$$args" ] || { echo "ERROR: cannot read Bake target $(TARGET)"; exit 1; }; \
	eval "set -- $$args"; \
	test/cnpg-smoke.sh $(if $(OLD_IMAGE),--old "$(OLD_IMAGE)") "$(FULL_IMAGE_NAME):$(IMAGE_TAG)" "$$1" "$$2" "$$3"

.PHONY: build-and-test
build-and-test: build-local test ## Build locally and run tests

# The DuckDB version is the duckdbv<version> part of the PG_DUCKDB_PKG tag that
# Bake pins for analytics.
.PHONY: update-duckdb-extensions
update-duckdb-extensions: ## Refresh the DuckDB extension pins for the DuckDB version in PG_DUCKDB_PKG
	@pkg="$$(docker buildx bake --print xata-analytics | jq -r '[.target[].args.PG_DUCKDB_PKG] | first // empty')"; \
	version="$$(printf '%s\n' "$$pkg" | sed -nE 's/.*-duckdb(v[0-9][0-9.]*)-.*/\1/p')"; \
	[ -n "$$version" ] || { echo "ERROR: cannot read the DuckDB version from PG_DUCKDB_PKG '$$pkg'"; exit 1; }; \
	scripts/update-duckdb-extensions.sh "$$version"

.PHONY: clean
clean: ## Clean up Docker resources
	@echo "Cleaning up..."
	-docker rmi $(FULL_IMAGE_NAME):$(IMAGE_TAG) 2>/dev/null
	@echo "Cleanup complete"

.PHONY: show-info
show-info: ## Show build information
	@echo "=== Build Information ==="
	@echo "Target: $(TARGET)"
	@echo "Registry: $(REGISTRY)"
	@echo "Full Image: $(FULL_IMAGE_NAME)"
	@echo "Image Tag: $(IMAGE_TAG)"
	@echo "Bake Args (PG major, security library, manifest dir): $$($(BAKE_TARGET_ARGS))"
	@echo "GitHub Token: $(if $(GITHUB_TOKEN),SET,NOT SET)"

# for testing outside of CI
# needs snyk installed and snyk auth
.PHONY: scan
scan: ## Run Snyk vulnerability scan (on demand)
	@echo "Running Snyk container scan for $(FULL_IMAGE_NAME):$(IMAGE_TAG)..."
	@snyk container test $(FULL_IMAGE_NAME):$(IMAGE_TAG) --severity-threshold=high
