# Radiance

A fully asynchronous PostgreSQL, MySQL and MariaDB driver for Nim 2.

- Speaks both wire protocols itself on `std/asyncdispatch`. No `libpq`, no
  `libmysqlclient`, no worker threads for queries, no nimble dependencies.
- One API for all three databases, with `?` placeholders everywhere.
- Connection pool, transactions and savepoints, streaming, timeouts with
  server-side cancellation, TLS, row-to-object mapping.
- Errors that show your statement, a caret, the parameters and what to try next.

Needs OpenSSL (`libssl`, `libcrypto`) at run time. Compile with `-d:ssl`.

## Install

```sh
cd radiance
nimble install          # or: nimble develop
```

Without nimble: `nim c -d:ssl --path:/path/to/radiance/src app.nim`.

## Quick start

```nim
import std/asyncdispatch
import radiance

type User = object
  id: int
  name: string
  email: Option[string]

proc main() {.async.} =
  let db = newPool("postgres://app:secret@localhost:5432/shop", maxSize = 10)

  discard await db.exec("INSERT INTO users (name, email) VALUES (?, ?)", "Ana", nil)

  let rows = await db.query("SELECT id, name, email FROM users WHERE id > ?", 0)
  for row in rows:
    echo row["id"].asInt, " ", row["name"].asString

  let users = await db.queryAs(User, "SELECT * FROM users")
  echo users.len
  await db.close()

waitFor main()
```

## Connecting

```
postgres://user:password@host:5432/database?sslmode=require
mysql://user:password@host:3306/database
mariadb://user:password@host:3306/database
postgres://user@/database?host=/var/run/postgresql     (unix socket directory)
mysql://user@localhost/database?socket=/run/mysqld/mysqld.sock
```

Percent-encode `@ : / ? # %` in passwords.

```nim
let conn = await connect(url)        # one connection
let pool = newPool(url, maxSize = 10) # connects on demand
await pool.warmUp(2)                  # optional: fail early on bad settings
```

You can also build a `Config` in code:

```nim
var cfg = defaultConfig(dkPostgres)
cfg.host = "db.internal"
cfg.user = "app"
cfg.password = getEnv("DB_PASSWORD")
cfg.database = "shop"
cfg.sslMode = sslVerifyFull
cfg.sslRootCert = "/etc/ssl/db-ca.crt"

var options = defaultPoolOptions
options.maxSize = 20
options.acquireTimeoutMs = 5_000
let db = newPool(cfg, options)
```

| URL option | Default | Meaning |
|---|---|---|
| `sslmode` | `prefer` | `disable`, `prefer`, `require`, `verify-ca`, `verify-full` |
| `sslrootcert`, `sslcert`, `sslkey` | | PEM files |
| `connect_timeout` | 10 | seconds, 0 disables |
| `query_timeout` | 0 (off) | default deadline per statement, seconds |
| `application_name` | `radiance` | PostgreSQL |
| `search_path` | | PostgreSQL |
| `show_params` | true | include parameter values in errors and logs |
| `suggestions` | true | look up similar names after "unknown table/column" |
| `statement_cache_size` | 100 | MySQL/MariaDB prepared statements per connection |
| `server_public_key` | | PEM file, MySQL 8 without TLS |
| `allow_public_key_retrieval` | false | MySQL 8 without TLS, trusted networks only |
| `allow_cleartext_password` | false | send clear passwords without TLS |
| `debug` | false | print every statement to stderr (or set `RADIANCE_DEBUG=1`) |

**For production use `sslmode=verify-full`.** `prefer` and `require` do not
verify the server, and `prefer` falls back to plain text.

Authentication: PostgreSQL `trust`, `password`, `md5`, `scram-sha-256`.
MySQL/MariaDB `mysql_native_password`, `caching_sha2_password`,
`mysql_clear_password`. Not supported: GSSAPI/SSPI, LDAP-specific plugins,
MariaDB `ed25519`, SCRAM channel binding.

## Running statements

These work on a `Connection` and on a `Pool`:

| Call | Returns |
|---|---|
| `query(sql, params...)` | `ResultSet` |
| `queryOne(sql, params...)` | `Option[Row]` |
| `queryValue(sql, params...)` | first column of the first row (raises if no row) |
| `queryAs(T, sql, params...)` | `seq[T]` |
| `exec(sql, params...)` | affected row count |
| `run(sql, @[...], timeoutMs)` | `ResultSet`, for parameter lists built at run time |
| `queryEach(sql, @[...], onRow)` | streams rows |
| `script(sql)` | several `;` separated statements, no parameters |

### Parameters

Always pass values as parameters. Never paste them into the SQL.

