## A small SQL lexer used for placeholder handling.

import std/[strutils, unicode]
import errors

type
  Dialect* = object
    mysql*: bool
    noBackslashEscapes*: bool

  Prepared* = object
    text*: string            ## the statement to send
    count*: int              ## number of parameters it expects, -1 if unknown
    edits: seq[(int, int)]   ## (byte offset in `text`, bytes added there)

const identChars = {'a'..'z', 'A'..'Z', '0'..'9', '_', '$', '\x80'..'\xff'}

proc skipQuoted(s: string, i: int, quote: char, backslash: bool): int =
  ## Returns the index just past the closing quote (or s.len).
  var j = i + 1
  while j < s.len:
    if backslash and s[j] == '\\': j += 2
    elif s[j] == quote:
      if j + 1 < s.len and s[j+1] == quote: j += 2
      else: return j + 1
    else: inc j
  s.len

proc skipNoise(s: string, i: int, d: Dialect): int =
  ## If a string, quoted identifier or comment starts at `i`, returns the index
  ## after it; otherwise returns `i`.
  let c = s[i]
  let next = if i + 1 < s.len: s[i+1] else: '\0'
  case c
  of '\'':
    var backslash = d.mysql and not d.noBackslashEscapes
    if not d.mysql and i > 0 and s[i-1] in {'e', 'E'} and
       (i < 2 or s[i-2] notin identChars):
      backslash = true
    return skipQuoted(s, i, '\'', backslash)
  of '"':
    return skipQuoted(s, i, '"', d.mysql and not d.noBackslashEscapes)
  of '`':
    if d.mysql: return skipQuoted(s, i, '`', false)
  of '-':
    if next == '-' and (not d.mysql or i + 2 >= s.len or s[i+2] <= ' '):
      let e = s.find('\n', i)
      return if e < 0: s.len else: e
  of '#':
    if d.mysql:
      let e = s.find('\n', i)
      return if e < 0: s.len else: e
  of '/':
    if next == '*':
      var depth = 1
      var j = i + 2
      while j + 1 < s.len:
        if s[j] == '*' and s[j+1] == '/':
          dec depth
          j += 2
          if depth == 0: return j
        elif not d.mysql and s[j] == '/' and s[j+1] == '*':
          inc depth
          j += 2
        else: inc j
      return s.len
  of '$':
    if not d.mysql and (i == 0 or s[i-1] notin identChars):
      var j = i + 1
      if j < s.len and s[j] notin Digits:
        while j < s.len and s[j] in identChars - {'$'}: inc j
        if j < s.len and s[j] == '$':
          let tag = s[i .. j]
          let e = s.find(tag, j + 1)
          return if e < 0: s.len else: e + tag.len
  else: discard
  i

proc hasNumbered(s: string, d: Dialect): int =
  ## Highest `$n` outside strings and comments, 0 if there is none.
  var i = 0
  while i < s.len:
    let j = skipNoise(s, i, d)
    if j > i:
      i = j
      continue
    if s[i] == '$' and i + 1 < s.len and s[i+1] in Digits and
       (i == 0 or s[i-1] notin identChars):
      var k = i + 1
      var n = 0
      while k < s.len and s[k] in Digits:
        if n < 100_000: n = n * 10 + ord(s[k]) - ord('0')
        inc k
      result = max(result, n)
      i = k
    else: inc i

proc prepareSql*(sql: string, d: Dialect): Prepared =
  ## MySQL/MariaDB: counts `?`. PostgreSQL: keeps `$n` statements as they are;
  ## otherwise rewrites `?` to `$1, $2, ...` and `??` to a literal `?`.
  if d.mysql:
    result.text = sql
    # Executable comments contain live SQL; let the server count instead.
    if "/*!" in sql or "/*M!" in sql: 
      result.count = -1
      return
    var i = 0
    while i < sql.len:
      let j = skipNoise(sql, i, d)
      if j > i:
        i = j
        continue
      if sql[i] == '?': inc result.count
      inc i
    return
  let numbered = hasNumbered(sql, d)
  if numbered > 0:
    result.text = sql
    result.count = numbered
    return
  if '?' notin sql:
    result.text = sql
    return
  var i = 0
  while i < sql.len:
    let j = skipNoise(sql, i, d)
    if j > i:
      result.text.add sql[i ..< j]
      i = j
    elif sql[i] == '?':
      if i + 1 < sql.len and sql[i+1] == '?':
        result.edits.add (result.text.len, -1)
        result.text.add '?'
        i += 2
      else:
        inc result.count
        let p = "$" & $result.count
        result.edits.add (result.text.len, p.len - 1)
        result.text.add p
        inc i
    else:
      result.text.add sql[i]
      inc i

proc originalPosition*(p: Prepared, original: string, position: int): int =
  ## Maps a 1-based character position in `p.text` back onto `original`.
  if position <= 0 or p.edits.len == 0: return position
  var byteOff = 0
  var chars = 1
  while byteOff < p.text.len and chars < position:
    byteOff += max(1, runeLenAt(p.text, byteOff))
    inc chars
  var orig = byteOff
  for (at, added) in p.edits:
    if at < byteOff: orig -= added
  orig = clamp(orig, 0, original.len)
  original[0 ..< orig].runeLen + 1

proc paramProblem*(sql: string, p: Prepared, given: int, d: Dialect): ref UsageError =
  ## An error if the number of parameters is wrong, otherwise nil.
  if p.count < 0 or p.count == given: return nil
  var hint = ""
  if d.mysql:
    hint = "Use one ? per value."
    if '$' in sql and p.count == 0:
      hint = "MySQL and MariaDB use ? placeholders, not $1."
  else:
    hint = "Use ? (or $1, $2, ...) once per value. Write ?? for the jsonb ? operator."
  if p.count < given and "'?'" in sql:
    hint = "Placeholders must not be quoted: write ? instead of '?'."
  let e = usageError("the statement expects " & $p.count & " parameter(s) but " &
                     $given & " were given", hint)
  e.sql = sql
  finalize(e)
  e
