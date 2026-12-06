# Alchemist

An Express style web microframework for Nim. Fully async, one thread per worker,
epoll on Linux, no dependencies outside the standard library.

```nim
import alchemist

let app = newApp()

app.get("/", proc (req: Request, res: Response) =
  res.send("Hello, world"))

app.get("/users/:id", proc (req: Request, res: Response) {.async.} =
  await sleepAsync(10)                 # any async I/O goes here
  res.json(%*{"id": req.params["id"]}))

app.listen(3000)
```

```sh
nimble install            # from this folder
nim c -r -d:release examples/app.nim
nim c -r -d:release examples/upload.nim
nimble test
```

Requires Linux and Nim 2.x (tested with 2.2.15). Always benchmark and deploy
with `-d:release`.

**Full technical guide, deployment (nginx for HTTPS and HTTP/2) and caveats:
[DOCS.md](DOCS.md).**

## Why epoll, but through `asyncdispatch`

On Linux, `std/asyncdispatch` is already an epoll loop, and it is the loop most
Nim async libraries run on. Alchemist does its own socket I/O on top of it
(persistent read registration, direct `recv`/`send`, `accept4`) instead of
running a private epoll loop. A private loop would never wake your database
driver's futures. Under keep-alive load each request costs one `recv` and one
`send`.

Drivers built on **chronos** use a different event loop and will not work here.

## Async databases

