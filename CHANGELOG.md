# Changelog

All notable changes are tracked here. The full, linkable detail lives at
[zerofmk.in](https://zerofmk.in). Version follows the framework's `build.zig.zon`.

## [0.5.5-rc2] — release candidate

Targets **Zig 0.17.0**. Second release candidate for the 0.5.5 line. This
release hardens runtime teardown, OAuth key rotation, rate limiting and the
outbox, and makes startup configuration errors fail fast.

- **Context teardown** — `Context.cleanup` now rolls back SQL, releases the
  per-request Postgres, MySQL and SQLite session, frees baggage and the CLI
  parameter map, and is safe to call twice. Cron jobs, all pub/sub backends,
  CLI commands, startup hooks, migrations, auth middleware and the eager OAuth
  refresh all call it. Duplicated manual session cleanup is gone.
- **OAuth/JWKS refresh** — Keys are allocated on the heap allocator and old
  keys are freed on rotation, so they no longer exhaust the bootstrap arena.
  Validators and the refresher both go through the mutex, and validation
  verifies from a copied key so rotation cannot race a request. Refresh uses
  the outbound service client (timeout, retry and circuit breaker apply) and a
  temporary arena; `last_refresh_ok` is atomic and provider state is freed on
  shutdown.
- **HTTP services** — `App.addHttpService` now merges every explicit
  `ServiceOptions` field, including `timeout_ms`, `max_retries`,
  `retry_base_ms` and `rateLimiter`. Previously only auth and the circuit
  breaker were copied from explicit options.
- **Rate limiter** — The Redis mutex is no longer held while the next handler
  runs. The memory map unlocks on every path, including allocation failure. A
  failed `PEXPIRE` deletes the counter key instead of leaving a permanent
  limit, and Redis rejections include `Retry-After`.
- **Outbox and pub/sub retry** — Outbox updates use `CURRENT_TIMESTAMP` on
  SQLite instead of `NOW()` and surface update failures. `publishRetrying`
  rejects `attempts == 0` and uses the corrected `std.Io.sleep` call.
- **Behavior change: fail fast** — Invalid cron schedules, unconfigured
  subscription helpers, failed startup hooks and failed migrations now return
  errors instead of logging and continuing. Subscription helpers return
  `error.PubSubNotConfigured`; migrations return `error.MigrationFailed`.
- **Build, examples and CI** — Homebrew OpenSSL is discovered through `opt`
  symlinks and `HOMEBREW_PREFIX`/`OPENSSL_PREFIX` instead of a Cellar version
  path. The `zero-proto` example imports the `protobuf` module it generates
  against. CI coverage and baseline updates now run on pushes to `main` and
  reference `README.md`; a representative example-build job was added.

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
  artifacts (`gh attestation verify`), with the bundle attached as
  `zero-release.sigstore.json`; manual tag-input dispatch; default
  `GITHUB_TOKEN` (long-lived PAT dropped).
- **Supply-chain hardening** — Docker base and service images pinned by
  digest; Dependabot tracks GitHub Actions and Docker; CodeQL scans the
  workflows; `.github/CODEOWNERS` assigns the maintainer as default owner;
  unused SBOM tools were removed from the CI image Dockerfile.
- **Context safety** — `getPublisher`/`getSubscriber` return
  `error.PubSubNotConfigured` instead of a bare return in a non-void
  function; `getUsername`/`getAuthClaims`/`getAuthKey` share one
  convention (`orelse return null`); `init`/`initCli` share `initHandles`.
- **Breaking: public names are camelCase** — on `Context`, `Param` becomes
  `cliParam`, `Logger` becomes `logger`, `File` becomes `file`, and the `Get…`
  lookups become `getSQL`, `getKVStore`, `getFileStore`, `getPubSub`,
  `getFile`, `getFileFromStore`, `saveFileToStore` and `deleteFileFromStore`.
  On `App`, `SubCommand` becomes `subCommand` and `Metric` becomes `metric`.
  On the pub/sub interface, `Publish`, `PublishWithKey` and `PublishRetrying`
  become `publish`, `publishWithKey` and `publishRetrying`. There are no
  aliases, so update call sites before upgrading.
- **Breaking: pub/sub goes through `ctx.PubSub`** — The handle is always
  present, like `ctx.SQL`. With no backend configured, `publish` and
  `subscribe` return `error.PubSubNotConfigured`. The field is renamed from
  `pubsub` to `PubSub`, so it matches the other handles (`ctx.SQL`, `ctx.KV`,
  `ctx.NoSQL`). Publish with `ctx.PubSub.publish(topic, payload)`. The raw
  per-backend clients `ctx.MQ`, `ctx.KF` and `ctx.NATS` are `null` when that
  backend is not configured.
- **`ctx.SQL` without a database** — `Dialect` gains `none`. When no SQL
  backend is configured, every `ctx.SQL` call returns `error.SQLNotConfigured`
  instead of reading undefined memory. `lastInsertRowID()` and
  `rowsAffected()` cannot return an error, so they panic. An exhaustive
  `switch` on `ctx.SQL.dialect` must now handle `.none`.
- **Teardown and shared transactions** — DuckDB and DuckGres keep transaction
  state on one object that every request shares. Request teardown now rolls
  back only a transaction that the same request opened. Before, the teardown
  of any request could roll back another request's live transaction.
- **`ctx.cliParam` outside a CLI command** — `Context.init` now initializes
  the flag map. Before, the lookup read undefined memory in an HTTP handler.
  It returns `null` there now.
- **`ctx.provider`** — is now set from the container's auth provider. Nothing
  assigned it before.
- **Metrics bind address** — `METRICS_BIND` accepts `all` (default) or
  `localhost`. The default binds all interfaces so Prometheus can scrape the
  pod or service IP. Set `localhost` to keep the listener private to the pod.
  An invalid value fails startup with `error.InvalidMetricsBind`.
- **API freeze gate** — `src/api_freeze_test.zig` pins the public names of
  `Context` and `App`. A rename or a removal fails the build until the list
  is updated on purpose.
- **Example builds** — `zero-gcs` and `zero-supabase` still carried 0.16
  package fingerprints and could not build on Zig 0.17. Fixed.
- **Datasource fixes** — Postgres: comptime `?` → `$1..$n` placeholder
  translation for pgz; Redis pub/sub: keep the full reader/writer wrappers
  alive (the `.interface` copies detached from their `@fieldParentPtr` and
  panicked the first SUBSCRIBE read) and reuse the publish lock on the
  reconnect-heal path.
- **Deployment assets** — release Dockerfile, CI soak image, and the
  `charts/zero` Helm chart.
- **Build wiring** — `build.zig` is now orchestration only. `build_common.zig`
  resolves the dependencies and applies one normalized wiring set to the `zero`
  module and the test, integration, validation and bench modules.
- **Optional SQLite** — `-Dsqlite=false` drops the SQLite module and its native
  driver, like `-Dkafka=false` and `-Dduckdb=false`. It defaults to on; examples
  forward the flag. Configured SQLite dialects and KV stores fail fast with
  `error.FeatureDisabled` when it is off.
- **Fewer dependencies** — `dotenv`, `zig-regexp` and the internal cron
  scheduler are gone. `.env` files are parsed in `src/config.zig`; `${VAR}`
  expansion, multiline quoted values and `export` prefixes are no longer
  supported. Scheduling now uses `im-ng/cronz` through `src/cronAdapter.zig`,
  which keeps `App.addCronJob`, per-job `Context`, retries and elapsed logging.
  cronz does not install signal handlers; zero still owns shutdown. The public
  `zero.dotenv`, `zero.regexp`, `zero.scheduler` and `zero.cronJob` re-exports
  are removed. `zero.tick` now aliases `cronz.DateTime`.
- **Hello SQLite example** — `examples/zero-hello-sqlite` follows the
  quickstart: `/json` stays, and `GET /notes` / `POST /notes` persist to
  `./data/hello.db` across restarts. It uses the default 4-connection SQLite
  pool and automatic WAL/busy timeout instead of manual PRAGMAs.
- **SQLite / startup leaks** — SQLite frees the sentinel path after opening the
  pool, and startup hooks free the per-request SQL session for SQLite and
  MySQL. `zero-sqlite` no longer pins `SQLITE_POOL_SIZE=1` or enables WAL and
  `busy_timeout` by hand.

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
