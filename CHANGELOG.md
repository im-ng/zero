# Changelog

All notable changes are tracked here. The full, linkable detail lives at
[zerofmk.in](https://zerofmk.in). Version follows the framework's `build.zig.zon`.

## [0.5.5-rc1] — release candidate

Targets **Zig 0.17.0**. Built from the hardened release pipeline: pinned to
`-Dtarget=<target> -Dcpu=baseline`, and the shipped `zero` binary is the
migrator CLI alone — it links libc only, so it runs on any x86_64/aarch64
CPU (the v0.5.4 binaries crashed with SIGILL on CPUs without AVX-512).

- **Portable release binary** — `-Dtarget`/`-Dcpu=baseline` in the release
  build; `zero` gets its own root module (`src/cli_main.zig`) with no
  framework graph: no OpenSSL, no librdkafka, no vendored datasources.
- **Release pipeline** — least-privilege workflow permissions; every action
  pinned to a commit SHA and the zero-kcov images to digests; OpenSSF
  Scorecard workflow + README badge; Sigstore attestations on the release
  artifacts (`gh attestation verify`); manual tag-input dispatch; default
  `GITHUB_TOKEN` (long-lived PAT dropped).
- **Context safety** — `getPublisher`/`getSubscriber` return
  `error.PubSubNotConfigured` instead of a bare return in a non-void
  function; `getUsername`/`getAuthClaims`/`getAuthKey` share one
  convention (`orelse return null`); `init`/`initCli` share `initHandles`.
- **Datasource fixes** — Postgres: comptime `?` → `$1..$n` placeholder
  translation for pgz; Redis pub/sub: keep the full reader/writer wrappers
  alive (the `.interface` copies detached from their `@fieldParentPtr` and
  panicked the first SUBSCRIBE read) and reuse the publish lock on the
  reconnect-heal path.
- **Deployment assets** — release Dockerfile, CI soak image, and the
  `charts/zero` Helm chart.

## [0.5.4] — current main

Requires **Zig 0.17.0+** (hard cut; does not build on 0.16.x). 

Full detail in [RELEASE_NOTES_0.5.4](https://zerofmk.in/release-notes.html).

- **Zig 0.17 hard cut** — deps wired to 0.17-ready forks (httpz, protobuf,
  opentelemetry, regexp, sqlite, zbench); `std.Build` port (`@Tuple`,
  `@typeInfo` field arrays, `addPassthruArgs`).
- **Breaking** — min Zig 0.17.0; dependency forks changed; example `build.zig`
  must port `b.args` → `addPassthruArgs()`; vault overrides config removed;
  `SERVICE_<NAME>_TIMEOUT_MS` now enforced; API keys compared strictly; bad
  default SQL/pub-sub registration stops startup.
- **Security/audit remediation** — auth session UAF, rate-limiter `Retry-After`
  math, safe Basic-auth decode, MySQL escaping + injection test, constant-time
  API keys, SigV4 vectors, GraphQL literal rejection, pub/sub arena leak,
  ordered teardown + thread joins, context cleanup rollback, cronz
  schedule-parse hardening, signal-safe shutdown, macOS test port.
- **OTel stable** — enabled by OTLP endpoint, not a flag; cardinality cap
  honors an explicit `0` and uses a lock-light request-path fast path.
- **Outbound resilience** — retry 429/5xx honoring `Retry-After`; enforced
  whole-request deadline; Kafka TLS on by default; Redis `rdz.reconnect()` +
  health-probe rebuild; partition-key publishing via `PublishWithKey`.
- **Architecture** — additive named SQL/pub-sub, transactional outbox
  (`addOutbox`), fail-fast startup, `healthProbe`, AutoCRUD dialect dispatch.
- **SQLite pool + WAL** — pooled connections with `SQLITE_POOL_SIZE` (default
  4, max 64), WAL and `busy_timeout` per connection; no request fails on
  exhaustion.
- **Lifecycle** — health-refresher thread joined before container teardown;
  last health snapshot freed; `lockUncancelable` on mutex paths.
- **SBOM** — CycloneDX derived from `build.zig.zon` with `awk`/`jq`; no
  `cdxgen`/`syft` merge; fails on empty output.
- **CI/docs** — fmt + validation + helm gates, Dockerized quick start, and
  new `zero-starter`, `zero-vault-pg`, `zero-gcs`, `zero-rate-limit`, and
  `zero-supabase` examples.

## [0.5.3]

- Data source additions and coding updates (Postgres + SQLite + pub/sub backends).

## [0.5.2]

- Experimental additions; soak + chaos test coverage across 12 services.

## [0.5.0]

- Bump to Zig 0.16 support. Note: the 0.0.3 → 0.5.0 jump was
  toolchain-driven, not a year of features — the 0.5.x line tracks the
  framework maturing against a moving Zig, not feature volume.

## [0.0.3] — stable-0.15.2 branch

- Last release targeting Zig 0.15.2.
