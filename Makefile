# PostgreSQL CNPG Custom Image Makefile
PG_MAJOR ?= 17
PG_TAG       ?= $(PG_MAJOR)
DEBIAN_SUITE ?= bookworm
# PGDG appends the Debian major to package versions: pgdg12 on bookworm,
# pgdg13 on trixie.
PGDG_SUFFIX  ?= $(if $(filter bookworm,$(DEBIAN_SUITE)),pgdg12+1,pgdg13+1)

# Configuration
REGISTRY ?= ghcr.io
IMAGE_NAME ?= xataio/postgres-images/cnpg-postgres-plus
CNPG_BASE ?= ghcr.io/cloudnative-pg/postgresql:$(PG_TAG)-minimal-$(DEBIAN_SUITE)

# pg_duckdb package - use CNPG_BASE for PG16 (no pg_duckdb support)
ifeq ($(PG_MAJOR),16)
PG_DUCKDB_PKG ?= $(CNPG_BASE)
else
PG_DUCKDB_PKG ?= ghcr.io/xataio/postgres-images/pg-duckdb-pkg:v1.1.1-duckdbv1.4.3-pg$(PG_MAJOR)-xata1
endif
DUCKDB_EXTENSIONS ?= ghcr.io/xataio/postgres-images/duckdb-extensions:aa489ac8b7b3@sha256:27cfdfb07d277a89a11e3886805b6e65ee1684f151c778ee270c2056173a8dae
DOCKERFILE_DIR ?= docker/custom-postgres
DOCKERFILE ?= $(DOCKERFILE_DIR)/Dockerfile
PLATFORMS ?= linux/amd64,linux/arm64
DATE_TAG := $(shell date +%Y%m%d)
CONFIG_FILE ?= $(DOCKERFILE_DIR)/extensions.$(PG_MAJOR).json
DESCRIPTION ?= CNPG PostgreSQL with additional extensions and tools

# Security library package: xatautils, or pgprivs, which is the same library
# built under another name. The manifest for another name is the per-major
# manifest with the xatautils entry replaced by $(DOCKERFILE_DIR)/<name>.json.
SECURITY_LIB ?= xatautils
ifneq ($(SECURITY_LIB),xatautils)
SECURITY_LIB_CONFIG := build/$(SECURITY_LIB)/extensions.$(PG_MAJOR).json
ifneq ($(shell mkdir -p $(dir $(SECURITY_LIB_CONFIG)) && jq \
	--slurpfile lib $(DOCKERFILE_DIR)/$(SECURITY_LIB).json --arg major $(PG_MAJOR) \
	'(.extensions | map(.name) | index("xatautils")) as $$i \
	| if $$i == null then error("no xatautils entry to replace") else . end \
	| .extensions[$$i] = ($$lib[0] | del(.docs_url) | .file_check = "/usr/lib/postgresql/\($$major)/lib/\(.name).so")' \
	$(CONFIG_FILE) > $(SECURITY_LIB_CONFIG) && echo ok),ok)
$(error Cannot write the $(SECURITY_LIB) manifest from $(CONFIG_FILE))
endif
override CONFIG_FILE := $(SECURITY_LIB_CONFIG)
endif
# Default tag; CI overrides with commit SHA
IMAGE_TAG ?= latest

# GitHub token for private repository access
GITHUB_TOKEN ?= $(shell echo $$GITHUB_TOKEN)

# Validate GitHub token is available
ifndef GITHUB_TOKEN
$(warning GITHUB_TOKEN is not set - this will cause builds to fail when accessing private pgprivs repository)
endif

# Derived variables
FULL_IMAGE_NAME := $(REGISTRY)/$(IMAGE_NAME)

# Version tag. Bookworm images keep the bare version, so existing tags such as
# 17.6 do not change. Any other suite carries its name, so a trixie image is
# never mistaken for a bookworm one.
VERSION_TAG = $(if $(filter bookworm,$(DEBIAN_SUITE)),$(PG_VERSION),$(PG_VERSION)-$(DEBIAN_SUITE))

# Common tag set used by build commands
DOCKER_TAGS = \
	-t $(FULL_IMAGE_NAME):$(VERSION_TAG) \
	-t $(FULL_IMAGE_NAME):$(VERSION_TAG)-$(DATE_TAG) \
	-t $(FULL_IMAGE_NAME):$(IMAGE_TAG)