```nim
discard await db.exec("UPDATE t SET a = ?, b = ?, c = ?", 5, none(string), blob(bytes))

var args: seq[SqlValue]
args.add toSql(1)
args.add toSql("x")
discard await db.run("SELECT * FROM t WHERE a = ? AND b = ?", args)
```

Supported: integers, floats, `bool`, `string`, `char`, enums, `Option[T]`,
`nil`, `DateTime`, `Time`, `blob(data)`, `seq[byte]`.

- PostgreSQL also accepts `$1, $2`. A statement that uses `$n` is sent
  unchanged. Otherwise `?` is rewritten, and `??` means a literal `?` (for the
  `jsonb` operators).
- PostgreSQL sometimes cannot infer a type. Cast it: `?::int`.
- MySQL has no array parameters, and neither does `IN (?)` expand a list.
  Write one `?` per value, or on PostgreSQL use `= ANY(?::int[])` with a
  `"{1,2,3}"` string.
- Last inserted id: `RETURNING id` on PostgreSQL, `res.lastInsertId` on MySQL
  and MariaDB.

### Reading results

```nim
let res = await db.query("SELECT id, name, price, deleted_at FROM items")
echo res                      # ASCII table, for debugging
echo res.len, " ", res.columns
let row = res[0]
echo row["name"].asString
echo row[0].asInt
echo row["deleted_at"].isNull
echo row.get("price", float)
echo row.get("deleted_at", Option[DateTime])
```

| Database type | `SqlValue` kind |
|---|---|
| integers | `vkInt` (`vkUInt` above `int64.high`, and MySQL `BIT`) |
| float, double | `vkFloat` |
| PostgreSQL `boolean` | `vkBool` (MySQL booleans are integers; `asBool` takes 0/1) |
| `bytea`, `BLOB`, `VARBINARY` | `vkBytes` |
| decimal/numeric, dates, times, json, uuid, arrays, everything else | `vkString` |

Decimals stay strings so no precision is lost. `asDateTime` parses dates and
timestamps (`import std/times` for the `DateTime` type). **Every session uses UTC.** A `DateTime` parameter is converted to
UTC before it is sent.

### Mapping to objects

Field names match column names ignoring case and underscores (`createdAt` reads
`created_at`). Extra columns are ignored. A missing column is an error unless
the field is an `Option`. Works with `object`, `ref object` and named tuples.

### Streaming large results

```nim
await db.queryEach("SELECT * FROM events WHERE kind = ?", @[toSql("click")],
  proc (row: Row): Future[void] {.async.} =
    await socket.send(row["payload"].asString & "\n"))
```

The next row is read only after your future completes. The connection is busy
meanwhile, so run other statements through the pool, not on that connection.
`query_timeout` does not apply to streams; pass `timeoutMs` if you want one.

## Transactions

```nim
db.transaction(tx):                       # pool: borrow, BEGIN, COMMIT
  discard await tx.exec("UPDATE accounts SET v = v - ? WHERE id = ?", 10, 1)
  tx.transaction:                         # nested: a savepoint
    discard await tx.exec("INSERT INTO audit (note) VALUES (?)", "moved")

conn.transactionWith("ISOLATION LEVEL SERIALIZABLE"):
  discard await conn.exec("...")

db.withConnection(c):                     # borrow without a transaction
  discard await c.exec("...")
```

An exception rolls back and propagates. These are statements, used inside an
`async` proc. `return`, and `break`/`continue` that would leave the block, are
compile errors.

Rules:

- Inside `db.transaction(tx)` use `tx`, not `db`. `db` would use a different
  connection, outside the transaction, and can exhaust the pool.
- Never share one `Connection`'s transaction between concurrent tasks. Radiance
  drops the connection if it sees transactions overlap, but statements from
  another task that happen to nest cleanly cannot be detected.
- If you catch an error inside the block and continue, the commit raises
  (PostgreSQL aborts the transaction; so does a MySQL deadlock). To recover,
  put the risky statement in a nested `transaction`.
- MySQL/MariaDB commit implicitly on DDL such as `CREATE TABLE`.
- Deadlocks and serialization failures have `e.retryable == true`.

## Errors

Every failure is a `SqlError`:

| Type | When |
|---|---|
| `ConnectionError` | cannot connect, TLS failure, connection lost |
| `AuthError` | credentials or authentication method rejected |
| `QueryError` | the server rejected a statement |
| `IntegrityError` (a `QueryError`) | constraint violation; see `violation` |
| `SqlTimeoutError` | connect, query or pool deadline |
| `UsageError` | wrong parameter count, unknown column name, misuse |
| `DecodeError` | a value cannot become the requested Nim type |

```
[radiance] MariaDB query failed: Unknown column 'nmae' in 'SELECT' (SQLSTATE 42S22, error 1054)

  SELECT nmae FROM demo_users WHERE id = ?
         ^

  Params: #1 = 1 (int)
  Hint: Did you mean "name"?
```

