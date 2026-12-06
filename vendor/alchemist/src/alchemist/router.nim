## Express style routing. Routes are compiled into a segment trie once, at
## start-up, so lookup cost depends on path depth and not on the route count.

import std/[asyncdispatch, tables, strutils, algorithm]
import ./types

type
  LayerKind = enum lkUse, lkRoute, lkMount

  Layer = object
    case kind: LayerKind
    of lkUse:
      usePrefix: string
      mw: Middleware
    of lkRoute:
      meth, pattern: string
      mws: seq[Middleware]
      handler: Handler
    of lkMount:
      mountPrefix: string
      child: Router

  Router* = ref object of RootObj
    layers: seq[Layer]
    frozen*: bool

  ScopedMw = object
    order: int
    prefix: seq[string]
    mw: Middleware

  Route = ref object
    order: int
    pattern: string
    paramNames: seq[string]
    mws: seq[Middleware]
    handler: Handler

  Node = ref object
    statics: Table[string, Node]
    param: Node
    routes: Table[string, Route]      ## by method, path ends here
    wildcards: Table[string, Route]   ## by method, `*rest` starts here

  Compiled* = ref object
    root: Node
    uses: seq[ScopedMw]

  Match = object
    route: Route
    values: seq[string]

proc newRouter*(): Router = Router()

proc splitPath*(p: string): seq[string] =
  for s in p.split('/'):
    if s.len > 0: result.add s

proc checkOpen(r: Router) =
  if r.frozen:
    raise newException(ValueError, "routes can't be added after the server started")

proc use*(r: Router, mw: Middleware) =
  r.checkOpen()
  r.layers.add Layer(kind: lkUse, usePrefix: "", mw: mw)

proc use*(r: Router, prefix: string, mw: Middleware) =
  r.checkOpen()
  r.layers.add Layer(kind: lkUse, usePrefix: prefix, mw: mw)

proc use*(r: Router, prefix: string, child: Router) =
  ## Mounts a sub-router under `prefix`.
  r.checkOpen()
  r.layers.add Layer(kind: lkMount, mountPrefix: prefix, child: child)

proc toHandler*(h: SyncHandler): Handler =
  result = proc (req: Request, res: Response): Future[void] =
    let fut = newFuture[void]("alchemist.syncHandler")
    try:
      h(req, res)
      fut.complete()
    except Exception as e:
      fut.fail((ref Exception)(e))
    fut

proc addRoute*(r: Router, meth, pattern: string, mws: seq[Middleware], handler: Handler) =
  r.checkOpen()
  r.layers.add Layer(kind: lkRoute, meth: meth.toUpperAscii, pattern: pattern,
                     mws: mws, handler: handler)

template defineVerb(name: untyped, verb: string) =
  proc name*(r: Router, pattern: string, handler: Handler) =
    r.addRoute(verb, pattern, @[], handler)
  proc name*(r: Router, pattern: string, handler: SyncHandler) =
    r.addRoute(verb, pattern, @[], toHandler(handler))
  proc name*(r: Router, pattern: string, mws: openArray[Middleware], handler: Handler) =
    r.addRoute(verb, pattern, @mws, handler)
  proc name*(r: Router, pattern: string, mws: openArray[Middleware], handler: SyncHandler) =
    r.addRoute(verb, pattern, @mws, toHandler(handler))

defineVerb(get, "GET")
defineVerb(post, "POST")
defineVerb(put, "PUT")
defineVerb(patch, "PATCH")
defineVerb(delete, "DELETE")
defineVerb(head, "HEAD")
defineVerb(options, "OPTIONS")
defineVerb(all, "*")

proc insert(c: Compiled, order: int, meth, pattern: string,
            mws: seq[Middleware], handler: Handler) =
  let segs = splitPath(pattern)
  var node = c.root
  var route = Route(order: order, pattern: "/" & segs.join("/"), mws: mws, handler: handler)
  for i, s in segs:
    if s[0] == '*':
      if i != segs.high:
        raise newException(ValueError, "'*' must be the last segment: " & pattern)
      route.paramNames.add(if s.len > 1: s[1 .. ^1] else: "*")
      if meth in node.wildcards:
        raise newException(ValueError, "duplicate route " & meth & " " & pattern)
      node.wildcards[meth] = route
      return
    elif s[0] == ':':
      if s.len == 1: raise newException(ValueError, "unnamed parameter: " & pattern)
      route.paramNames.add s[1 .. ^1]
      if node.param.isNil: node.param = Node()
      node = node.param
    else:
      if s notin node.statics: node.statics[s] = Node()
      node = node.statics[s]
  if meth in node.routes:
    raise newException(ValueError, "duplicate route " & meth & " " & pattern)
  node.routes[meth] = route

