# Xata PostgreSQL CNPG Custom Image

Contains custom-built PostgreSQL images for the Xata platform.

The repository is open source and the images are public, but we only offer support for these images as part of the Xata platform. See https://xata.io for details.

## Image builds

| Image | PostgreSQL majors | Security library |
| --- | --- | --- |
| `cnpg-postgres-plus` | 16, 17, 18, 19 | `xatautils` |
| `postgres` | 17, 18, 19 | `pgprivs` |
| `xata-analytics` | 17, 18 | `xatautils` |

The `postgres` variant uses neutral library and role names. The `minimal`
base option selects a CloudNativePG base image for a build.

## Build with Docker Bake

Use Docker Buildx and a token with read access to the `ClickHouse/pgprivs`
releases. BuildKit mounts the token as a secret. The `ci` group includes
analytics. The default group builds only the two standard variants.

```sh
docker buildx bake --print ci
GITHUB_TOKEN="$(gh auth token)" docker buildx bake --load \
  --set '*.tags=localhost/postgres-images/cnpg-postgres-plus:18-test' cnpg-postgres-plus-18
test/run.sh localhost/postgres-images/cnpg-postgres-plus:18-test 18
```

The server package pins live in `docker-bake.hcl`. To build a previous
minor, set `PG_VERSION_OVERRIDE` to its full PGDG package version and
select a target for the same major.

Set `"sql": false` in the extension manifest for a library without a SQL
extension. Bake checks its shared object instead of a SQL version, and the
CNPG test omits it from the list of privileged extensions.

## Test a local image

Use Bash, Docker and jq. The tests start a server without network access,
run the extension checks and restore a local pgBackRest backup.

```sh
test/run.sh localhost/cnpg-postgres-plus:18.7-test 18
test/run.sh localhost/postgres:18.7-test 18 pgprivs
test/run.sh localhost/xata-analytics:18.7-test 18 xatautils docker/analytics
```

With kind, kubectl and curl, check replication, switchover and replacement of a
published image. Use a separate candidate tag for the same minor. The test
creates a disposable cluster with its own kubeconfig.

```sh
test/cnpg-smoke.sh --old ghcr.io/xataio/postgres-images/cnpg-postgres-plus:18.7 \
  localhost/cnpg-postgres-plus:18.7-test 18
test/cnpg-smoke.sh --old ghcr.io/xataio/postgres-images/xata-analytics:18.7 \
  localhost/xata-analytics:18.7-test 18 xatautils docker/analytics
```

After `make build-local`, use the same build variables to run these tests:

```sh
make test-compat PG_MAJOR=18 IMAGE_TAG=18.7-test
make test-cnpg PG_MAJOR=18 IMAGE_TAG=18.7-test OLD_IMAGE=ghcr.io/xataio/postgres-images/cnpg-postgres-plus:18.7
```

Omit `OLD_IMAGE` to skip image replacement.

## Prerequisites:

```brew install coreutils```

### Add alias to your shell config
```echo 'alias timeout="gtimeout"' >> ~/.zshrc```

```source ~/.zshrc```

## Quick Start

```bash
# Show all available commands
make help

# Build and test locally
make build-and-test

# Just build (no tests)
make build-local

# Just run tests (assumes image is already built)
make test
```

## Common Development Workflows

### Local Development
```bash
# Build locally for testing
make build-local

# Run tests on the built image
make test

# Build and test in one command
make build-and-test

# Check what will be built
make show-info
```

### Testing Changes
```bash
# Build with custom dockerfile
make build-local DOCKERFILE=./custom/Dockerfile

# Build with different base image
make build-local CNPG_BASE=ghcr.io/cloudnative-pg/postgresql:16-minimal-bookworm

# Build with custom registry/image name
make build-local REGISTRY=localhost:5000 IMAGE_NAME=my-postgres
```

### Multi-Architecture Builds
```bash
# Build for multiple architectures (requires buildx)
make build-multiarch

# Build and push to registry
make push-arch

# Build for specific platforms
make build-multiarch PLATFORMS=linux/amd64
```

### CI/CD Simulation
```bash
# Simulate the CI process locally
make ci-build
```

### The `postgres` Image
The `postgres` image has the same content as `cnpg-postgres-plus`, but it
ships the security library as the `pgprivs` package and not as `xatautils`.
The module is `pgprivs.so`, its settings are `pgprivs.*` and its scripts are in
`/etc/pgprivs/extensions`. It is built for PG 17, 18 and 19 from
`docker/custom-postgres`, and the workflow publishes it with the same tags as
the other images, for example `postgres:18.1`.

`SECURITY_LIB` selects the package. The package version is pinned in
`docker/custom-postgres/pgprivs.json`. The build fails if the release has no
package of that version for the PG major.
```bash
make build-and-test PG_MAJOR=18 SECURITY_LIB=pgprivs \
  IMAGE_NAME=xataio/postgres-images/postgres
```

## Available Make Targets

