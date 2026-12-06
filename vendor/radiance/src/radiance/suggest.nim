## "Did you mean ...?" helpers.

import std/[editdistance, strutils, algorithm]

proc swapped(a, b: string): bool =
  ## True when `b` is `a` with one pair of neighbouring letters exchanged.
  if a.len != b.len: return false
  var i = 0
  while i < a.len and a[i] == b[i]: inc i
  i + 1 < a.len and a[i] == b[i+1] and a[i+1] == b[i] and a[i+2 .. ^1] == b[i+2 .. ^1]

proc closest*(wanted: string, candidates: openArray[string], limit = 3): seq[string] =
  ## Candidates that look like typos of `wanted`, best first.
  let w = wanted.toLowerAscii
  var scored: seq[(int, string)]
  for c in candidates:
    let l = c.toLowerAscii
    let d = editDistance(w, l)
    let near = d <= max(1, w.len div 3) or swapped(w, l) or
      (w.len >= 3 and (l.startsWith(w) or w.startsWith(l) and l.len >= 3)) or
      l.replace("_", "") == w.replace("_", "")
    if near: scored.add (d, c)
  scored.sort()
  for (_, c) in scored:
    if c notin result: result.add c
    if result.len == limit: break

proc didYouMean*(wanted: string, candidates: openArray[string]): string =
  let m = closest(wanted, candidates)
  if m.len == 0: return ""
  var quoted: seq[string]
  for c in m: quoted.add "\"" & c & "\""
  "Did you mean " & quoted.join(" or ") & "?"
