# AGENTS.md

## NEVER commit (hard rule)

Agents must **never** run `git commit`, `git push`, `git tag`, `git merge`,
`git rebase`, or any command that writes to the repository's history or
remotes. This includes amend, force variants, and tag creation.

- Prepare all changes in the working tree only.
- When the work is ready, provide the `git add` file list and a suggested
  commit message. The maintainer runs it.
- If the maintainer asks you to commit, restate this rule and wait for an
  explicit, per-instance override in that message (e.g. "commit this time").

## Communication style

When presenting changes, summaries, or any explanation to the user, follow `writing-style-guide.md`.

- Simplify the language, not the technical idea.
- Use short, active, spoken-style sentences.
- Show the concrete case before the general rule.
- No marketing, hype, filler, or unnecessary summaries.

## Coding style (guides/coding-style-guide.md is authoritative)

Every change to `src/**/*.zig` and `examples/**/*.zig` MUST comply with `guides/coding-style-guide.md`
(adapted TigerBeetle TIGER_STYLE). Do not wait to be reminded — apply it on
write. The hard rules that get missed most often:

- **`zig fmt` must pass.** Run `zig fmt --check <files>` (or `zig fmt <files>`)
  before reporting done. This enforces 4-space indent, 100-column limit, and
  `snake_case`.
- **Braces on every `if`/`for`.** The ONLY exception is a bare
  `if (c) return/continue/break;` (a bare `return error.X` counts). A body that
  is any other statement — `try …`, `_ = …`, `free(…)`, `b.before() catch return …` —
  MUST have braces. Braceless single-statement `for` and nested `for … if …`
  also need braces.
- **No silent `catch {}` / `catch unreachable`** on request or error paths. A
  genuinely infallible site (exact-size `bufPrint`, comptime parse) may keep
  `catch unreachable` but must say why in a comment. Best-effort sites
  (`std.Thread.yield() catch {}`, response writes at error time) are OK.
- **Comments explain _why_, as full sentences.** Show your workings.
- **Handle every error.** Never swallow a failure.
- **Cap every unbounded collection** and assert pre/postconditions; fail fast.

### Verify before reporting done

After editing source, run from the repo root:

```bash
# 1) formatting (fail if not clean)
zig fmt --check src/datasource/*.zig src/bench/main.zig examples/zero-nosql/src/main.zig
# 2) brace audit — flags braceless if/for with non-return bodies
grep -rnE "^\s*(for|if) ?\([^)]*\) [^{]*[;]$" src examples \
  | grep -vE "return|continue|break" || echo "style: braces OK"
# 3) no silent catches on request paths
grep -rnE "catch \{\}" src examples || true
```

Fix anything the audit surfaces in the files you touched. `zig build test` and
the affected example (`zig build` inside `examples/<name>`) must still pass.

- Outbound websocket client: `examples/zero-ws-client` must `zig build` (it
  depends on `zero.WebSocketClient` / `app.connectWebSocket`). `wss` TLS is opened
  with `ca_bundle = null`, so server-cert verification is skipped — supply a CA
  bundle for hosts that require it.

## Toolchain

- **Zig 0.17.0** minimum, pinned in `build.zig.zon`
- Requires `librdkafka-dev` (`apt install librdkafka-dev` / `brew install librdkafka`)
- On macOS, `build.zig` resolves the Homebrew librdkafka prefix at configure time and falls back to `pkg-config`; CI and release target Linux x86_64 + aarch64 only
- **Always `rm -rf .zig-cache zig-out zig-pkg/` before switching Zig versions** — stale cache causes build failures and runtime corruption
- This environment builds and tests with **Zig 0.17.0** (`/usr/local/zig-x86_64-linux-0.17.0/zig`); the deps vendored in `zig-pkg/` compile under it.

## Commands

```bash
zig build test              # unit tests (52)
zig build test-integration  # SQLite :memory: + Postgres + fakeserver integration tests (175)
zig build test-validation   # Context memory-release + timestampz invalid-free (3)
zig build -Dcoverage test   # kcov coverage report -> zig-out/kcov/
zig build bench             # build the HTTP load/benchmark harness
./zig-out/bin/bench         # run the harness (see BENCHMARK.md)
zig build --release=fast    # release build
make clean                  # remove .zig-cache, zig-out, and all example build artifacts
```

