## Admiral: a web database manager for PostgreSQL, MySQL and MariaDB.

import std/os
import admiral/[cli, api]

when isMainModule:
  try:
    serve(parseOptions(commandLineParams()))
  except CliError as e:
    stderr.writeLine "admiral: " & e.msg
    quit 2
  except OSError as e:
    stderr.writeLine "admiral: " & e.msg
    quit 1
