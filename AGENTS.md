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

Follow `guides/writing-style-guide.md` when you explain anything to the user. Use short, active
sentences. Show the concrete case before the general rule. No marketing, hype or filler.

## Coding style

`guides/coding-style-guide.md` is authoritative for every change to `src/**/*.zig` and
`examples/**/*.zig`. The rules that get missed most:

- **`zig fmt` must pass.** Run `zig fmt --check <files>` before reporting done.
- **Braces on every `if`/`for`.** The only exception is a bare `if (c) return/continue/break;`
  (a bare `return error.X` counts). Any other body needs braces.
- **No silent `catch {}` or `catch unreachable`** on a request or error path. An infallible site
  may keep `catch unreachable` with a comment that says why. Best-effort sites are OK.
- **Comments explain why**, as full sentences. **Handle every error.**
- **Cap every unbounded collection.** Assert pre- and postconditions. Fail fast.

### Verify before reporting done

```bash
zig fmt --check <the files you touched>
# Brace audit. The excludes skip generated and vendored files inside built examples.
grep -rnE "^\s*(for|if) ?\([^)]*\) [^{]*[;]$" src examples --include='*.zig' \
  --exclude-dir=zig-pkg --exclude-dir=.zig-cache --exclude-dir=static \
  | grep -vE "return|continue|break" || echo "style: braces OK"
# Silent catches. None may be new in the files you touched.
grep -rnE "catch \{\}" src examples --include='*.zig' \
  --exclude-dir=zig-pkg --exclude-dir=.zig-cache --exclude-dir=static
```

`zig build test` compiles only the modules its tests reach, so it does not prove that an app
builds. Also rebuild an example that uses your change (`zig build` inside `examples/<name>`).

## Toolchain and commands

- Zig **0.17.0** is pinned in `build.zig.zon`. Earlier versions are not supported on this branch.
- `librdkafka` must be installed (`apt install librdkafka-dev` or `brew install librdkafka`). It is
  always linked as a weak library, so a build without it fails.
- SQLite is optional like Kafka and DuckDB. Pass `-Dsqlite=false` to drop the
  module and its native driver. It defaults to on, and examples forward the flag.
- Run `make clean` before you switch Zig versions. A stale cache causes build failures and runtime
  corruption.
- CI and releases target Linux x86_64 and aarch64 only.

```bash
zig build test              # unit tests (218)
zig build test-integration  # SQLite :memory: + Postgres + fakeserver integration tests (175)
zig build test-validation   # context memory release + timestampz (3)
zig build -Dcoverage test   # kcov coverage report -> zig-out/kcov/
zig build bench             # build ./zig-out/bin/bench; BENCHMARK.md has the flags
zig build --release=fast    # release build
```

## Testing

- The test root is `src/tests.zig`. The inline tests of a module that nothing imports do not run
  until you register the module there.
- A source file above 500 lines keeps its `pub`-reachable tests in a sibling `<file>_test.zig`.
  Tests that need private helpers stay inline. Do not make a helper `pub` just to move a test.
- `src/api_freeze_test.zig` pins every public name on `Context` and `App`. To add, rename or remove
  one, update the frozen list in that file in the same change.
- Coverage needs the CI image, because a local kcov build cannot attribute the sources. Keep
  `.use_llvm = true` on the unit test step in `build.zig`, or the report comes out empty.

  ```bash
  docker run --rm --security-opt seccomp=unconfined -v "$PWD":/w -w /w \
    imng/zero-kcov:0.3.4 zig build -Dcoverage test
  ```

### Zig traps seen in this repo

- `std.testing.expectError` needs an error union type (`error.Foo!void`), not a bare error set.
- Zig 0.17 reflection uses `@typeInfo(T).@"struct".field_names` and `.decl_names`.
  `std.meta.fields` and the older `.fields` and `.decls` spellings no longer compile.
- `std.posix.setenv` and `unsetenv` do not exist. `std.time.nanoTimestamp` is gone. Use
  `utils.nowMonotonic()` for clocks. A platform-specific `clock_gettime` call breaks the macOS
  build.
- `zul.http.Request.header(name, value)` returns an error union. Call it as `try req.header(...)`.
- `src/mw/authProvider.zig` imports the framework with `@import("../zero.zig")`.
  The module form `@import("zero")` conflicts in test builds.
- A client that takes a host name must resolve DNS: `std.Io.net.IpAddress.parse(...) catch
  resolve(...)`. `parse` and `parseIp4` accept literal IPs only.
- Two dependencies import under a different name: `okredis` as `rediz` and `jwt`
  (module `zig-jwt`).
- `utils.timestampz`, `sqlTimestampz` and `DTtimestampz` return caller-owned buffers, so free them.
  `utils.combine` and `toString` return subslices of a shared buffer, so do not free those.
- `process.setValue`, `host.setValue`, `validateBasicAuth` and `validateAPIKeyAuth` allocate without
  returning owned memory. Test them with `std.testing.allocator` and accept the leak warnings.

## Conventions

- Public method names on `Context`, `App` and the unified `PubSub` interface are camelCase
  (`ctx.getSQL`, `app.subCommand`, `ctx.PubSub.publish`). Handle fields on `Context` are PascalCase
  because each is named after the backend it reaches (`ctx.SQL`, `ctx.KV`, `ctx.PubSub`). The
  PascalCase method families elsewhere (`logger.Info`, `metricz.Counter`) are unchanged. Never
  reintroduce `AuthProvder`, `Kakfa` or `onStatup`.
- Config keys are documented in `configs/.env` and are commented out by default. That file also
  documents the outbound service client keys (`SERVICE_<NAME>_*`).
- Auth modes are `Basic`, `APIKey` and `OAuth`, set with `AUTH_MODE`.
- `RATE_LIMIT_STORE=redis` reads `REDIS_HOST` and `REDIS_PORT`, not `REDIS_URL`.
- The liveness endpoint is `/.well-known/health`. `/health` returns 404 by design.
- CI's `bench_regression` job fails when a scenario's `peak_rss_mib` grows by more than 15% and
  more than 8 MiB, or when any scenario reports `leak:true`.
- `examples/zero-ws-client` must build when you touch `zero.WebSocketClient`. Its `wss` connection
  skips the server-certificate check (`ca_bundle = null`).
- `docs/` is gitignored, so edits there stay local. The tracked record of the API freeze is
  `src/api_freeze_test.zig` and `CHANGELOG.md`.

## Where things live

- `src/zero.zig` re-exports every public type. `src/app.zig` holds `App`, `src/context.zig` holds
  the per-request `Context`, and `src/containers/` holds the backend wiring.
- `build.zig` is orchestration only. `build_common.zig` resolves every dependency and wires it
  into the `zero`, test, integration, validation and bench modules. Add new deps there.
- Backends live in `src/datasource/` (SQL, NoSQL, time-series, search, graph, Redis), `src/pubsub/`,
  `src/filestore/` and `src/kvstore/`. The outbound HTTP client is in `src/service/`.
- Each app in `examples/` has its own `build.zig` and builds on its own. `README.md` lists them.
- `BENCHMARK.md` documents the bench harness and the k6 script in `bench/k6/`.
