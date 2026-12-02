# DuckDB extensions for the analytics image, checked against SHA256SUMS.
FROM --platform=$BUILDPLATFORM debian:bookworm-slim AS fetch
ARG TARGETARCH

RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl \
    && rm -rf /var/lib/apt/lists/*

COPY SHA256SUMS /tmp/
WORKDIR /out
RUN set -eu; \
    grep "/linux_${TARGETARCH}/" /tmp/SHA256SUMS > /tmp/sums; \
    test -s /tmp/sums; \
    while read -r _ path; do \
        case "${path##*/}" in \
            motherduck_impl.*) host=ext.motherduck.com ;; \
            *) host=extensions.duckdb.org ;; \
        esac; \
        mkdir -p "${path%/*}"; \
        curl -fsSL --proto '=https' --retry 5 "https://${host}/${path}.gz" | gzip -dc > "${path}"; \
    done < /tmp/sums; \
    sha256sum -c /tmp/sums; \
    find . -type d -exec chmod 0755 {} +; \
    find . -type f -exec chmod 0444 {} +

FROM scratch
COPY --from=fetch /out/ /