- `help` - Show available targets
- `pull-base` - Pull the base CNPG PostgreSQL image
- `get-pg-version` - Get PostgreSQL version from base image
- `get-base-digest` - Get base image digest
- `build-local` - Build image locally for testing (amd64 only)
- `test` - Run comprehensive tests on the built image
- `build-and-test` - Build locally and run tests
- `setup-buildx` - Setup Docker buildx for multi-platform builds
- `build-multiarch` - Build multi-architecture image (no push)
- `push-arch` - Build and push architecture image
- `check-base-updated` - Check if base image has been updated
- `clean` - Clean up Docker resources
- `show-info` - Show build information
- `ci-build` - CI build process (build, test, and conditionally push)

## Configuration

You can customize the build using environment variables:

```bash
# Custom registry
export REGISTRY=my-registry.com
make build-local

# Custom image name
export IMAGE_NAME=my-org/postgres
make build-local

# Custom base image
export CNPG_BASE=ghcr.io/cloudnative-pg/postgresql:16-minimal-bookworm
make build-local

# Custom platforms for multi-arch builds
export PLATFORMS=linux/amd64,linux/arm64,linux/arm/v7
make build-multiarch
```

## Testing

The test suite verifies:
- Basic PostgreSQL functionality
- All extensions can be created and used
- wal2json logical replication plugin works
- Preloaded extensions (pg_stat_statements, pg_cron, etc.)
- Configuration changes persist across restarts
- Sample data operations work correctly

Tests run automatically with `make test` or `make build-and-test`.

## GitHub Actions Integration

The GitHub Actions workflow now uses the Makefile:
- Push/manual triggers: Always build and test
- Scheduled runs: Only build if base image has changed
- Multi-architecture builds are handled by the Makefile
- All build logic is centralized in the Makefile

## Troubleshooting

### Build Issues
```bash
# Clean up and try again
make clean
make build-local

# Check what's being built
make show-info

# Pull latest base image
make pull-base
```

### Test Failures
```bash
# Run tests with verbose output
make test

# Check test container logs manually
docker logs pg-test
```

### Multi-Architecture Issues
```bash
# Recreate buildx instance
docker buildx rm multiarch
make setup-buildx
```

# Bonus: Local development with act
Install act (https://nektosact.com)

```brew install act```

Run: 
```
act -j build-test-publish \                     
-P ubuntu-latest=catthehacker/ubuntu:act-latest \
--container-architecture linux/amd64
```

# Adding a new extension

This project builds a custom PostgreSQL image using CloudNativePG as a base, with additional extensions declared in `docker/custom-postgres/extensions.json` and automatically tested via the `Makefile`.

## 1. Declare the Extension in `extensions.json`

Open `docker/custom-postgres/extensions.json` and add a new object under `"extensions":`:

```jsonc
{
  "name": "my_extension",
  "package": "postgresql-17-myext",         // OS package name to install
  "description": "Short description here",
  "preload_required": false,                // set true if you must preload
  "test_enabled": true,                     // set false to skip automated tests
  "test_commands": [
    "CREATE EXTENSION IF NOT EXISTS \"my_extension\";",
    "SELECT my_extension_function();"
  ],
  // optional fields:
  "file_check": "/usr/lib/postgresql/17/lib/my_extension.so",
  "postgres_config": {
    "my_setting": "value"
  }
}
```
Terms:
* name: Extension name as used by CREATE EXTENSION.

* package: APT package to install in the Dockerfile. Leave it out for contrib
  extensions (`pgcrypto`, `pg_trgm` and so on). They come with
  `postgresql-<major>` in the CNPG base image.

* preload_required: If true, it will be added to shared_preload_libraries.

* test_enabled: Toggles automated testing of this extension.

* test_commands: Array of SQL commands run against a live container.

* file_check: (Optional) path to verify the .so file.

* postgres_config: (Optional) key/value pairs to ALTER SYSTEM SET.

## 2. Build locally and run all extension tests

```bash
  make build-and-test
```

## 3. Manual builds

You can select which image to build and from which base image (standard or  minimal)

## 4. Run snyk locally for vulnerability checks

You need a snyk account for this. Free is fine

```bash
brew tap snyk/tap      
brew install snyk
snyk auth
```

```bash
  make scan
```

## Keeping packages current (Renovate)

We use [Renovate](https://docs.renovatebot.com/) to keep pinned packages
current. PGDG keeps only about three versions of each package, so old pins
disappear and builds break.

Renovate manages:

- the PGDG apt pins in `docker/*/extensions.<major>.json`. It also updates the
  `version` field that goes with each pin.
- the pgBackRest pin in the Dockerfiles. A PG beta needs a matching pgBackRest
  release, and Renovate does not check this.
- the PostGIS CLI pin in the Dockerfiles.
- the `percona-pg-stat-monitor<major>` pins. They come from the Percona repo
  for the same PG major, not from PGDG, so Renovate looks them up there.
- the `version` of `pg_deltax`, `pg_textsearch`, `xatautils` and `pgprivs`, which are GitHub releases
  and not PGDG packages. Renovate edits only that field. The build checks it
  against `default_version`.

All PGDG updates go in one PR. A build fails on every stale pin, so a PR for
one package cannot pass while another pin is stale.

Run it locally to check the configuration and proposed changes.
Local mode reads only the files that git tracks.
This creates no branches or PRs.

```bash
.github/renovate/local.sh
git diff
```

To open the real PRs, run the `Renovate` workflow from the Actions tab.
It also runs every day.
