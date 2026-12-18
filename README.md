# Xata PostgreSQL CNPG Custom Image

Contains custom-built PostgreSQL images for the Xata platform.

The repository is open source and the images are public, but we only offer support for these images as part of the Xata platform. See https://xata.io for details.

## Image builds

| Image | PostgreSQL majors | Security library |
| --- | --- | --- |
| `cnpg-postgres-plus` | 16, 17, 18, 19 | `xatautils` |
| `postgres` | 17, 18, 19 | `pgprivs` |
| `xata-analytics` | 17, 18 | `xatautils` |

The `postgres` variant uses neutral library and role names.

## Build with Docker Bake

Use Docker Buildx and a token with read access to the `ClickHouse/pgprivs`
releases. BuildKit mounts the token as a secret. The `ci` group includes
analytics. The default group builds only the two standard variants.

```sh
docker buildx bake --print ci
GITHUB_TOKEN="$(gh auth token)" make build-local TARGET=cnpg-postgres-plus-18
```

The server package pins live in `docker-bake.hcl`. To build a previous
minor, set `PG_VERSION_OVERRIDE` to its full PGDG package version and
select a target for the same major. If a pinned extension requires a
newer PostgreSQL version, the build fails. Use extension pins compatible
with the requested minor.

Set `"sql": false` in the extension manifest for a library without a SQL
extension. Bake checks its shared object instead of a SQL version, and the
CNPG test omits it from the list of privileged extensions.

The `Makefile` is a thin wrapper: it reads `docker-bake.hcl` for PG_MAJOR,
SECURITY_LIB and MANIFEST_DIR, so a target's pins stay in one place.

## Test a local image

Use Bash, Docker and jq. The tests start a server without network access,
run the extension checks and restore a local pgBackRest backup.

```sh
make test TARGET=cnpg-postgres-plus-18
make test TARGET=postgres-18
make test TARGET=xata-analytics-18
```

With kind, kubectl and curl, check replication, switchover and replacement of a
published image. Use a separate candidate tag for the same minor. The test
creates a disposable cluster with its own kubeconfig.

```sh
make test-cnpg TARGET=cnpg-postgres-plus-18 \
  OLD_IMAGE=ghcr.io/xataio/postgres-images/cnpg-postgres-plus:18.7
make test-cnpg TARGET=xata-analytics-18 \
  OLD_IMAGE=ghcr.io/xataio/postgres-images/xata-analytics:18.7
```

## Releases

`scripts/ci-matrix.sh` expands the Bake targets into native amd64 and arm64
jobs. Pull requests build and test only. A push to main, the Wednesday
rebuild or a manual run on main publishes the tested images with SBOM and
provenance. The publisher checks both platform digests before it creates
the image index. Each release gets an immutable `<minor>-<UTC timestamp>`
tag and updates the minor tag. `latest` follows PostgreSQL 17. Manual
package overrides skip `latest` and version sync.

If a release build fails, the other builds finish, but no release tags
move and version sync does not run. Each build lists its pushed digest in
the job summary. Keep untagged manifests in the registry for **Re-run
failed jobs**. After the digest or version artifacts expire (one day),
use **Re-run all jobs**. A failure in
the later publish step can leave some targets tagged, but blocks sync.

## Extension updates

Edit `docker/<variant>/extensions.<major>.json` for each target. Specify
the Debian package and `package_version`, the SQL `version`, preload
requirements and `test_commands`. Run the local checks above. For the
`postgres` variant, edit `docker/custom-postgres/pgprivs.json` instead of
the xatautils entry.

The analytics image uses the prebuilt pg_duckdb package and a verified
DuckDB extension bundle. Run `scripts/update-duckdb-extensions.sh v1.4.3`
with the matching DuckDB version. After publication, pin the bundle digest
in `docker-bake.hcl` as shown in the workflow summary.

## Keeping packages current (Renovate)

We use [Renovate](https://docs.renovatebot.com/) to keep pinned packages
current. The PGDG archive supplies older server packages.

Renovate manages:

- the PGDG apt pins in `docker/*/extensions.<major>.json`. It also updates the
  `version` field that goes with each pin.
- the Debian base digest, PostgreSQL and pgBackRest pins in `docker-bake.hcl`. A PG beta needs a matching pgBackRest
  release, and Renovate does not check this.
- the PostGIS CLI pin in `docker-bake.hcl`.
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
