# Dockerfiles/ci.Dockerfile builds the image for the Drone soak and stress pipelines.
# Build it once, then push it to your registry:
#   podman build -f Dockerfiles/ci.Dockerfile -t <reg>/zero-ci:0.17.0 .
#   podman push <reg>/zero-ci:0.17.0
# Tag history: gitea.pi/ng/zero-debian-ci:0.1 (0.16.0); gitea.pi/ng/zero-debian-ci:0.2 (0.17.0)
FROM alpine:3.25@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e

RUN apk add --no-cache \
    bash curl wget git jq ca-certificates tzdata \
    build-base llvm musl-dev libc6-compat \
    librdkafka librdkafka-dev \
    binutils iptables iproute2 \
    cmake make gcc g++ musl-dev elfutils-dev binutils-dev curl-dev

# --- Zig 0.17.0 ---
RUN wget -q https://ziglang.org/download/0.17.0/zig-x86_64-linux-0.17.0.tar.xz \
    && tar -xJf zig-x86_64-linux-0.17.0.tar.xz -C /opt \
    && rm zig-x86_64-linux-0.17.0.tar.xz \
    && ln -s /opt/zig-x86_64-linux-0.17.0/zig /usr/local/bin/zig

# --- kcov (optional; used for the coverage soak test later) ---
RUN wget -q https://github.com/SimonKagstrom/kcov/archive/refs/tags/v41.tar.gz \
    && tar -xzf v41.tar.gz \
    && cd kcov-41 && mkdir build && cd build \
    && cmake .. -DCMAKE_INSTALL_PREFIX=/usr/local && make -j$(nproc) && make install \
    && cd / && rm -rf kcov-41 v41.tar.gz

# --- DuckDB is weak-linked by the framework ---
COPY libs/duckdb-alpine.h /usr/local/lib/duckdb.h
COPY libs/libduckdb-alpine.so /usr/local/lib/libduckdb.so
COPY libs/libduckdb-alpine.so /usr/local/lib/libduckdb.so.1.5

# --- k6 is the long-soak load generator ---
RUN wget -q https://github.com/grafana/k6/releases/download/v0.52.0/k6-v0.52.0-linux-amd64.tar.gz \
    && tar -xzf k6-v0.52.0-linux-amd64.tar.gz \
    && mv k6-v0.52.0-linux-amd64/k6 /usr/local/bin/k6 \
    && rm -rf k6-v0.52.0-linux-amd64 k6-v0.52.0-linux-amd64.tar.gz

ENV ZIG=/usr/local/zig-0.17.0/zig
ENV ZIG_GLOBAL_CACHE_DIR=/drone/src/zig-pkg

WORKDIR /app
COPY soak /app/soak
RUN chmod +x /app/soak/*.sh

CMD ["/bin/bash"]
