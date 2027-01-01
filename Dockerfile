# check=error=true

# renovate: datasource=github-tags depName=acassen/keepalived
ARG KEEPALIVED_VERSION=v2.4.3
# repin: dep=acassen/keepalived url=https://www.keepalived.org/software/keepalived-{version_nov}.tar.gz
ARG KEEPALIVED_SHA256=a0faef8e401c143487b131b526df7541c1e33d9b8814642fa9dfe8bb250a9632

FROM alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e AS builder

SHELL ["/bin/ash", "-eo", "pipefail", "-c"]

RUN apk add --no-cache \
        build-base \
        curl \
        libmnl-dev \
        libnftnl-dev \
        libnl3-dev \
        linux-headers \
        openssl-dev \
        patch \
        pkgconf

ARG KEEPALIVED_VERSION
ARG KEEPALIVED_SHA256

WORKDIR /build/keepalived
COPY patches/ /build/patches/
# --fuzz=0 so a release that moves the patched code fails the build instead of
# applying a hunk somewhere else. --enable-nftables, --disable-bfd and
# --disable-iptables are explicit on purpose: missing nftables headers must fail
# configure, and BFD and iptables must stay off across an automerged version bump.
RUN url="https://www.keepalived.org/software/keepalived-${KEEPALIVED_VERSION#v}.tar.gz" \
    && tarball="${url##*/}" \
    && curl -fsSL --connect-timeout 10 --max-time 120 --retry 7 --retry-max-time 150 --retry-all-errors -o "$tarball" "$url" \
    && echo "${KEEPALIVED_SHA256}  ${tarball}" | sha256sum -c - \
    && tar xzf "$tarball" --strip-components=1 --no-same-owner \
    && rm "$tarball" \
    && for p in /build/patches/*.patch; do \
        patch -p1 --fuzz=0 -i "$p" || exit 1; \
        patch_list="${patch_list:+$patch_list,}${p##*/}"; \
    done \
    && ./configure \
        --prefix=/usr \
        --sysconfdir=/etc \
        --enable-json \
        --enable-nftables \
        --disable-bfd \
        --disable-iptables \
        --disable-systemd \
    && make -j"$(nproc)" \
    && install -D -m 755 bin/keepalived /out/usr/sbin/keepalived \
    && install -D -m 644 COPYING /out/usr/share/licenses/keepalived/COPYING \
    # Syft identifies no source-built keepalived; the release pipeline finds
    # this fragment by its .cdx.json suffix.
    && cat > /out/keepalived.cdx.json <<EOF
{
  "bomFormat": "CycloneDX",
  "specVersion": "1.5",
  "version": 1,
  "components": [
    {
      "bom-ref": "pkg:generic/keepalived@${KEEPALIVED_VERSION#v}",
      "type": "application",
      "name": "keepalived",
      "version": "${KEEPALIVED_VERSION#v}",
      "purl": "pkg:generic/keepalived@${KEEPALIVED_VERSION#v}?download_url=${url}&checksum=sha256:${KEEPALIVED_SHA256}&patch=${patch_list}",
      "cpe": "cpe:2.3:a:keepalived:keepalived:${KEEPALIVED_VERSION#v}:*:*:*:*:*:*:*"
    }
  ]
}
EOF

COPY LICENSE NOTICE /out/usr/share/licenses/docker-keepalived/

FROM alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e AS base

# The `echo` is load-bearing: BuildKit keys a RUN on the args it CONSUMES, so a
# merely-declared PKG_REFRESH would not bust this layer's cache.
ARG PKG_REFRESH=static
RUN echo "OS package refresh: ${PKG_REFRESH}" \
    && apk upgrade --no-cache \
    && apk add --no-cache \
        libcrypto3 \
        libmnl \
        libnftnl \
        libnl3 \
        libssl3 \
        nftables

COPY --from=builder /out/usr/sbin/keepalived /usr/sbin/keepalived
COPY --from=builder /out/keepalived.cdx.json /usr/share/sbom/keepalived.cdx.json
COPY --from=builder /out/usr/share/licenses /usr/share/licenses
# keepalived runs in genhash mode when it is invoked as genhash (argv[0]).
RUN ln -s ../sbin/keepalived /usr/bin/genhash

# Reads a copy of base's package database, so the tools installed here are never
# counted as image packages.
FROM alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e AS apk-licenses
RUN apk add --no-cache bzip2 curl lzip spdx-licenses-text tar xz zstd
COPY --from=base /lib/apk/db/installed /image/lib/apk/db/installed
COPY --from=base /etc/alpine-release /image/etc/alpine-release
COPY --from=base /etc/apk/arch /image/etc/apk/arch
# v1.0.0-dev.67
ADD https://github.com/escarcelle/ci.git#a5dd7cc3463b530a49d46d977bb36f63f9104d6f:licenses /ci/
RUN sh /ci/collect-licenses.sh --apk /image

FROM base AS test
ARG KEEPALIVED_VERSION
ARG KEEPALIVED_SHA256
RUN apk add --no-cache jq
COPY tests/ /tmp/tests/
COPY patches/ /tmp/patches/
# The `:?` guards fail the build if either ARG's wiring ever breaks, so the
# smoke test's exact version and checksum assertions can never be skipped
# in-image.
RUN KEEPALIVED_EXPECTED_VERSION="${KEEPALIVED_VERSION:?}" \
    KEEPALIVED_EXPECTED_SHA256="${KEEPALIVED_SHA256:?}" \
    sh /tmp/tests/smoke.sh \
    && touch /tests-passed

# Final stage, must stay last (the CI gate builds the default target); the
# marker COPY is what forces the test stage to build and pass first.
FROM base AS final
LABEL org.opencontainers.image.licenses="Apache-2.0 AND GPL-2.0-or-later AND GPL-3.0-or-later"
COPY --from=test /tests-passed /tests-passed
COPY --from=apk-licenses /out/usr/share/licenses/ /usr/share/licenses/

# Scoped to children of PID 1 by command line: the parent alone must not read as
# healthy, and genhash (the same executable) must not count as a child.
HEALTHCHECK --interval=30s --timeout=5s --retries=3 --start-period=15s \
    CMD ["pgrep", "-P", "1", "-f", "(^|/)keepalived([[:space:]]|$)"]
ENTRYPOINT ["keepalived", "--dont-fork", "--log-console", "--log-detail"]