proc flatten(c: Compiled, r: Router, base: string, order: var int, depth: int) =
  if depth > 16: raise newException(ValueError, "routers nested too deeply (cycle?)")
  for layer in r.layers:
    inc order
    case layer.kind
    of lkUse:
      c.uses.add ScopedMw(order: order, prefix: splitPath(base & "/" & layer.usePrefix),
                          mw: layer.mw)
    of lkRoute:
      c.insert(order, layer.meth, base & "/" & layer.pattern, layer.mws, layer.handler)
    of lkMount:
      c.flatten(layer.child, base & "/" & layer.mountPrefix, order, depth + 1)

proc compile*(r: Router): Compiled =
  result = Compiled(root: Node())
  var order = 0
  result.flatten(r, "", order, 0)

proc pick(routes: Table[string, Route], meth: string): Route =
  result = routes.getOrDefault(meth)
  if result.isNil and meth == "HEAD": result = routes.getOrDefault("GET")
  if result.isNil: result = routes.getOrDefault("*")

proc find(node: Node, segs: seq[string], i: int, meth: string,
          m: var Match, allowed: var seq[string]): bool =
  ## static beats `:param` beats `*wildcard`, with backtracking.
  if i == segs.len:
    let r = pick(node.routes, meth)
    if r != nil:
      m.route = r
      return true
    for k in node.routes.keys: allowed.add k
  else:
    let child = node.statics.getOrDefault(segs[i])
    if child != nil and find(child, segs, i + 1, meth, m, allowed): return true
    if node.param != nil:
      m.values.add segs[i]
      if find(node.param, segs, i + 1, meth, m, allowed): return true
      discard m.values.pop()
  if node.wildcards.len > 0:
    let r = pick(node.wildcards, meth)
    if r != nil:
      m.route = r
      m.values.add segs[i .. ^1].join("/")
      return true
    for k in node.wildcards.keys: allowed.add k

proc applies(s: ScopedMw, segs: seq[string]): bool =
  if s.prefix.len > segs.len: return false
  for i, p in s.prefix:
    if p[0] != ':' and p != segs[i]: return false
  true

proc runChain(chain: seq[(int, Middleware)], last: Handler, i: int,
              req: Request, res: Response): Future[void] =
  if i >= chain.len: return last(req, res)
  var called = false
  let next: Next = proc (): Future[void] =
    if called: raise newException(ValueError, "next() called twice")
    called = true
    runChain(chain, last, i + 1, req, res)
  req.mountDepth = chain[i][0]
  chain[i][1](req, res, next)

proc fallback(allowed: seq[string]): Handler =
  result = toHandler(proc (req: Request, res: Response) =
    if allowed.len == 0:
      raise newHttpError(404, "Cannot " & req.meth & " " & req.path)
    var methods = allowed
    if "GET" in methods: methods.add "HEAD"
    methods.add "OPTIONS"
    methods.sort()
    var unique: seq[string]
    for m in methods:
      if m notin unique: unique.add m
    res.set("Allow", unique.join(", "))
    if req.meth == "OPTIONS": res.status(204).finish()
    else: raise newHttpError(405, "Method Not Allowed"))

proc dispatch*(c: Compiled, req: Request, res: Response): Future[void] =
  var m: Match
  var allowed: seq[string]
  let found = find(c.root, req.segments, 0, req.meth, m, allowed)
  var order = high(int)
  var last: Handler
  if found:
    order = m.route.order
    for i, name in m.route.paramNames:
      req.params.add(name, m.values[i])
    last = m.route.handler
  else:
    last = fallback(allowed)
  # As in Express, a route only sees middleware registered before it.
  var chain: seq[(int, Middleware)]
  for s in c.uses:
    if s.order < order and s.applies(req.segments):
      chain.add (s.prefix.len, s.mw)
  if found:
    for mw in m.route.mws: chain.add (0, mw)
  if chain.len == 0: return last(req, res)
  runChain(chain, last, 0, req, res)
