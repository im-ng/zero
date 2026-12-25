# Zero Hello SQLite

The next step after [Hello Zero](https://zerofmk.in/hello-zero). The `/json`
route is the same. Two new routes store notes in a SQLite file, so data
survives a restart without adding a database server or container.

`/json` returns a fixed reply. `/notes` stores mutable data; keeping it in
SQLite avoids an unsynchronized in-memory list shared across HTTP workers.

## Run

```bash
cd examples/zero-hello-sqlite
zig build run
```

In another terminal:

```bash
curl localhost:8080/json
# {"msg":"hello zero!"}

curl -X POST localhost:8080/notes \
  -H 'content-type: application/json' \
  -d '{"text":"hello from SQLite"}'
# {"id":1,"text":"hello from SQLite"}

curl localhost:8080/notes
# {"count":1,"notes":[{"id":1,"text":"hello from SQLite"}]}
```

Stop the server with `Ctrl+C`, run `zig build run` again, and repeat
`curl localhost:8080/notes`. The note is still there because it lives in
`data/hello.db`.

Inspect the file directly if you have the `sqlite3` CLI:

```bash
sqlite3 data/hello.db 'SELECT id, text FROM notes;'
```

## What 0.5.4 does for you

- `SQLITE_POOL_SIZE` defaults to 4 (max 64). The example leaves it unset.
- Each writable connection enables WAL and a 5-second `busy_timeout`.
- Readers can run while a writer holds the write lock.
- A request waits for a free pooled connection instead of failing when the
  pool is busy.

The example does not run `PRAGMA journal_mode=WAL` or set pool size 1. Let the
configuration above do that work.

## Routes

| Method | Path | Purpose |
| --- | --- | --- |
| `GET` | `/json` | Fixed hello reply from the quickstart |
| `GET` | `/notes` | List persisted notes |
| `POST` | `/notes` | Insert a note from `{"text":"..."}` |

`POST /notes` returns `400` for a missing or empty text and `201` on success.
The table is created by `onStartup(createSchema)`.

## Files

- `configs/.env` — SQLite file path and connection settings
- `src/main.zig` — routes and schema creation
- `data/hello.db` — created on first run, ignored by git

For the same idea with migrations and a browser UI, see
[`zero-todo-htmx`](../zero-todo-htmx). For full CRUD, see
[`zero-sqlite`](../zero-sqlite). The configuration reference is at
[SQLite](https://zerofmk.in/sqlite).
