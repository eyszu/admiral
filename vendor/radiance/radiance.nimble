version       = "0.1.0"
author        = "Radiance authors"
description   = "Fully async SQL driver for PostgreSQL, MySQL and MariaDB"
license       = "MIT"
srcDir        = "src"

requires "nim >= 2.0.0"

task test, "run unit and integration tests":
  exec "nim c -r --hints:off -d:ssl tests/tunit.nim"
  exec "nim c -r --hints:off -d:ssl tests/tintegration.nim"
