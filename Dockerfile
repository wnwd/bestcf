FROM debian:bookworm-slim

# Pin a cfst release (e.g. v2.3.5). Leave empty to read the pinned version
# from the repo's CFST_VERSION file so local builds match CI.
ARG CFST_VERSION=
# Set automatically by docker buildx (amd64/arm64); empty for plain docker build.
ARG TARGETARCH=

RUN DEBIAN_FRONTEND=noninteractive apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends curl jq ca-certificates tzdata \
 && rm -rf /var/lib/apt/lists/* \
 && useradd --system --no-create-home --uid 10001 bestcf

ENV TZ=Asia/Shanghai

WORKDIR /app

COPY CFST_VERSION /tmp/CFST_VERSION

# Download XIU2/CloudflareSpeedTest for the TARGET architecture:
# buildx passes TARGETARCH (multi-arch CI builds); a plain local build
# falls back to the build machine's uname -m.
RUN set -eux; \
    version="${CFST_VERSION:-$(tr -d '[:space:]' < /tmp/CFST_VERSION)}"; \
    rm -f /tmp/CFST_VERSION; \
    [ -n "$version" ] || { echo "CFST_VERSION is empty" >&2; exit 1; }; \
    arch="${TARGETARCH:-}"; \
    if [ -z "$arch" ]; then \
      case "$(uname -m)" in \
        x86_64)        arch="amd64" ;; \
        aarch64|arm64) arch="arm64" ;; \
        *) echo "unsupported arch: $(uname -m)" >&2; exit 1 ;; \
      esac; \
    fi; \
    case "$arch" in \
      amd64|arm64) asset="$arch" ;; \
      *) echo "unsupported TARGETARCH: $arch" >&2; exit 1 ;; \
    esac; \
    if [ "$version" = "latest" ]; then \
      url="https://github.com/XIU2/CloudflareSpeedTest/releases/latest/download/cfst_linux_${asset}.tar.gz"; \
    else \
      url="https://github.com/XIU2/CloudflareSpeedTest/releases/download/${version}/cfst_linux_${asset}.tar.gz"; \
    fi; \
    curl -fsSL "$url" -o /tmp/cfst.tar.gz; \
    tar -xzf /tmp/cfst.tar.gz -C /app --strip-components=1; \
    rm -f /tmp/cfst.tar.gz; \
    chmod 0755 /app/cfst; \
    chmod -R a+rX /app

COPY run.sh /app/run.sh
RUN chmod 0755 /app/run.sh && bash -n /app/run.sh
# NOTE: targets.conf is deliberately NOT baked into the image — it names the
# real domains. It is supplied at runtime only (bind mount, see compose).

USER bestcf

ENTRYPOINT ["/app/run.sh"]
