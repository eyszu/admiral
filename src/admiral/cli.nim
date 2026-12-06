## Command line options.

import std/[strutils, os, net]
import radiance

type
  Preset* = object
    name*: string
    config*: Config

  Options* = object
    port*: int
    host*: string
    password*: string           ## access password for Admiral itself
    insecureNoPassword*: bool
    readOnly*: bool
    secureCookie*: bool
    sessionMinutes*: int
    queryTimeout*: int          ## seconds, 0 = none
    maxUploadMb*: int
    maxRows*: int               ## most rows the SQL editor returns
    allowServers*: seq[string]  ## "host" or "host:port"; empty = any
    allowHosts*: seq[string]    ## extra accepted HTTP Host names
    presets*: seq[Preset]
    theme*: string
    quiet*: bool

const version* = "0.1.0"

const usage* = """
Admiral """ & version & """ - web database manager for PostgreSQL, MySQL and MariaDB

Usage: admiral [options]          (options take --name:value, --name=value or --name value)

  --port:N               port to serve on (default 8080)
  --host:ADDR            address to listen on (default 127.0.0.1)
  --password:TEXT        password required to open Admiral (or ADMIRAL_PASSWORD)
  --password-file:PATH   read that password from a file
  --insecure-no-password allow a non-local --host without a password
  --read-only            allow browsing, queries and exports; block changes
  --session-timeout:MIN  idle minutes before a session ends (default 30)
  --query-timeout:SEC    cancel statements after this long (default 60, 0 = never)
  --max-upload:MB        largest import file (default 64)
  --max-rows:N           most rows shown by the SQL editor (default 1000)
  --allow-server:HOST[:PORT]  only allow these database servers (repeatable)
  --allow-host:NAME      accept this HTTP Host name too, e.g. behind a proxy (repeatable)
  --server:NAME=URL      preset connection on the login page (repeatable)
  --secure-cookie        mark the session cookie Secure (when served over HTTPS)
  --theme:NAME           default theme: auto, light, dark or dusk
  --quiet                no request or start-up messages
  --help, --version
"""

type CliError* = object of CatchableError

proc isLoopback*(host: string): bool =
  host in ["127.0.0.1", "::1", "localhost"] or
    (host.startsWith("127.") and isIpAddress(host))

proc number(name, v: string, lo, hi: int): int =
  try: result = parseInt(v)
  except ValueError:
    raise newException(CliError, "--" & name & " needs a number, got \"" & v & "\"")
  if result < lo or result > hi:
    raise newException(CliError, "--" & name & " must be between " & $lo & " and " & $hi)

proc parseOptions*(args: seq[string]): Options =
  result = Options(port: 8080, host: "127.0.0.1", sessionMinutes: 30,
                   queryTimeout: 60, maxUploadMb: 64, maxRows: 1000, theme: "auto",
                   password: getEnv("ADMIRAL_PASSWORD"))
  const flags = ["insecure-no-password", "read-only", "secure-cookie", "quiet",
                 "help", "version"]
  var i = 0
  while i < args.len:
    let a = args[i]
    inc i
    if not a.startsWith("-"):
      raise newException(CliError, "unexpected argument \"" & a & "\"")
    var name = a.strip(trailing = false, chars = {'-'})
    var value = ""
    var hasValue = false
    var cut = -1
    for j, ch in name:
      if ch in {':', '='}:
        cut = j
        break
    if cut >= 0:
      value = name[cut + 1 .. ^1]
      name = name[0 ..< cut]
      hasValue = true
    if name == "p": name = "port"
    if name == "h": name = "help"
    if name in flags:
      if hasValue: raise newException(CliError, "--" & name & " takes no value")
    elif not hasValue:
      if i >= args.len or args[i].startsWith("--"):
        raise newException(CliError, "--" & name & " needs a value")
      value = args[i]
      inc i
    case name
    of "port": result.port = number(name, value, 1, 65535)
    of "host": result.host = value
    of "password": result.password = value
    of "password-file":
      try: result.password = readFile(value).strip(chars = {'\r', '\n'})
      except IOError: raise newException(CliError, "cannot read " & value)
    of "insecure-no-password": result.insecureNoPassword = true
    of "read-only": result.readOnly = true
    of "secure-cookie": result.secureCookie = true
    of "session-timeout": result.sessionMinutes = number(name, value, 1, 10080)
    of "query-timeout": result.queryTimeout = number(name, value, 0, 86400)
    of "max-upload": result.maxUploadMb = number(name, value, 1, 1024)
    of "max-rows": result.maxRows = number(name, value, 1, 100_000)
    of "allow-server": result.allowServers.add value.toLowerAscii
    of "allow-host": result.allowHosts.add value.toLowerAscii
    of "server":
      let eq = value.find('=')
      if eq <= 0 or "://" notin value[eq .. ^1]:
        raise newException(CliError, "--server needs NAME=URL")
      try:
        result.presets.add Preset(name: value[0 ..< eq], config: parseConfig(value[eq + 1 .. ^1]))
      except SqlError as e:
        raise newException(CliError, "--server " & value[0 ..< eq] & ": " & (ref SqlError)(e).summary)
    of "theme":
      if value notin ["auto", "light", "dark", "dusk"]:
        raise newException(CliError, "--theme must be auto, light, dark or dusk")
      result.theme = value
    of "quiet": result.quiet = true
    of "help":
      echo usage
      quit 0
    of "version":
      echo version
      quit 0
    else:
      raise newException(CliError, "unknown option --" & name & " (see --help)")
  if not isLoopback(result.host) and result.password.len == 0 and
     not result.insecureNoPassword:
    raise newException(CliError,
      "refusing to listen on " & result.host & " without a password.\n" &
      "Set --password (or ADMIRAL_PASSWORD), or pass --insecure-no-password.")
  if result.presets.len > 0 and result.password.len == 0 and not isLoopback(result.host):
    raise newException(CliError, "--server presets hold credentials; set --password too")
