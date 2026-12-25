# Image for the GitHub CI pipeline.
# Bump the Zig version when needed, then publish the image.
# docker build -f Dockerfiles/alpine.Dockerfile -t docker.io/imng/zero-kcov:0.3.6 .
# docker push imng/zero-kcov:0.3.6
FROM alpine:latest AS builder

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
RUN wget -q https://github.com/SimonKagstrom/kcov/archive/refs/heads/master.tar.gz \
    && tar -xzf master.tar.gz \
    && cd kcov-master \
    && pwd \
    && mkdir build \
    && cd build \
    && cmake .. -DCMAKE_INSTALL_PREFIX=/opt/kcov \
    && make -j$(nproc) \
    && make install \
    && cd / && rm -rf kcov-master master.tar.gz

RUN wget -q https://install.duckdb.org/v1.5.5/libduckdb-linux-amd64.zip \
    && unzip libduckdb-linux-amd64.zip -d /opt/libduckdb \
    && cd / && rm -rf libduckdb-linux-amd64.zip

FROM alpine:latest 
LABEL maintainer="im-ng"
LABEL description="Multi-version Zig CI container with kcov coverage support"
LABEL version="0.3.6"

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
    binutils-dev curl-dev elfutils-dev curl \
    nodejs npm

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

# Install the SBOM tools (see .github/workflows/sbom.yml and scripts/gen-sbom.sh).
# cdxgen reads source dependencies from build.zig.zon. cyclonedx-cli merges the
# source and binary CycloneDX fragments. syft scans the compiled binary.
# cyclonedx-cli has no npm package, so install its musl binary.

# Install cdxgen with npm.
RUN npm install -g @cyclonedx/cdxgen

# Install syft with the official script into /usr/local/bin.
RUN curl -sSfL https://raw.githubusercontent.com/anchore/syft/main/install.sh \
    | sh -s -- -b /usr/local/bin \
    && syft version

# Install the cyclonedx-cli musl release asset for Alpine. The asset can be a
# raw binary or a gzip tarball, so detect and handle both formats.
RUN curl -sSfL -o /tmp/cyclonedx-cli \
        https://github.com/CycloneDX/cyclonedx-cli/releases/download/v0.33.1/cyclonedx-linux-musl-x64 \
    && if [ "$(head -c2 /tmp/cyclonedx-cli | od -An -tx1 | tr -d ' ')" = "1f8b" ]; then \
           tar -xzf /tmp/cyclonedx-cli -C /usr/local/bin; \
       else \
           install /tmp/cyclonedx-cli /usr/local/bin/cyclonedx-cli; \
       fi \
    && chmod +x /usr/local/bin/cyclonedx-cli \
    && cyclonedx-cli --version

WORKDIR /app
RUN ls -alth /usr/local/lib/
RUN tree -a

CMD ["/bin/bash"]