# extract names where preload_required==true, wrap each in single-quotes,
# then join them with commas
PRELOAD_LIBS := $(shell \
  jq -r '.extensions[] | select(.preload_required==true) | .name' $(CONFIG_FILE) \
    | sed "s/.*/'&'/" \
    | paste -sd, - \
)

# Default target
.PHONY: help
help: ## Show this help message
	@echo "$(DESCRIPTION) Image Build"
	@echo "Available targets:"
	@awk 'BEGIN {FS = ":.*?## "} /^[a-zA-Z_-]+:.*?## / {printf "  %-20s %s\n", $$1, $$2}' $(MAKEFILE_LIST)

.PHONY: pull-base
pull-base: ## Pull the base CNPG PostgreSQL image
	@echo "Pulling base image: $(CNPG_BASE)"
	docker pull $(CNPG_BASE)

.PHONY: get-pg-version
get-pg-version: pull-base ## Get PostgreSQL version from base image
	$(eval PG_VERSION := $(shell docker run --rm $(CNPG_BASE) postgres -V | awk '{print $$3}'))
	@echo "PostgreSQL major target: $(PG_MAJOR)"
	@echo "PostgreSQL version (from base): $(PG_VERSION)"

.PHONY: get-base-digest
get-base-digest: pull-base ## Get base image digest
	$(eval BASE_DIGEST := $(shell docker image inspect $(CNPG_BASE) --format '{{.Id}}'))
	@echo "Base image digest: $(BASE_DIGEST)"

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
build-local: get-pg-version get-base-digest check-github-token ## Build image locally for testing
	@echo "Building local image (tags: $(VERSION_TAG), $(VERSION_TAG)-$(DATE_TAG), $(IMAGE_TAG))..."
	@# --load copies the image into the Docker image store when BUILDX_BUILDER
	@# selects a docker-container builder. The default builder ignores it.
	@echo "$(GITHUB_TOKEN)" | docker build \
		-f $(DOCKERFILE) \
		$(DOCKER_TAGS) \
		--load \
		--label "base.digest=$(BASE_DIGEST)" \
		--label "org.opencontainers.image.source=https://github.com/xataio/postgres-images" \
		--label "org.opencontainers.image.description=$(DESCRIPTION)" \
		--label "org.opencontainers.image.licenses=PostgreSQL" \
		--build-arg CNPG_BASE=$(CNPG_BASE) \
		--build-arg PG_MAJOR=$(PG_MAJOR) \
		--build-arg CONFIG_FILE=$(CONFIG_FILE) \
		--build-arg POSTGIS_CLI_VERSION_17=$(POSTGIS_CLI_VERSION_17) \
		--build-arg PGDG_SUFFIX=$(PGDG_SUFFIX) \
		--build-arg PG_DUCKDB_PKG=$(PG_DUCKDB_PKG) \
		--build-arg DUCKDB_EXTENSIONS=$(DUCKDB_EXTENSIONS) \
		--build-arg SECURITY_LIB=$(SECURITY_LIB) \
		--secret id=github_token,src=/dev/stdin \
		.

