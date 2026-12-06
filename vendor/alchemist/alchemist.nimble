# Package
version     = "0.2.0"
author      = "Alchemist authors"
description = "Express style, fully async web microframework"
license     = "MIT"
srcDir      = "src"

# Dependencies
requires "nim >= 2.0.0"

task test, "Run the test suite":
  exec "nim c -r --hints:off tests/test_all.nim"
  exec "nim c -r --hints:off tests/test_multipart.nim"
