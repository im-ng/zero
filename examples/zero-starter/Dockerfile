# syntax=docker/dockerfile:1
# Multi-stage build for zero-starter. Use the same Zig version as build.zig.zon.
FROM ziglang/zig:0.17.0 AS build
WORKDIR /src
COPY . .
# Build a release binary. Forward the feature flags to match the host build.
RUN zig build -Dkafka=true -Dduckdb=true --release=fast

FROM debian:bookworm-slim AS runtime
# Run as a non-root user. UID 10001 is the conventional zero app UID.
RUN groupadd -g 10001 zero && useradd -u 10001 -g 10001 -m zero
WORKDIR /app
COPY --from=build /src/zig-out/bin/starter /app/starter
# The deployment mounts config at runtime. See charts/zero for the env shape.
USER 10001
EXPOSE 8080
ENTRYPOINT ["/app/starter"]