.PHONY: test
test: ## Run tests on the built image
	@echo "Running tests on $(FULL_IMAGE_NAME):$(IMAGE_TAG)"
	@docker rm -f pg-test 2>/dev/null || true

	@echo "Starting PostgreSQL container..."
	docker run -d --name pg-test \
		-e POSTGRES_PASSWORD=test \
		-e POSTGRES_INITDB_ARGS="--auth-host=trust --encoding=UTF8" \
		-e PGDATA=/var/lib/postgresql/data \
		--user postgres \
		"$(FULL_IMAGE_NAME):$(IMAGE_TAG)" \
		bash -c 'echo "Starting initialization..." && mkdir -p $$PGDATA && if [ ! -f $$PGDATA/PG_VERSION ]; then echo "Initializing database..." && initdb $$POSTGRES_INITDB_ARGS; fi && echo "Starting PostgreSQL..." && postgres'

	@echo "Waiting for PostgreSQL to be ready..."
	@timeout 60s bash -c 'until docker exec pg-test pg_isready 2>/dev/null; do sleep 2; done' || \
		(echo "=== Container failed to start, showing logs ===" && docker logs pg-test && exit 1)

	@echo "Testing basic functionality..."
	docker exec pg-test psql -U postgres -c "SELECT version();"

	@echo "Applying postgres_config settings…"
	@jq -r '.postgres_config[] | "\(.setting) \(.value|@sh)"' $(CONFIG_FILE) \
	  | while IFS=' ' read -r setting val; do \
	      sql="ALTER SYSTEM SET $$setting = $$val;"; \
	      echo " → $$sql"; \
	      docker exec pg-test psql -U postgres -c "$$sql"; \
	    done

	@if [ -n "$(PRELOAD_LIBS)" ]; then \
		echo "Setting shared_preload_libraries to: $(PRELOAD_LIBS)"; \
		docker exec pg-test psql -U postgres -c "ALTER SYSTEM SET shared_preload_libraries TO $(PRELOAD_LIBS);"; \
		echo "Restarting PostgreSQL..."; \
		docker restart pg-test; \
		timeout 60s bash -c 'until docker exec pg-test pg_isready 2>/dev/null; do sleep 2; done' || \
			(echo "=== Container failed after restart, showing logs ===" && docker logs pg-test && exit 1); \
		echo "Verifying preloaded libraries..."; \
		docker exec pg-test psql -U postgres -c "SHOW shared_preload_libraries;"; \
	else \
		echo "No extensions require preloading, skipping shared_preload_libraries configuration"; \
	fi

	@echo "Applying postgres_config_post_restart settings (if any)…"
	@jq -r '.postgres_config_post_restart[]? | "\(.setting) \(.value|@sh)"' $(CONFIG_FILE) \
	  | while IFS=' ' read -r setting val; do \
	      sql="ALTER SYSTEM SET $$setting = $$val;"; \
	      echo " → $$sql"; \
	      docker exec pg-test psql -U postgres -c "$$sql"; \
	    done
	@if jq -e '.postgres_config_post_restart | length > 0' $(CONFIG_FILE) >/dev/null 2>&1; then \
		echo "Reloading configuration..."; \
		docker exec pg-test psql -U postgres -c "SELECT pg_reload_conf();"; \
	fi

	@echo "Verifying declared shared objects exist (file_check)…"
	@jq -r '.extensions[] | select(.file_check and .file_check != "") | .file_check' $(CONFIG_FILE) \
	  | while read -r path; do \
	      echo " → checking $$path"; \
	      docker exec pg-test bash -lc "[ -f $$path ] || { echo 'Missing: $$path'; exit 1; }"; \
	    done


	@echo "Testing all extensions from $(CONFIG_FILE)..."
	@jq -r '.extensions[] | select(.test_enabled==true) | .name' $(CONFIG_FILE) | while read -r ext; do \
    	echo "Testing extension: $$ext"; \
    	echo "Running commands for $$ext:"; \
    	jq -r --arg ext "$$ext" '.extensions[] | select(.name == $$ext and .test_enabled==true) | .test_commands[]' $(CONFIG_FILE) | sed 's/^/ → /'; \
    	if ! jq -r --arg ext "$$ext" '.extensions[] | select(.name == $$ext and .test_enabled==true) | .test_commands[]' $(CONFIG_FILE) | docker exec -i pg-test psql -U postgres -v ON_ERROR_STOP=1; then \
        	echo "ERROR: Commands failed for extension $$ext"; \
        	docker rm -f pg-test; \
        	exit 1; \
    	fi; \
	done

	@if [ "$(SECURITY_LIB)" != "xatautils" ]; then \
		echo "Verifying that the image has $(SECURITY_LIB) in place of xatautils..."; \
		found="$$(docker exec -u root pg-test find / -xdev -iname '*xatautils*')"; \
		settings="$$(docker exec pg-test psql -U postgres -tAc "SELECT name FROM pg_settings WHERE name ILIKE '%xatautils%' OR setting ILIKE '%xatautils%'")"; \
		if [ -n "$$found$$settings" ]; then \
			echo "ERROR: xatautils found in the image:"; echo "$$found"; echo "$$settings"; \
			docker rm -f pg-test; \
			exit 1; \
		fi; \
	fi

	@echo "Listing available extensions..."
	docker exec pg-test psql -U postgres -c "SELECT name FROM pg_available_extensions ORDER BY name;"

	@echo "Verifying SQL extension versions..."
	docker exec pg-test /usr/local/bin/verify-extensions.sh

	@echo "Cleaning up test container..."
	docker rm -f pg-test
	@echo "All tests passed!"

.PHONY: test-compat
test-compat: ## Check extensions, locales and backup/restore offline
	test/run.sh "$(FULL_IMAGE_NAME):$(IMAGE_TAG)" "$(PG_MAJOR)" "$(SECURITY_LIB)" "$(DOCKERFILE_DIR)"

