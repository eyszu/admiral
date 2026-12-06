## Deadlines that leave nothing behind in the dispatcher once the awaited
## future finishes. One shared timer runs only while somebody is waiting.

import std/[asyncdispatch, monotimes, times]

type Waiter = ref object
  deadline: MonoTime
  done: Future[bool]

var waiters {.threadvar.}: seq[Waiter]
var ticking {.threadvar.}: bool

const tickMs = 10

proc tick() {.async.} =
  while waiters.len > 0:
    await sleepAsync(tickMs)
    let now = getMonoTime()
    var keep: seq[Waiter]
    var expired: seq[Waiter]
    for w in waiters:
      if w.done.finished: discard
      elif now >= w.deadline: expired.add w
      else: keep.add w
    waiters = keep
    for w in expired:
      if not w.done.finished: w.done.complete(false)
  ticking = false

proc expireAfter*(done: Future[bool], ms: int) =
  ## Completes `done` with false after `ms` milliseconds unless something else
  ## completes it first.
  waiters.add Waiter(deadline: getMonoTime() + initDuration(milliseconds = ms),
                     done: done)
  if not ticking:
    ticking = true
    asyncCheck tick()

proc finishedWithin*[T](fut: Future[T], ms: int): Future[bool] =
  ## Completes with true when `fut` finishes (even with an error) within `ms`
  ## milliseconds, otherwise false. `ms <= 0` means no deadline.
  ##
  ## The caller resumes a moment after the result is decided, so after `false`
  ## check `fut.finished` again before acting. Each call adds a callback to
  ## `fut`: do not poll one long lived future with this.
  let done = newFuture[bool]("radiance.finishedWithin")
  if fut.finished:
    done.complete(true)
    return done
  fut.addCallback(proc () {.gcsafe.} =
    if not done.finished: done.complete(true))
  if ms > 0: done.expireAfter(ms)
  done
