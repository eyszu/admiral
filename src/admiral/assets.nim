## The web interface, compiled into the binary.

const
  indexPage* = staticRead("../../web/index.html")
  files = {
    "app.css": (staticRead("../../web/app.css"), "text/css; charset=utf-8"),
    "util.js": (staticRead("../../web/util.js"), "text/javascript; charset=utf-8"),
    "app.js": (staticRead("../../web/app.js"), "text/javascript; charset=utf-8"),
    "grid.js": (staticRead("../../web/grid.js"), "text/javascript; charset=utf-8"),
    "editor.js": (staticRead("../../web/editor.js"), "text/javascript; charset=utf-8"),
    "views.js": (staticRead("../../web/views.js"), "text/javascript; charset=utf-8"),
    "icon.svg": (staticRead("../../web/icon.svg"), "image/svg+xml"),
  }

proc asset*(name: string): tuple[body, kind: string] =
  for (n, f) in files:
    if n == name: return (f[0], f[1])
