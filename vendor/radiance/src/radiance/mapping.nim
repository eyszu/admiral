## Maps rows onto Nim objects: `row.to(User)`.

import std/[options, strutils]
import errors, values, result, suggest

proc normalized(s: string): string = s.replace("_", "").toLowerAscii

proc fieldColumn(row: Row, field: string): int =
  result = row.find(field)
  if result < 0:
    let want = normalized(field)
    for i, c in row.meta.list:
      if normalized(c.name) == want: return i

proc fill[T: object | tuple](row: Row, obj: var T) =
  mixin convert
  for fieldName, value in fieldPairs(obj):
    let i = fieldColumn(row, fieldName)
    if i >= 0:
      convert(row.values[i], "column \"" & row.meta.list[i].name & "\" into " &
              $T & "." & fieldName & ": ", value)
    else:
      when value isnot Option:
        let cols = row.columns
        var hint = didYouMean(fieldName, cols)
        if hint.len > 0: hint.add " "
        hint.add "Available columns: " & cols.join(", ") &
                 ". Select it, alias it (AS " & fieldName & "), or make the field an Option."
        raise decodeError("no column for field " & $T & "." & fieldName, hint)

proc to*[T](row: Row, t: typedesc[T]): T =
  ## Field names match column names, ignoring case and underscores, so
  ## `createdAt` reads `created_at`. Extra columns are ignored.
  when T is ref:
    new(result)
    fill(row, result[])
  else:
    fill(row, result)

proc to*[T](res: ResultSet, t: typedesc[T]): seq[T] =
  mixin to
  for row in res.rows: result.add row.to(T)