## Testing

- Test runner: `src/tests.zig` — imports all test-bearing modules via `comptime { _ = module; }` references
- Test layout: sources above 500 lines (`app.zig`, `container.zig`, `context.zig`, `logger.zig`, `service/client.zig`) keep their `pub`-reachable tests in a sibling `<file>_test.zig`, registered in `src/tests.zig`; tests that need file-private helpers stay inline (do NOT widen private helpers `pub` to enable a move)
- `build.zig` creates a separate test module from the main one; test root is `src/tests.zig`
- Unit tests (170 incl. split files) live as inline `test` blocks plus `*_test.zig` files compiled into a separate test binary rooted at `src/tests.zig`.
- `std.testing.expectError` needs an error union type (`error.Foo!void`), not a bare error set — wrap with `@as(ErrorSet, error.Foo)` or assign to a typed variable first
- `std.posix.setenv`/`unsetenv` don't exist in Zig 0.15.2 — test with existing vars like `PATH` or unset keys
- Zig 0.15.2 uses `.@"enum".fields` not `.Enum.fields` for `@typeInfo` enum field access
- `utils.combine`/`toString`/`toStringFromInt` allocate 256-byte buffers via `bufPrint` and return subslices — intentionally don't free; use `std.heap.page_allocator` in their tests
- `process.setValue`, `host.setValue`, `validateBasicAuth`, `validateAPIKeyAuth` allocate via `dupe`/allocator and don't return owned memory — test with `std.testing.allocator` and accept leak warnings
- `utils.timestampz`/`sqlTimestampz`/`DTtimestampz` return **caller-owned** buffers from `std.fmt.allocPrint` — the caller must `allocator.free` them. A prior `bufPrint` version returned a stack-subslice that caused an invalid free; fixed and covered by `test-validation`.

### Test layers

