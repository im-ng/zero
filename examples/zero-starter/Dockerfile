# syntax=docker/dockerfile:1
# Multi-stage build for zero-starter. Use the same Zig version as build.zig.zon.
FROM debian:bookworm-slim@sha256:8fc23199a66929a35c183c2592c022cd5a99f07fd512fc0e1b9cee4b7329fe2c AS build
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
        ca-certificates curl xz-utils build-essential pkg-config \
        librdkafka-dev libssl-dev \
    && rm -rf /var/lib/apt/lists/*

# Download Zig directly: there is no pinned official Zig image, and the old
# ziglang/zig:0.17.0 tag no longer exists on Docker Hub.
ARG ZIG_VERSION=0.17.0
ARG ZIG_SHA256=1cbe9df9f27e6b78d14ccbca43b6703a404ef79ef1c463de901d7f088d4e2026
RUN curl -fsSL "https://ziglang.org/download/${ZIG_VERSION}/zig-x86_64-linux-${ZIG_VERSION}.tar.xz" \
        -o /tmp/zig.tar.xz \
    && echo "${ZIG_SHA256}  /tmp/zig.tar.xz" | sha256sum -c - \
    && tar -xJf /tmp/zig.tar.xz -C /usr/local \
    && mv "/usr/local/zig-x86_64-linux-${ZIG_VERSION}" /usr/local/zig \
    && ln -s /usr/local/zig/zig /usr/local/bin/zig \
    && rm /tmp/zig.tar.xz

WORKDIR /src
COPY . .
# Build a release binary. Forward the feature flags to match the host build.
RUN zig build -Dkafka=true -Dduckdb=true --release=fast

FROM debian:bookworm-slim@sha256:8fc23199a66929a35c183c2592c022cd5a99f07fd512fc0e1b9cee4b7329fe2c AS runtime
# Run as a non-root user. UID 10001 is the conventional zero app UID.
RUN groupadd -g 10001 zero && useradd -u 10001 -g 10001 -m zero
WORKDIR /app
COPY --from=build /src/zig-out/bin/starter /app/starter
# The deployment mounts config at runtime. See charts/zero for the env shape.
USER 10001
EXPOSE 8080
ENTRYPOINT ["/app/starter"]
