## Alchemist: a small, fully asynchronous web framework with an Express feel.
##
## .. code-block:: nim
##   import alchemist
##
##   let app = newApp()
##   app.get("/", proc (req: Request, res: Response) =
##     res.send("Hello, world"))
##   app.listen(3000)

import std/[asyncdispatch, json, nativesockets]
import alchemist/[types, router, server, middleware, multipart]

export asyncdispatch, json, Port
export types except newResponse, complete, isTruncated, setUpload, discardTemp
export router except compile, dispatch, Compiled, splitPath, addRoute
export server, middleware
export multipart.multipart