- `zig build test` — unit tests (52)
- `zig build test-integration` — `SQLite :memory:` + Postgres + fakeserver-backed backends, 175 tests (`src/tests_integration.zig`)
- `zig build test-validation` — Context request/cron/pubsub release + `timestampz` invalid-free fix, 3 tests (`src/tests_validation.zig`, `src/validation/memory_test.zig`)
- `zig build -Dcoverage test` — kcov over `src/` → `zig-out/kcov/` (HTML); measured **88.92%**. Requires the unit test step to build with `.use_llvm = true` (set in `build.zig`): Zig 0.16 Debug emits DWARFv5 multi-CU debug info and kcov silently drops every compilation unit after the first (kcov issue #496), which makes the report come out empty ("0 project files") without it. Local kcov also fails attribution even with the fix (Debian kcov + musl/glibc mismatch inside the repo cache) — run coverage through the CI image: `docker run --rm --security-opt seccomp=unconfined -v "$PWD":/w -w /w imng/zero-kcov:0.3.4 zig build -Dcoverage test` (fresh `--cache-dir` to avoid the host's glibc-linked binary breaking kcov's traced run).
- New fakeserver-backed integration tests: `src/pubsub/sqs_test.zig`, `src/pubsub/gcppubsub_test.zig` (AWS SQS + GCP Pub/Sub), `src/filestore/gcs_test.zig` (GCS) — all registered in `src/tests_integration.zig`.

### HTTP load / benchmark harness

- `zig build bench` builds `./zig-out/bin/bench`; it starts the real `zero.App` and drives a concurrency ramp, reporting throughput, latency percentiles (fixed-bucket histogram, bounded memory), error count, and per-level RSS (`readRss()` samples `/proc/self/status` VmRSS — 0.0 off-Linux). A `dRss` that keeps climbing (or `peak RSS` that never plateaus) is the leak signal.
- Uses the `zul` HTTP client; each worker times requests with `clock_gettime(CLOCK_MONOTONIC)` (no `std.time.nanoTimestamp` in 0.16.0).
- The framework's liveness endpoint is **`/.well-known/health`** (not `/health`) — hitting `/health` returns 404 by design.
- Full usage, flags, and sample results in `BENCHMARK.md`.
- Flags: `--path=<url>` (default `/.well-known/health`, single scenario), `--suite` / `--target=all` (runs every category below), `--target=<csv>` (subset of `health,http,sql,nosql,timeseries,search,proto,graphql,filestore`, comma-separated), `--host=<host>` `--port=<port>` (benchmark an external zero server instead of booting the embedded app), `--vusers=<N>` (ramp `1,N/4,N/2,N`), `--duration=<s>` per level, `--levels=1,25,100`, `--json` (writes `zig-out/bench/report.json` with per-scenario `{name, peak_rss_mib, drss_kib, leak}`), `--debug-alloc` (runs the server on a `DebugAllocator` and reports leaks at exit — deep but noisy, flags all unfreed startup state too), `--server` (serves the same routes, listens on `HTTP_PORT` default 8080, blocks until Ctrl-C so an external load generator like k6 can drive them).
- The `--suite` (or `--target=all`) drives the `zero-basic` workload at clean paths (registered in `src/bench/main.zig`), grouped by category: `health` (`/.well-known/health`, default JSON + `health-json`/`health-html` content-negotiation variants), `http` (`/`, `/text`, `/json`, `/keys`, `/db`), `sql` (`/duckdb/query` in-memory read path), `proto` (`GET /proto` + `POST /proto` inline `TestMsg` `bindProto`+encode round-trip), `graphql` (`GET /graphql?query=…` + `POST /graphql` pure `Query` resolver), `filestore` (`GET /filestore?key=bench-seed` + `POST /filestore` local `FileStore` save→get→delete; each request uses a unique key so concurrent workers don't race). Gated categories `nosql`/`timeseries`/`search` run only when their backend env var is set.
- The POST `/proto` handler uses an inline `TestMsg{ value: []const u8 }` with `protobuf` field descriptors (`pub usingnamespace protobuf;` + `pub const NAME`/`fd`/encode/decode) — no generated proto. The seed file `./data/bench/bench-seed` is written at startup so `filestore-get` has data.
- The `/.well-known/health` endpoint does content negotiation: `Accept: text/html` → HTML status page (`content_type = .HTML`), otherwise JSON (default, backward compatible). The handler set lives in `src/bench/main.zig` (`indexHandler`, `textHandler`, `jsonHandler`, `keysHandler`, `dbHandler`, `protoGetHandler`, `protoPostHandler`, `filestoreGetHandler`, `filestorePostHandler`, `Query`/resolver).
- CI regression: `.github/workflows/ci.yml` has a `bench_regression` job (Linux `imng/zero-kcov:0.3` container, offline) that runs `./zig-out/bin/bench --suite --json --duration=2 --levels=1,25,100` and diffs `zig-out/bench/report.json` against the committed `bench/baseline.json` (14 scenarios); it fails if any scenario's `peak_rss_mib` grew >15% relative AND >8 MiB absolute, or if `leak:true` appears. On merge to `main` it refreshes `bench/baseline.json` (mirrors the coverage step via `GH_TOKEN`).
- **k6 local baseline**: `bench/k6/baseline.js` is a k6 script that drives the same endpoints (health / health-json / health-html / index / text / json / keys / db / proto-get / graphql-get / filestore-get / proto / graphql / filestore) for a formatted, exportable report (console table + `bench/k6/report.json` + `bench/k6/report.html`). Run the server locally with `./zig-out/bin/bench --server` (listens on `HTTP_PORT`, default 8080, blocks until Ctrl-C), then `k6 run bench/k6/baseline.js` (tune via `BASE_URL`/`VUS`/`DURATION`). The k6 script is the nicer-format local counterpart to the Zig harness; CI still uses the Zig binary for RSS/leak regression.

### Outbound service-client auth + circuit breaker

`app.addHttpService(name, url, opts)` registers a `zero.Client` (`src/service/client.zig`)
that auto-attaches outbound auth to every `get/post/put/delete` and guards the
downstream with a circuit breaker.

- `opts: zero.client.ServiceOptions { auth, circuitBreaker }` — explicit values
  **override** `SERVICE_<NAME>_*` env defaults resolved by `zero.client.fromEnv`
  (service name uppercased, non-alphanumeric → `_`).
- Auth modes mirror the inbound ones: `Basic` → `Authorization: Basic <base64(user:pass)>`,
  `ApiKey` → `x-api-key: <key>`, `OAuth` → `Authorization: Bearer <jwt>`
  (client_credentials grant; token cached + refreshed before expiry via
  `src/service/outbound_auth.zig`).
- Circuit breaker (`src/service/circuit_breaker.zig`): `closed → open → half_open`,
  configurable `failure_threshold` (5), `cooldown_ms` (30000), `half_open_trials` (1);
  `error.CircuitOpen`/`ClientError.CircuitOpen` returned while open.
- Env keys: `SERVICE_<NAME>_AUTH_MODE` (`Basic`/`ApiKey`/`OAuth`),
  `_API_KEY`, `_BASIC_USER`/`_BASIC_PASS`, `_OAUTH_TOKEN_URL`/`_OAUTH_CLIENT_ID`/
  `_OAUTH_CLIENT_SECRET`/`_OAUTH_SCOPE`/`_OAUTH_AUDIENCE`, and
  `_CB_FAILURE_THRESHOLD`/`_CB_COOLDOWN_MS`/`_CB_HALF_OPEN_TRIALS`.

## Architecture

- **Entry point**: `src/zero.zig` — re-exports all public types and dependencies
- **App**: `src/app.zig` — main struct (`App.new(allocator)`, `app.run()`)
- **Context**: `src/context.zig` — request context; carries `.SQL`, `.Cache` (Redis), `.Graph` (DGraph), pub/sub + file-store handles, and `.GetService()`
- **Public import name**: `zero` (consumers do `@import("zero")`)

### Source layout

| Directory         | Purpose                                                                                                                                                                                                                       |
| ----------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `src/datasource/` | Datasources: SQL (`postgres`/`mysql`/`sqlite`/`duckdb`/`supabase`), NoSQL (`cassandra`/`mongodb`/`couchbase`/`arangodb`), time-series (`influxdb`/`opentsdb`), search (`solr`/`meilisearch`), graph (`dgraph`), Redis (`rdz`) |
| `src/pubsub/`     | Pub/Sub backends: MQTT, Kafka, NATS, Redis, **AWS SQS** (`sqs.zig`), **GCP Pub/Sub** (`gcppubsub.zig`) behind `interface.zig`                                                                                                 |
| `src/filestore/`  | File stores: local, S3, Supabase, **GCS** (`gcs.zig`)                                                                                                                                                                         |
| `src/aws/`        | AWS SigV4 request signing (`sigv4.zig`), reused by S3 + SQS                                                                                                                                                                   |
| `src/gcp/`        | GCP OAuth2 client-credentials (`oauth.zig`), reused by GCS + Pub/Sub                                                                                                                                                          |
| `src/cronz/`      | Cron scheduler and jobs                                                                                                                                                                                                       |
| `src/migration/`  | DB migrations and seeding                                                                                                                                                                                                     |
| `src/mw/`         | Middleware: auth, tracing (tracz), websocket, **rate limiting** (`rateLimiter.zig`)                                                                                                                                           |
| `src/service/`    | HTTP client for external services                                                                                                                                                                                             |
| `src/http/`       | Error types                                                                                                                                                                                                                   |
| `src/zsutil/`     | System utils: memory, cpu, process, host                                                                                                                                                                                      |
| `src/static/`     | Embedded swagger UI assets                                                                                                                                                                                                    |

## Dependency import names

Three dependency imports have non-obvious module names in `build.zig`:

| Dependency | Import name | Module name |
| ---------- | ----------- | ----------- |
| `okredis`  | `rediz`     | `okredis`   |
| `regexp`   | `regexp`    | `regex`     |
| `jwt`      | `jwt`       | `zig-jwt`   |

## Config

- Loaded from `configs/.env` at startup, with per-environment overrides (e.g. `configs/.dev.env` when `APP_ENV=dev`)
- All config keys are commented out by default; features activate only when uncommented
- Recent config additions (all commented out by default):
  - `RATE_LIMIT_STORE=memory|redis` — distributed rate limiting (`mw/rateLimiter.zig`); `redis` needs `REDIS_HOST`/`REDIS_PORT`.
  - `DB_DIALECT=supabase` + `SUPABASE_DB_*` (host/project, port, forced SSL) — Supabase SQL reuses the Postgres backend.
  - `FILE_STORE_BACKEND=supabase|gcs` + `SUPABASE_STORAGE_*` / `GCS_*` (OAuth2 client-credentials) — Supabase Storage reuses the S3 backend; GCS is native.
  - `PUBSUB_BACKEND=SQS|GCP` + `AWS_*`/`SQS_*` (SigV4) / `GCP_*` (OAuth2) — AWS SQS and Google Pub/Sub pub/sub backends.
  - `DEFAULT_CASSANDRA_CONNECT_RETRIES` (20) / `DEFAULT_CASSANDRA_CONNECT_BACKOFF_MS` (1000) — Cassandra connect retry window.
  - `DB_DIALECT=mysql` + `MYSQL_*` — pure-Zig MySQL/MariaDB client. `MYSQL_SSL_MODE` (`disabled`/`preferred`/`required`; `required` encrypts, `MYSQL_SSL_CA` verifies server cert+host) and `MYSQL_POOL_SIZE` (default 10, connection pool + per-request sessions in `datasource/sql/mysql.zig`).

## Public API identifier spelling

Standard spelling is used throughout: `AuthProvider`, `container.Kafka`, and `onStartup`. The earlier misspellings `AuthProvder`, `Kakfa`, and `onStatup` were corrected — do not reintroduce them.

## Examples

A large set of example apps in `examples/` — each has its own `build.zig.zon` and `build.zig`.

- `zero-websocket` — inbound websocket server (`app.addWebsocket`).
- `zero-ws-client` — **outbound** websocket client: `app.connectWebSocket(url, headers, on_message, on_open, userdata)` + `zero.WebSocketClient` (`sendText`/`sendBin`). Runs its own thread, auto-reconnects with backoff, and self-terminates on app shutdown.
- Pub/Sub example configs (`zero-pubsub-publisher`, `zero-pubsub-subscriber`, `zero-kv`, `zero-redis`) document every `PUBSUB_BACKEND` option: MQTT, Kafka, NATS, SQS, GCP.

## Gotchas

- `rdkafka` is linked as a weak system library — builds fail without `librdkafka-dev`
- The `kafka` build option in `build.zig` is commented out; rdkafka is always linked
- Auth modes: `Basic`, `APIKey`, `OAuth` — configured via `AUTH_MODE` env var
- `src/cronz/scheduler.zig` and `src/mw/authProvider.zig` use `@import("../zero.zig")` (relative path), not `@import("zero")` — the module name form conflicts in test builds
- `zul.http.Request.header(name, value)` returns an error union — always call it as `try req.header(...)` (the outbound client in `src/service/client.zig` does this)
- `RATE_LIMIT_STORE=redis` reads `REDIS_HOST`/`REDIS_PORT` (not `REDIS_URL`) — `mw/rateLimiter.zig` borrows the `container.redis` client built from those keys.
- Hostname resolution: Redis / MySQL / pub-sub-Redis resolve DNS hostnames via `std.Io.net.IpAddress.parse(...) catch resolve(...)`; new client code must do the same rather than `parse`/`parseIp4` (literal-IP only) alone.

## Zig version compatibility

| Version | Compiles | Tests           | Runtime    | Notes                                                                                        |
| ------- | -------- | --------------- | ---------- | -------------------------------------------------------------------------------------------- |
| 0.15.1  | Yes      | 52/52 (7 leaks) | Full       | Production baseline                                                                          |
| 0.15.2  | Yes      | 52/52 (7 leaks) | **Broken** | No log output, no HTTP server — `std.fs.File.stdout()` I/O change in logger.zig breaks httpz |
| 0.16.0  | Yes      | 52+21+3         | Yes        | Works in this env with vendored deps; benchmark HTTP server binds and serves                 |

- See `ZIG_LEARNINGS.md` for the 0.16.0 migration plan and upgrade notes
- **0.15.2 runtime issue**: `src/logger.zig` uses `std.fs.File.stdout().writer(&stdout_buffer)` pattern which silently fails under 0.15.2 — stdout fd becomes a socket, HTTP server never binds
- **0.16.0 now works here**: the 6 dependency `build.zig` files were updated for the `Module`-based link API and the deps are vendored in `zig-pkg/`, so `zig build {test,test-integration,test-validation,bench}` all pass under 0.16.0.