.PHONY: test-cnpg
test-cnpg: ## Test on kind (set OLD_IMAGE to check image replacement)
	test/cnpg-smoke.sh $(if $(OLD_IMAGE),--old "$(OLD_IMAGE)") "$(FULL_IMAGE_NAME):$(IMAGE_TAG)" "$(PG_MAJOR)" "$(SECURITY_LIB)" "$(DOCKERFILE_DIR)"

.PHONY: build-and-test
build-and-test: build-local test ## Build locally and run tests

.PHONY: update-duckdb-extensions
update-duckdb-extensions: ## Refresh the DuckDB extension pins for the DuckDB version in PG_DUCKDB_PKG
	scripts/update-duckdb-extensions.sh $(patsubst duckdb%,%,$(filter duckdbv%,$(subst -, ,$(PG_DUCKDB_PKG))))

.PHONY: setup-buildx
setup-buildx: ## Setup Docker buildx for multi-platform builds
	@if ! docker buildx ls | grep -q multiarch; then \
		echo "Creating buildx instance for multi-platform builds..."; \
		docker buildx create --name multiarch --use --platform $(PLATFORMS); \
	else \
		echo "Using existing buildx instance..."; \
		docker buildx use multiarch; \
	fi

.PHONY: build-multiarch
build-multiarch: get-pg-version get-base-digest check-github-token setup-buildx ## Build multi-architecture image (no push)
	@echo "Building multi-architecture image (tags: latest, $(VERSION_TAG), $(VERSION_TAG)-$(DATE_TAG), $(IMAGE_TAG))..."
	@echo "$(GITHUB_TOKEN)" | docker buildx build \
		-f $(DOCKERFILE) \
		--platform $(PLATFORMS) \
		$(DOCKER_TAGS) \
		--label "base.digest=$(BASE_DIGEST)" \
		--label "org.opencontainers.image.source=https://github.com/xataio/postgres-images" \
		--label "org.opencontainers.image.description=$(DESCRIPTION)" \
		--label "org.opencontainers.image.licenses=PostgreSQL" \
		--build-arg CNPG_BASE=$(CNPG_BASE) \
		--build-arg PG_MAJOR=$(PG_MAJOR) \
		--build-arg CONFIG_FILE=$(CONFIG_FILE) \
		--build-arg POSTGIS_CLI_VERSION_17=$(POSTGIS_CLI_VERSION_17) \
		--build-arg PGDG_SUFFIX=$(PGDG_SUFFIX) \
		--build-arg PG_DUCKDB_PKG=$(PG_DUCKDB_PKG) \
		--build-arg DUCKDB_EXTENSIONS=$(DUCKDB_EXTENSIONS) \
		--build-arg SECURITY_LIB=$(SECURITY_LIB) \
		--secret id=github_token,src=/dev/stdin \
		.

.PHONY: push-arch
push-arch: get-pg-version get-base-digest check-github-token setup-buildx ## Build and push multi-architecture image
	@echo "Building and pushing multi-architecture image (tags: $(IMAGE_TAG))..."
	@echo "$(GITHUB_TOKEN)" | docker buildx build \
		-f $(DOCKERFILE) \
		--platform $(PLATFORMS) \
		-t $(FULL_IMAGE_NAME):$(IMAGE_TAG) \
		--label "base.digest=$(BASE_DIGEST)" \
		--label "org.opencontainers.image.source=https://github.com/xataio/postgres-images" \
		--label "org.opencontainers.image.description=$(DESCRIPTION)" \
		--label "org.opencontainers.image.licenses=PostgreSQL" \
		--build-arg CNPG_BASE=$(CNPG_BASE) \
		--build-arg PG_MAJOR=$(PG_MAJOR) \
		--build-arg CONFIG_FILE=$(CONFIG_FILE) \
		--build-arg POSTGIS_CLI_VERSION_17=$(POSTGIS_CLI_VERSION_17) \
		--build-arg PGDG_SUFFIX=$(PGDG_SUFFIX) \
		--build-arg PG_DUCKDB_PKG=$(PG_DUCKDB_PKG) \
		--build-arg DUCKDB_EXTENSIONS=$(DUCKDB_EXTENSIONS) \
		--build-arg SECURITY_LIB=$(SECURITY_LIB) \
		--secret id=github_token,src=/dev/stdin \
		--output type=image,push=true \
		.

	@echo "Pushed $(FULL_IMAGE_NAME):$(IMAGE_TAG) Platforms: $(PLATFORMS)"

