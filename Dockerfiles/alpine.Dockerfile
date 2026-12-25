# Image for the GitHub CI pipeline.
# Bump the Zig version when needed, then publish the image.
# docker build -f Dockerfiles/alpine.Dockerfile -t docker.io/imng/zero-kcov:0.3.7 .
# docker push imng/zero-kcov:0.3.7
FROM alpine:3.25@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e AS builder

LABEL maintainer="im-ng"
LABEL description="Multi-version Zig CI container with kcov coverage support"

WORKDIR /root

# Install base packages to build kcov.
RUN apk add --no-cache \
    git \
    bash \
    wget \
    ca-certificates \
    cmake \
    make \
    gcc \
    g++ \
    musl-dev \
    build-base cmake ninja python3 \
    binutils-dev curl-dev elfutils-dev

# Create the working directories.
RUN mkdir -p /opt/zig-0.15.1 /opt/zig-0.15.2 /opt/zig-0.16.0 /opt/kcov /opt/libduckdb
RUN mkdir -p /opt/zig-0.17.0

# Install Zig 0.17.0.
RUN wget -q https://ziglang.org/download/0.17.0/zig-x86_64-linux-0.17.0.tar.xz \
    && tar -xJf zig-x86_64-linux-0.17.0.tar.xz -C /opt/zig-0.17.0 --strip-components=1 \
    && rm zig-x86_64-linux-0.17.0.tar.xz

# Build kcov from source.
RUN wget -q https://github.com/SimonKagstrom/kcov/archive/refs/tags/v41.tar.gz \
    && tar -xzf v41.tar.gz \
    && cd kcov-41 \
    && pwd \
    && mkdir build \
    && cd build \
    && cmake .. -DCMAKE_INSTALL_PREFIX=/opt/kcov \
    && make -j$(nproc) \
    && make install \
    && cd / && rm -rf kcov-41 v41.tar.gz

RUN wget -q https://install.duckdb.org/v1.5.5/libduckdb-linux-amd64.zip \
    && unzip libduckdb-linux-amd64.zip -d /opt/libduckdb \
    && cd / && rm -rf libduckdb-linux-amd64.zip

FROM alpine:3.25@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e
LABEL maintainer="im-ng"
LABEL description="Multi-version Zig CI container with kcov coverage support"
LABEL version="0.3.7"

# Install dependencies for Zig, zero, and kcov.
RUN apk add --no-cache \
    git \
    bash \
    jq \
    openssh \
    libssh libssh2 libssh2-dev \
    musl-dev libc6-compat \
    ca-certificates \
    librdkafka librdkafka-dev \
    binutils-dev curl-dev elfutils-dev curl

# Create the working directories.
RUN mkdir -p /usr/local/zig-0.17.0 /app /app/libs

COPY --from=builder /opt/kcov* /usr/
COPY --from=builder /opt/zig-0.17.0 /usr/local/zig-0.17.0/

# Copy the Alpine DuckDB library for zero.
COPY /libs/duckdb-alpine.h /usr/local/lib/duckdb.h
COPY /libs/libduckdb-alpine.so /usr/local/lib/libduckdb.so
COPY /libs/libduckdb-alpine.so /usr/local/lib/libduckdb.so.1.5

# Set the Zig environment variables.
ENV ZIG=/usr/local/zig-0.17.0
RUN ln -s /usr/local/zig-0.17.0/zig /usr/local/bin/zig

WORKDIR /app
RUN ls -alth /usr/local/lib/
RUN tree -a

CMD ["/bin/bash"]
