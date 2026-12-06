## Splits a SQL script into statements, understanding strings, comments,
## PostgreSQL dollar quotes and the MySQL client's DELIMITER command.

import std/strutils

type Statement* = object
  sql*: string
  line*: int            ## 1-based line in the script where it starts
  offset*: int          ## byte offset where it starts

const identChars = {'a'..'z', 'A'..'Z', '0'..'9', '_', '$', '\x80'..'\xff'}

proc quoted(s: string, i: int, q: char, backslash: bool): int =
  var j = i + 1
  while j < s.len:
    if backslash and s[j] == '\\': j += 2
    elif s[j] == q:
      if j + 1 < s.len and s[j+1] == q: j += 2
      else: return j + 1
    else: inc j
  s.len

proc comment(s: string, i: int, mysql: bool): int =
  ## End of a comment starting at `i`, or `i`.
  let n = if i + 1 < s.len: s[i+1] else: '\0'
  if (s[i] == '-' and n == '-' and (not mysql or i + 2 >= s.len or s[i+2] <= ' ')) or
     (mysql and s[i] == '#'):
    let e = s.find('\n', i)
    return if e < 0: s.len else: e
  if s[i] == '/' and n == '*':
    var depth = 1
    var j = i + 2
    while j + 1 < s.len:
      if s[j] == '*' and s[j+1] == '/':
        dec depth
        j += 2
        if depth == 0: return j
      elif not mysql and s[j] == '/' and s[j+1] == '*':
        inc depth
        j += 2
      else: inc j
    return s.len
  i

proc literalEnd(s: string, i: int, mysql: bool): int =
  case s[i]
  of '\'':
    var bs = mysql
    if not mysql and i > 0 and s[i-1] in {'e', 'E'} and (i < 2 or s[i-2] notin identChars):
      bs = true
    return quoted(s, i, '\'', bs)
  of '"': return quoted(s, i, '"', mysql)
  of '`':
    if mysql: return quoted(s, i, '`', false)
  of '$':
    if not mysql and (i == 0 or s[i-1] notin identChars):
      var j = i + 1
      if j < s.len and s[j] notin Digits:
        while j < s.len and s[j] in identChars - {'$'}: inc j
        if j < s.len and s[j] == '$':
          let tag = s[i .. j]
          let e = s.find(tag, j + 1)
          return if e < 0: s.len else: e + tag.len
  else: discard
  i

proc split*(script: string, mysql: bool): seq[Statement] =
  var delimiter = ";"
  var i = 0
  var start = -1              # first meaningful byte of the current statement
  var line = 1
  var startLine = 1
  var body = 0                # depth of BEGIN ATOMIC ... END (PostgreSQL)
  var counted = 0             # bytes whose newlines are already in `line`
  template lineAt(pos: int): int =
    while counted < pos:
      if script[counted] == '\n': inc line
      inc counted
    line
  template finish(stop: int) =
    if start >= 0:
      let sql = script[start ..< stop].strip(leading = false)
      if sql.len > 0: result.add Statement(sql: sql, line: startLine, offset: start)
    start = -1
    body = 0
  while i < script.len:
    if script[i] in Whitespace:
      inc i
      continue
    let c = comment(script, i, mysql)
    if c > i:
      # An executable comment is a statement in its own right.
      if mysql and start < 0 and i + 2 < script.len and script[i+1] == '*' and
         script[i+2] in {'!', 'M'}:
        start = i
        startLine = lineAt(i)
      i = c
      continue
    if mysql and start < 0 and cmpIgnoreCase(script.substr(i, i + 9), "delimiter ") == 0:
      var e = script.find('\n', i)
      if e < 0: e = script.len
      let d = script[i + 10 ..< e].strip
      if d.len > 0: delimiter = d
      i = e
      continue
    if script.continuesWith(delimiter, i) and body == 0:
      finish(i)
      i += delimiter.len
      continue
    if start < 0:
      start = i
      startLine = lineAt(i)
    let l = literalEnd(script, i, mysql)
    if l > i:
      i = l
    elif script[i] in identChars:
      var j = i
      while j < script.len and script[j] in identChars:
        if delimiter != ";" and script.continuesWith(delimiter, j): break
        inc j
      if j == i: inc j
      if not mysql:
        let word = script[i ..< j].toLowerAscii
        if word == "atomic" and script[start ..< i].toLowerAscii.strip.endsWith("begin"): body = 1
        elif body > 0 and word == "case": inc body
        elif body > 0 and word == "end": dec body
      i = j
    else:
      inc i
  finish(script.len)

proc firstWord*(sql: string, mysql: bool): string =
  ## The first keyword, skipping comments and parentheses.
  var i = 0
  while i < sql.len:
    if sql[i] in Whitespace or sql[i] == '(':
      inc i
      continue
    let c = comment(sql, i, mysql)
    if c > i:
      if mysql and i + 2 < sql.len and sql[i+1] == '*' and sql[i+2] in {'!', 'M'}: return "/*!"
      i = c
      continue
    var j = i
    while j < sql.len and sql[j] in Letters: inc j
    return sql[i ..< j].toLowerAscii
  ""