.PHONY: check-base-updated
check-base-updated: get-base-digest get-pg-version ## Check if base image has been updated
	@echo "Checking if base image has been updated (reference tag: $(VERSION_TAG))..."
	@if docker pull $(FULL_IMAGE_NAME):$(VERSION_TAG) 2>/dev/null; then \
		EXISTING_DIGEST=$$(docker image inspect $(FULL_IMAGE_NAME):$(VERSION_TAG) --format '{{index .Config.Labels "base.digest"}}' 2>/dev/null || echo ""); \
		if [ "$$EXISTING_DIGEST" = "$(BASE_DIGEST)" ]; then \
			echo "Base image unchanged, no rebuild needed"; \
			exit 1; \
		else \
			echo "Base image updated, rebuild needed"; \
		fi; \
	else \
		echo "No existing image with tag $(VERSION_TAG) found, build needed"; \
	fi

.PHONY: clean
clean: ## Clean up Docker resources
	@echo "Cleaning up..."
	-docker rm -f pg-test pg-verify 2>/dev/null
	-docker system prune -f
	@echo "Cleanup complete"

.PHONY: show-info
show-info: get-pg-version get-base-digest ## Show build information
	@echo "=== Build Information ==="
	@echo "Registry: $(REGISTRY)"
	@echo "Image Name: $(IMAGE_NAME)"
	@echo "Full Image: $(FULL_IMAGE_NAME)"
	@echo "Base Image: $(CNPG_BASE)"
	@echo "PG Major (target): $(PG_MAJOR)"
	@echo "CNPG Base Tag: $(PG_TAG)"
	@echo "PostgreSQL Version: $(PG_VERSION)"
	@echo "Base Digest: $(BASE_DIGEST)"
	@echo "Date Tag: $(DATE_TAG)"
	@echo "Platforms: $(PLATFORMS)"
	@echo "Dockerfile: $(DOCKERFILE)"
	@echo "Image Tag: $(IMAGE_TAG)"
	@echo "Config File: $(CONFIG_FILE)"
	@echo "Security Library: $(SECURITY_LIB)"
	@echo "GitHub Token: $(if $(GITHUB_TOKEN),SET,NOT SET)"

# CI-friendly target that mirrors the GitHub Actions logic
.PHONY: ci-build
ci-build: check-github-token ## CI build process (build, test, verify, and conditionally push)
	@echo "Starting CI build process..."
	@if $(MAKE) check-base-updated 2>/dev/null; then \
		echo "Base image updated, proceeding with build..."; \
		$(MAKE) build-and-test && \
		$(MAKE) push-arch; \
	else \
		echo "Base image unchanged, skipping build"; \
	fi

# for testing outside of CI
# needs snyk installed and snyk auth
.PHONY: scan
scan: ## Run Snyk vulnerability scan (on demand)
	@echo "Running Snyk container scan for $(FULL_IMAGE_NAME):$(IMAGE_TAG)..."
	@snyk container test $(FULL_IMAGE_NAME):$(IMAGE_TAG) --severity-threshold=high

# Convenience: build/push both majors
.PHONY: build-both
build-both: check-github-token
	@echo "Building both PG versions with GitHub token..."
	$(MAKE) build-and-test PG_MAJOR=17 IMAGE_TAG=pg17
	$(MAKE) build-and-test PG_MAJOR=18 IMAGE_TAG=pg18

.PHONY: push-both
push-both: check-github-token
	@echo "Pushing both PG versions with GitHub token..."
	$(MAKE) push-arch PG_MAJOR=17 IMAGE_TAG=pg17
	$(MAKE) push-arch PG_MAJOR=18 IMAGE_TAG=pg18

# Test GitHub token access to pgprivs repository
.PHONY: test-github-access
test-github-access: check-github-token ## Test GitHub token access to pgprivs repository
	@echo "Testing GitHub token access to ClickHouse/pgprivs repository..."
	@if curl -fsL -H "Authorization: token $(GITHUB_TOKEN)" \
		-H "Accept: application/vnd.github.v3+json" \
		"https://api.github.com/repos/ClickHouse/pgprivs" >/dev/null 2>&1; then \
		echo "✓ GitHub token has access to ClickHouse/pgprivs repository"; \
	else \
		echo "✗ GitHub token does NOT have access to ClickHouse/pgprivs repository"; \
		echo "Please ensure:"; \
		echo "  1. Token has 'repo' scope"; \
		echo "  2. Token has access to the ClickHouse organization"; \
		echo "  3. Token has read access to pgprivs repository"; \
		exit 1; \
	fi