```
[radiance] PostgreSQL constraint violated: duplicate key value violates unique constraint "demo_users_email_key" (SQLSTATE 23505)

  INSERT INTO demo_users (name, email) VALUES (?, ?)

  Params: $1 = "Cy" (string), $2 = "ana@example.com" (string)
  Detail: Key (email)=(ana@example.com) already exists.
  Where: table demo_users, constraint demo_users_email_key
```

```nim
try:
  discard await db.exec("INSERT INTO users (email) VALUES (?)", email)
except IntegrityError as e:
  if e.violation == vUnique: echo "already registered"
  else: raise
except SqlError as e:
  stderr.writeLine e.report
```

- `e.report` is the clean report. In non-release builds Nim also appends an
  async traceback to `e.msg`.
- Fields: `kind`, `database`, `summary`, `sqlState`, `vendorCode`,
  `serverMessage`, `detail`, `hint`, `sql`, `position`, `params`, `table`,
  `column`, `constraint`, `retryable`. Which of them are filled depends on what
  the server sends. MySQL positions are inferred from its message.
- **Reports are for developers.** Do not send them to API clients. They contain
  SQL, and by default parameter values, and the server's own messages can quote
  data. Set `show_params=false` where logs must not hold user data.
- Passwords from the connection settings are never printed, and `$cfg` is safe
  to log. Do not log the raw URL.

### Seeing what runs

```sh
RADIANCE_DEBUG=1 ./app
```

```nim
var cfg = parseConfig(url)
cfg.onQuery = proc (e: QueryEvent) {.gcsafe.} =
  if e.durationMs > 200: echo "slow: ", e.sql, " ", e.durationMs, " ms"
```

## Timeouts

```nim
discard await db.run("SELECT pg_sleep(10)", timeoutMs = 500)  # SqlTimeoutError
```

When a deadline passes, Radiance asks the server to cancel the statement.

- If the server confirms, the connection stays usable.
- If it cannot be confirmed, the connection is dropped, and a write may or may
  not have taken effect.
- A write that finishes anyway reports success, not a timeout.
- Deadlines have a resolution of about 10 ms.

Without `query_timeout`, a statement waits as long as the server (or a dead
network path) makes it wait. Set one in services.

## Pool

| `PoolOptions` | Default |
|---|---|
| `maxSize` | 10 |
| `acquireTimeoutMs` | 30 000 |
| `maxIdleMs` | 600 000 |
| `maxLifetimeMs` | 1 800 000 |
| `pingAfterIdleMs` | 30 000 |

`acquire`/`release` are available, but prefer `withConnection`. `release` rolls
back an open transaction. It does not reset session settings (`SET ...`,
temporary tables, advisory locks). `db.stats` shows open, idle, in use and
waiting. Idle connections are checked and retired when next requested; there is
no background timer.

## PostgreSQL: LISTEN / NOTIFY

```nim
let listener = (await connect(url)).postgres   # dedicate a connection
await listener.listen("orders")
while true:
  let n = await listener.waitForNotification(timeoutMs = 5_000)
  if n.isSome: echo n.get.channel, ": ", n.get.payload
```

## Async behaviour and threads

Sockets, TLS, DNS lookups, pool waits and timeouts never block the event loop,
so Radiance fits servers built on `asyncdispatch`. Two things are synchronous:
password hashing while connecting (a few milliseconds for SCRAM) and reading
certificate or key files.

One connection runs one statement at a time; concurrent calls on it queue. Use
a pool for parallelism. A pool or connection belongs to the thread (and event
loop) that created it: create one pool per thread.

`chronos` is not supported.

## Limits

- No `COPY ... FROM STDIN / TO STDOUT`, no `LOAD DATA LOCAL` (deliberately).
- No PostgreSQL pipelining or binary result format; no MySQL compression.
- A stored procedure returning several result sets: `query` gives the first.
- PostgreSQL arrays and composite types arrive as text.
- Results from `query` are held in memory. Very large single values cost
  several times their size while in transit; use `queryEach` for many rows and
  keep big files outside the database.

## Tests

```sh
export RADIANCE_PG=postgres://user:pass@127.0.0.1:5432/radiance_test
export RADIANCE_MARIADB=mariadb://user:pass@127.0.0.1:3306/radiance_test
export RADIANCE_MYSQL=mysql://user:pass@127.0.0.1:3307/radiance_test
nim c -r tests/tunit.nim
nim c -r tests/tintegration.nim      # or: nimble test
```

The integration tests create and drop tables prefixed `rad_`. Use a scratch
database. Servers you do not set are skipped.

Tested with Nim 2.2.15, PostgreSQL 16, MariaDB 10.11, MySQL 8.0 and OpenSSL 3
on Linux. Windows and macOS have not been tried.
