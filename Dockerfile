# syntax=docker/dockerfile:1
#
# Laminar (lmnr) for Cloudron — upstream LITE profile, four supervised processes on cloudron/base.
# Architecture + rationale: AGENTS.md and docs/decisions/. Pin everything by digest; one ARG = the
# single source of the upstream version. CMD, never ENTRYPOINT.
#
# Build shapes (ADR 0003):
#   - app-server (Rust, edition 2024): SOURCE-BUILT on cloudron/base. The prebuilt upstream image is
#     debian:trixie-slim (glibc 2.41) and would NOT have linked on the old 5.x base (glibc 2.39; base 6 has 2.43), so we compile here
#     with cargo default features (NOT `signals` — it needs lmnr-private and won't build in OSS).
#   - frontend (Next.js standalone): MUSL-IN-PLACE. The upstream image is node:26-alpine (musl); we run
#     its standalone tree UNCHANGED, on the official node:26.15.1-alpine musl Node (since 0.4.4), on the glibc base via an isolated musl loader pointed at
#     /opt/musl/lib only. No Prisma here (Laminar uses Drizzle) — the one Langfuse complication we skip.
#     The frontend's only native addon is `sharp` (musl), self-contained in node_modules; musl-in-place
#     keeps it on its native runtime.
#   - clickhouse + quickwit: bundled binaries copied from pinned upstream images, bound to localhost.

ARG LAMINAR_VERSION=0.3.6
# Rust: the version upstream's 0.3.6 app-server/Dockerfile builds on (rust:1.98-slim-trixie).
ARG RUST_VERSION=1.98.0

# ----- pinned upstream sources (digests resolved 2026-09-14; frontend 2026-12-24, quickwit 2026-10-22, nodemusl 2026-12-24) -------------------------------------
FROM ghcr.io/lmnr-ai/frontend:v0.3.6@sha256:4aa7d00f2b95fc7fcca23ad171038c742a256bfbb1343be7e11f09a02acd93e5                            AS frontend
# 25.12 (not 25.3): Laminar's CH migrations need dateTimeToUUIDv7 (absent in 25.3); still pre-26.3, which
# upstream warns breaks the spans_v0 view. 25.12 is the version the upstream CLAUDE.md targets.
FROM docker.io/clickhouse/clickhouse-server:25.12@sha256:8a790dd3468db22b1d4e7b18a176f378ff5ff6053b9c48dd4ea1fa71a24c5ba6              AS clickhouse
FROM docker.io/quickwit/quickwit:v0.9.1@sha256:3e0f079eb57dd5563f36a457e9a7a2963ff882316d6c77e3180ac3c59767a68f                        AS quickwit
# Node 26.15.1 for the frontend (it fixes CVE-2026-143945, which 26.15.0 and upstream's frontend image have). Node
# publishes no signed musl tarball, so it comes from the official musl image. Pinned by image-index digest, resolved 2026-12-24.
FROM docker.io/library/node:26.15.1-alpine@sha256:5f34ae846dc28d3666d2929d94301a3cf79ca946c36f467525ee869dfb171e33                       AS nodemusl