`examples/postgres.nim` uses [async_postgres](https://github.com/fox0430/async-postgres)
(`nimble install async_postgres`, compile with `-d:asyncBackend=asyncdispatch`).

```nim
var pool: PgPool

app.onStart(proc () {.async.} =        # runs inside every worker
  pool = await newPool(initPoolConfig(connConfig, minSize = 5, maxSize = 20)))
app.onStop(proc () {.async.} = await pool.close())

app.get("/slow-query", proc (req: Request, res: Response) {.async.} =
  discard await pool.query("SELECT pg_sleep(0.5)")
  res.json(%*{"slept": 0.5}))
```

Measured against PostgreSQL 16 with one worker (one thread): 20 concurrent
requests to `/slow-query` finished in 0.52 s in total, and `/ping` requests made
meanwhile took at most 0.8 ms.

**What still blocks:** synchronous drivers (`db_connector`'s `db_postgres`,
`db_sqlite`, ...), `os.sleep`, heavy CPU work and synchronous file or HTTP calls
stall every request on that worker. `await` only helps with libraries that
return `Future`s.

## API

### Routing

| Express | Alchemist |
|---|---|
| `app.get/post/put/patch/delete/all` | same, plus `head`, `options` |
| `/users/:id` | `req.params["id"]`, `req.paramInt("id")` |
| `/files/*` | `/files/*path`, then `req.params["path"]` |
| `app.use(fn)`, `app.use("/p", fn)` | same |
| `express.Router()` | `newRouter()`, `app.use("/api", router)` |
| `app.get(path, auth, handler)` | `app.get(path, [auth], handler)` |
| `app.listen(3000)` | `app.listen(3000, workers = 0)` |

Differences: static segments beat `:params`, which beat `*wildcards`, whatever
the registration order. A route only runs middleware registered **before** it,
as in Express. Routes are frozen once the server starts.

### Middleware

```nim
app.use(proc (req: Request, res: Response, next: Next) {.async.} =
  req.locals["user"] = "ada"
  await next())                        # always await next()
```

Built in: `logger()`, `cors(origin = ...)`, `serveStatic(dir)`. For typed data,
put your own `ref object of RootObj` in `req.context`.

### Request

`meth`, `path`, `url`, `headers["name"]` / `get("name")`, `params`, `query`,
`body`, `json`, `form`, `cookies`, `ip`, `locals`.

### Response

`send`, `text`, `html`, `json` (JsonNode, objects, seqs), `status(201)`,
`sendStatus`, `set`, `append`, `contentType`, `redirect`, `cookie`,
`clearCookie`, `finish`, `await sendFile(path)`, `await write(chunk)` for
chunked streaming.

Every request needs a response before its handler's future completes, otherwise
the client gets a 500. Never pass user input to `sendFile`; use `serveStatic`.

### File uploads (multipart)

The `multipart` middleware plays the role of multer. File parts are streamed to
temporary files, so memory use does not grow with the upload.

```nim
import std/os
import alchemist

let app = newApp()
createDir("uploads")

app.post("/upload", [multipart(maxFileSize = 20 * 1024 * 1024)],
  proc (req: Request, res: Response) =
    let photo = req.file("photo")                  # nil when missing
    if photo == nil: raise newHttpError(422, "photo is required")
    photo.saveTo("uploads" / photo.filename)       # overwrites: add a unique prefix
    res.json(%*{"title": req.form["title"], "size": photo.size}))

app.listen(3000)
```

- `req.files`, `req.file(name)`, `req.filesFor(name)`; text fields are in `req.form`.
- An `UploadedFile` has `field`, `filename` (safe to use in a path),
  `originalName` and `contentType` (both untrusted), `size`, `read()` and
  `saveTo(path)`.
- Temporary files are deleted when the request is done. Only `saveTo` keeps one,
  so call it before your handler's future completes.
- Put authentication **before** it, as in `[requireToken, multipart()]`. The body
  isn't read until the chain reaches `multipart`, and a client that sends
  `Expect: 100-continue` is refused before sending anything.

| Option | Default |
|---|---|
| `maxFileSize` | 10 MiB per file |
| `maxTotalSize` | 50 MiB per request |
| `maxFiles` / `maxFields` | 10 / 100 |
| `maxFieldSize` | 64 KiB |
| `inMemory` | `false`: use `f.data` instead of temp files when `true` |
| `tmpDir` | system temp directory |
| `timeout` | 300 000 ms for the whole upload |

Exceeding a limit answers 413, a malformed body 400. `settings.bodyTimeout`
applies to each stall while uploading.

A `multipart/form-data` request is the one kind whose body is **not** put in
`req.body` automatically. Without the middleware, `await req.readBody()` returns
the raw bytes (limited by `maxBodySize`).

Disk writes are synchronous, in pieces of at most 64 KiB; the upload yields to
other requests as it goes. If `tmpDir` and the destination are on different
filesystems, `saveTo` has to copy, which blocks the worker for large files, so
set `tmpDir` next to your upload folder. A killed process can leave
`alchemist-upload-*` files behind.

In a local test (loopback, one worker) a 1 GB upload took 1.1 s, peak server
memory was about 3 MB, and 40 `/ping` requests sent meanwhile took at most
2.1 ms. Real disks and networks will be slower.

### Errors

```nim
raise newHttpError(404, "no such user")      # -> {"error":"no such user"}

app.onError(proc (req: Request, res: Response, err: ref Exception) {.async.} =
  let code = if err of HttpError: (ref HttpError)(err).status else: 500
  res.status(code).json(%*{"error": statusText(code)}))
```

Other exceptions become a 500 without leaking the message
(`settings.exposeErrors = true` for development).

### Settings

```nim
var cfg = defaultSettings()
cfg.maxBodySize = 4 * 1024 * 1024      # default 1 MiB
let app = newApp(cfg)
```

Also: `maxHeaderSize`, `maxConnections` (per worker), `keepAliveTimeout`,
`headerTimeout`, `bodyTimeout`, `writeTimeout`, `shutdownTimeout`, `quiet`.

## Using all cores

`app.listen(3000, workers = 0)` forks one process per core; they share the port
with `SO_REUSEPORT`. Crashed workers are restarted, and SIGINT/SIGTERM shut down
gracefully. Workers **do not share memory**: keep sessions, caches and counters
in a database or Redis, and open connections in `onStart`. Raise `ulimit -n` for
many concurrent clients.

## Benchmarks

2 vCPU cloud VM, `wrk -t1 -c100`, 10 s, keep-alive, load generator on the same
machine. Two runs of `bench/run.sh`:

| Server | Requests/s | p99 latency |
|---|---|---|
| Express 5.3 on Node 22, 1 process | 15.7k - 15.9k | 14 - 15 ms |
| Nim `std/asynchttpserver` | 95k - 96k | 1.6 - 1.8 ms |
| **Alchemist, 1 worker** | **142k - 155k** | **1.3 - 1.5 ms** |
| Alchemist, 1 worker, `:id` route + JSON | 101k - 121k | 1.8 - 1.9 ms |
| Alchemist, 2 workers | 126k - 127k | 3.6 - 4.1 ms |

With only two cores, a second worker competes with `wrk` for CPU. Multi-worker
results swung from 124k to 176k across all runs, so this machine can't show how
it scales. Measure on your own hardware.

## Limits

- No TLS or HTTP/2: put nginx or Caddy in front.
- No WebSockets, compression or sessions yet.
- Request bodies other than multipart uploads are buffered in memory.
- File reads are synchronous (large files go out in 64 KiB steps).
- Linux only.
- New code: it has integration tests and light fuzzing, not production mileage.
