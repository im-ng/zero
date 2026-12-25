# syntax=docker/dockerfile:1

# ---- builder stage ----
FROM ubuntu:26.04@sha256:a8417def3fc37c2d8cf513fe69ef871d415a45a27847779fae461c5047710edd AS builder

ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
        ca-certificates curl xz-utils build-essential pkg-config \
        librdkafka-dev libssl-dev \
    && rm -rf /var/lib/apt/lists/*

# Install Zig 0.17.0. This is the only supported toolchain.
ARG ZIG_VERSION=0.17.0
RUN curl -fSL "https://ziglang.org/download/${ZIG_VERSION}/zig-linux-x86_64-${ZIG_VERSION}.tar.xz" \
        -o /tmp/zig.tar.xz \
    && tar -xJf /tmp/zig.tar.xz -C /usr/local \
    && mv /usr/local/zig-linux-x86_64-${ZIG_VERSION} /usr/local/zig \
    && rm /tmp/zig.tar.xz
ENV PATH="/usr/local/zig:${PATH}"

WORKDIR /src
COPY . .
RUN zig build --release=fast

# ---- runtime stage ----
FROM debian:bookworm-slim@sha256:8fc23199a66929a35c183c2592c022cd5a99f07fd512fc0e1b9cee4b7329fe2c AS runtime

RUN apt-get update && apt-get install -y --no-install-recommends \
        ca-certificates librdkafka1 libssl3 \
    && rm -rf /var/lib/apt/lists/* \
    && useradd --create-home --uid 10001 --shell /usr/sbin/nologin zero

WORKDIR /app
COPY --from=builder /src/zig-out/bin/zero /usr/local/bin/zero
COPY --from=builder /src/configs /app/configs
RUN chown -R zero:zero /app

USER zero
EXPOSE 8080
ENV HTTP_PORT=8080
ENTRYPOINT ["/usr/local/bin/zero"]