# =================================================================================================
# app-server builder — compile the Rust binary on cloudron/base so it links the base's glibc 2.43.
# =================================================================================================
FROM docker.io/cloudron/base:6.0.3@sha256:ea744c8ea9444a4a04a5e73de8e9dff6e40c69f6c7d1992147e7674710d00979 AS app-server-builder
ARG LAMINAR_VERSION
ARG RUST_VERSION
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
      build-essential pkg-config libssl-dev protobuf-compiler libfontconfig1-dev libclang-dev \
      git curl ca-certificates \
    && rm -rf /var/lib/apt/lists/*
# Rust via rustup (the base ships no Rust). Pin the toolchain to the upstream version.
ENV RUSTUP_HOME=/opt/rust/rustup CARGO_HOME=/opt/rust/cargo PATH=/opt/rust/cargo/bin:$PATH
RUN curl -fsSL https://sh.rustup.rs | sh -s -- -y --no-modify-path --default-toolchain ${RUST_VERSION} --profile minimal
# Pinned source at the release tag.
RUN git clone --depth 1 --branch v${LAMINAR_VERSION} https://github.com/lmnr-ai/lmnr.git /src
WORKDIR /src/app-server
# Release build, cargo default features. Cache the registry/git/target across rebuilds (BuildKit).
RUN --mount=type=cache,id=laminar-cargo-registry,target=/opt/rust/cargo/registry \
    --mount=type=cache,id=laminar-cargo-git,target=/opt/rust/cargo/git \
    --mount=type=cache,target=/src/app-server/target \
    cargo build --release --all \
 && mkdir -p /out \
 && cp target/release/app-server /out/app-server \
 && cp -a data /out/data
# Gate: the freshly built binary resolves on the base.
RUN ldd /out/app-server | grep -qi 'not found' && { echo 'FATAL: app-server unresolved libs'; exit 1; } || true

# =================================================================================================
# Final image
# =================================================================================================
FROM docker.io/cloudron/base:6.0.3@sha256:ea744c8ea9444a4a04a5e73de8e9dff6e40c69f6c7d1992147e7674710d00979
ARG LAMINAR_VERSION
ENV LAMINAR_VERSION=${LAMINAR_VERSION}

# Runtime libs for the bundled glibc binaries (app-server: reqwest native-tls -> libssl3; fontconfig for
# the name/avatar generator. quickwit/clickhouse link libssl3 too). base already ships curl + ca-certificates.
RUN apt-get update && apt-get install -y --no-install-recommends \
      libssl3 libfontconfig1 \
    && rm -rf /var/lib/apt/lists/*

# -------------------------------------------------------------------------------------------------
# 1. Isolated musl userland for the frontend. node-musl is the ONLY musl binary in the image; its ELF
#    interpreter is /lib/ld-musl-x86_64.so.1 and the musl loader searches ONLY /opt/musl/lib, so the musl
#    and glibc worlds never collide. The node binary and its loader and C++ runtime all come from ONE image, the
#    pinned official node:26.15.1-alpine (stage nodemusl), so they match each other.
# -------------------------------------------------------------------------------------------------
COPY --from=nodemusl /lib/ld-musl-x86_64.so.1 /lib/ld-musl-x86_64.so.1
RUN mkdir -p /opt/musl/lib
COPY --from=nodemusl /usr/lib/libstdc++.so.6 /opt/musl/lib/libstdc++.so.6
COPY --from=nodemusl /usr/lib/libgcc_s.so.1  /opt/musl/lib/libgcc_s.so.1
# libatomic: node 26 needs it (0.2.5 did not); found by the node-musl build gate.
COPY --from=nodemusl /usr/lib/libatomic.so.1 /opt/musl/lib/libatomic.so.1
RUN printf '/opt/musl/lib\n' > /etc/ld-musl-x86_64.path
COPY --from=nodemusl /usr/local/bin/node /usr/local/bin/node-musl

# -------------------------------------------------------------------------------------------------
# 2. The frontend standalone tree (server.js + .next + public + node_modules incl. the musl `sharp` +
#    lib/db/migrations + lib/clickhouse/migrations). Keep the upstream /app layout so the on-boot
#    migrators resolve their cwd-relative folders. Redirect Next's writable .next/cache to ephemeral
#    /run (the rootfs is read-only at runtime).
# -------------------------------------------------------------------------------------------------
COPY --from=frontend /app /app/code/frontend
RUN rm -rf /app/code/frontend/.next/cache \
 && ln -sfn /run/laminar/frontend-cache /app/code/frontend/.next/cache

# -------------------------------------------------------------------------------------------------
# 3. The app-server binary + its runtime data/ dir (adjectives/nouns/logo — cwd-relative ./data).
# -------------------------------------------------------------------------------------------------
COPY --from=app-server-builder /out/app-server /app/code/app-server/app-server
COPY --from=app-server-builder /out/data       /app/code/app-server/data

# Quickwit index configs: upstream's frontend image has shipped lib/quickwit/indexes itself since 0.3.1
# (PR #2537), so the COPY the package carried for 0.2.x and 0.3.0 is gone. The build gate in section 5
# fails the build if a future upstream image loses them (spans_v2 would then never exist: no search).

# -------------------------------------------------------------------------------------------------
# 4. Bundled ClickHouse (one multicall binary + its /etc tree) and Quickwit (single binary + config).
#    Strip the upstream config that binds 0.0.0.0/:: — we bind localhost (config.d/cloudron.xml).
# -------------------------------------------------------------------------------------------------
COPY --from=clickhouse /usr/bin/clickhouse    /usr/bin/clickhouse
COPY --from=clickhouse /etc/clickhouse-server /etc/clickhouse-server
RUN rm -f /etc/clickhouse-server/config.d/docker_related_config.xml \
 && ln -sf /usr/bin/clickhouse /usr/bin/clickhouse-server \
 && ln -sf /usr/bin/clickhouse /usr/bin/clickhouse-client \
 && ln -sf /usr/bin/clickhouse /usr/bin/clickhouse-local
COPY conf/clickhouse/config.d/cloudron.xml      /etc/clickhouse-server/config.d/cloudron.xml
COPY conf/clickhouse/users.d/cloudron-user.xml  /etc/clickhouse-server/users.d/cloudron-user.xml
COPY conf/clickhouse/users.d/lmnr-profiles.xml  /etc/clickhouse-server/users.d/lmnr-profiles.xml
COPY conf/clickhouse/backups.xml                /etc/clickhouse-server/backups.xml
# Empty name dictionaries the query views need once upstream drops its PostgreSQL-backed ones (0.3.5); the file
# name matches ClickHouse's default dictionaries_config pattern. Reasons in the file; test/smoke.sh guards it.
COPY conf/clickhouse/cloudron_entity_dictionary.xml /etc/clickhouse-server/cloudron_entity_dictionary.xml

# Quickwit: entrypoint is a bare `quickwit` on PATH -> /usr/local/bin/quickwit. QW_CONFIG points at the
# bundled default config (data dir + localhost bind are forced via env in start.sh). [VERIFY path on build]
COPY --from=quickwit /usr/local/bin/quickwit /usr/bin/quickwit
COPY --from=quickwit /quickwit/config        /quickwit/config

# -------------------------------------------------------------------------------------------------
# 5. Build gates — prove the assembled shape before shipping (deeper proofs run in the runtime smoke).
# -------------------------------------------------------------------------------------------------
RUN echo "== gate: musl node ==" && test "$(/usr/local/bin/node-musl --version)" = "v26.15.1" \
 && echo "node-musl v26.15.1" \
 && echo "== gate: sharp loads under musl node ==" && cd /app/code/frontend && /usr/local/bin/node-musl -e "require('sharp'); console.log('sharp ok')"
# app-server has no no-op flag (any invocation boots the full server, which needs CLICKHOUSE_URL/ENVIRONMENT/
# DATABASE_URL), so the BUILD gate is linkage-only; that it actually runs is proven in the runtime smoke.
RUN echo "== gate: app-server (linkage) ==" \
 && ldd /app/code/app-server/app-server 2>&1 | grep -qi 'not found' && { echo 'FATAL: app-server unresolved libs'; exit 1; } || echo 'app-server: ldd clean'
RUN echo "== gate: clickhouse ==" && /usr/bin/clickhouse --version \
 && { ldd /usr/bin/clickhouse 2>&1 | grep -qi 'not found' && { echo 'clickhouse unresolved libs'; exit 1; } || true; }
RUN echo "== gate: quickwit index definitions ==" \
 && for f in spans_v2 events signal_events; do test -s /app/code/frontend/lib/quickwit/indexes/$f.yaml || { echo "FATAL: $f.yaml missing from the upstream frontend image"; exit 1; }; done
RUN echo "== gate: quickwit ==" && /usr/bin/quickwit --version \
 && { ldd /usr/bin/quickwit 2>&1 | grep -qi 'not found' && { echo 'quickwit unresolved libs'; exit 1; } || true; }

# -------------------------------------------------------------------------------------------------
# 6. Packaging runtime: configs + supervisor + entrypoint.
# -------------------------------------------------------------------------------------------------
ENV NODE_ENV=production NEXT_TELEMETRY_DISABLED=1 LAMINAR_TELEMETRY_DISABLED=true
COPY conf/             /app/code/conf/
COPY supervisor/       /etc/supervisor/
COPY start.sh          /app/code/start.sh
RUN chmod 0755 /app/code/start.sh /app/code/conf/*.sh
# Upstream's SQL functions, from its own migration text: run-frontend.sh puts missing ones back at each start, because ClickHouse
# keeps functions outside the database our backup dumps (0.4.4). A new, changed or dropped function upstream fails this gate.
RUN cd /app/code/frontend/lib/clickhouse/migrations \
 && test "$(grep -liE '(CREATE|DROP)[A-Z ]* FUNCTION' *.sql)" = "66_pii_dual_storage.sql" \
 && awk '/^CREATE FUNCTION IF NOT EXISTS /{on=1} on{print} on&&/^\);$/{on=0; print ""}' 66_pii_dual_storage.sql > /app/code/conf/clickhouse-functions.sql \
 && test "$(grep -oE '^CREATE FUNCTION IF NOT EXISTS [a-z_]+' /app/code/conf/clickhouse-functions.sql | awk '{print $6}' | sort | tr '\n' ' ')" = "apply_pii_masks pii_json_scalar pii_str_op trace_visible " \
 && test "$(grep -c '^);$' /app/code/conf/clickhouse-functions.sql)" = 4 \
 && ! grep -qE 'VIEW|TABLE' /app/code/conf/clickhouse-functions.sql \
 && chmod 0644 /app/code/conf/clickhouse-functions.sql

LABEL org.opencontainers.image.title="Laminar for Cloudron" \
      org.opencontainers.image.description="Open-source Laminar (LLM/agent observability) packaged for Cloudron" \
      org.opencontainers.image.source="https://github.com/OrcVole/laminar-cloudron" \
      org.opencontainers.image.licenses="Apache-2.0" \
      org.opencontainers.image.version="0.4.4"

CMD [ "/app/code/start.sh" ]
