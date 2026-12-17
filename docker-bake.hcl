// The default registry is not a real one, so a local build cannot be pushed by
// accident. CI sets REGISTRY.
variable "REGISTRY" {
  default = "localhost/postgres-images"
}

variable "BUILD_ID" {
  default = "dev"
}

variable "REVISION" {
  default = ""
}

// RFC 3339 build time for the created label. Empty means now.
variable "CREATED" {
  default = ""
}

// One PGDG version of postgresql-<major> that replaces the pin of its major,
// for example 18.4-1.pgdg12+1 to build an old minor.
variable "PG_VERSION_OVERRIDE" {
  default = ""
}

base = "debian:bookworm-slim@sha256:e67eeead736ff7bbe258ef088bff683635c561b1fcfefad0806c1df4ab49ce0e"

// PGDG package version of postgresql-<major>.
postgresVersions = {
  "16" = "16.16-1.pgdg12+1"
  "17" = "17.12-1.pgdg12+1"
  "18" = "18.7-1.pgdg12+5"
  "19" = "19.0-2.pgdg12+1"
}

pgbackrestVersion = "2.60.1-1.pgdg12+1"
postgisCliVersion = "3.7.0+dfsg-2.pgdg12+1"

function "pgPackageVersion" {
  params = [major]
  result = index(split(".", PG_VERSION_OVERRIDE), 0) == major ? PG_VERSION_OVERRIDE : lookup(postgresVersions, major, "")
}

function "pgVersion" {
  params = [major]
  result = index(split("-", pgPackageVersion(major)), 0)
}

descriptions = {
  "cnpg-postgres-plus" = "CNPG PostgreSQL with additional extensions"
  "postgres"           = "PostgreSQL with additional extensions"
  "xata-analytics"     = "CNPG PostgreSQL plus with added pg_duckdb"
}

// OCI labels of an image. The same values go in the manifest annotations.
function "ociLabels" {
  params = [image, major]
  result = {
    "org.opencontainers.image.title"       = image
    "org.opencontainers.image.description" = lookup(descriptions, image, "")
    "org.opencontainers.image.version"     = pgVersion(major)
    "org.opencontainers.image.created"     = CREATED != "" ? CREATED : timestamp()
    "org.opencontainers.image.source"      = "https://github.com/xataio/postgres-images"
    "org.opencontainers.image.revision"    = REVISION
    "org.opencontainers.image.licenses"    = "PostgreSQL"
    "org.opencontainers.image.base.name"   = "docker.io/library/${index(split("@", base), 0)}"
    "org.opencontainers.image.base.digest" = index(split("@", base), 1)
  }
}

function "ociAnnotations" {
  params = [image, major]
  result = [for k, v in ociLabels(image, major) : "manifest:${k}=${v}"]
}

group "default" {
  targets = ["cnpg-postgres-plus", "postgres"]
}

// All images that CI builds.
group "ci" {
  targets = ["cnpg-postgres-plus", "postgres", "xata-analytics"]
}

target "_common" {
  dockerfile = "Dockerfile"
  context    = "."
  target     = "standard"
  secret     = ["id=github_token,env=GITHUB_TOKEN"]
}

target "cnpg-postgres-plus" {
  inherits = ["_common"]
  matrix = {
    major = ["16", "17", "18", "19"]
  }
  name = "cnpg-postgres-plus-${major}"
  labels      = ociLabels("cnpg-postgres-plus", major)
  annotations = ociAnnotations("cnpg-postgres-plus", major)
  tags = ["${REGISTRY}/cnpg-postgres-plus:${pgVersion(major)}-${BUILD_ID}"]
  args = {
    BASE                = base
    PG_MAJOR            = major
    PG_VERSION          = pgPackageVersion(major)
    PGBACKREST_VERSION  = pgbackrestVersion
    POSTGIS_CLI_VERSION = postgisCliVersion
    SECURITY_LIB        = "xatautils"
  }
}

target "postgres" {
  inherits = ["_common"]
  matrix = {
    major = ["17", "18", "19"]
  }
  name = "postgres-${major}"
  labels      = ociLabels("postgres", major)
  annotations = ociAnnotations("postgres", major)
  tags = ["${REGISTRY}/postgres:${pgVersion(major)}-${BUILD_ID}"]
  args = {
    BASE                = base
    PG_MAJOR            = major
    PG_VERSION          = pgPackageVersion(major)
    PGBACKREST_VERSION  = pgbackrestVersion
    POSTGIS_CLI_VERSION = postgisCliVersion
    SECURITY_LIB        = "pgprivs"
  }
}

target "xata-analytics" {
  inherits = ["_common"]
  target   = "analytics"
  matrix = {
    major = ["17", "18"]
  }
  name = "xata-analytics-${major}"
  labels      = ociLabels("xata-analytics", major)
  annotations = ociAnnotations("xata-analytics", major)
  tags = ["${REGISTRY}/xata-analytics:${pgVersion(major)}-${BUILD_ID}"]
  args = {
    PG_DUCKDB_PKG       = "ghcr.io/xataio/postgres-images/pg-duckdb-pkg:v1.1.1-duckdbv1.4.3-pg${major}-xata1"
    DUCKDB_EXTENSIONS   = "ghcr.io/xataio/postgres-images/duckdb-extensions:aa489ac8b7b3@sha256:27cfdfb07d277a89a11e3886805b6e65ee1684f151c778ee270c2056173a8dae"
    BASE                = base
    PG_MAJOR            = major
    PG_VERSION          = pgPackageVersion(major)
    PGBACKREST_VERSION  = pgbackrestVersion
    POSTGIS_CLI_VERSION = postgisCliVersion
    MANIFEST_DIR        = "docker/analytics"
    SECURITY_LIB        = "xatautils"
  }
}
