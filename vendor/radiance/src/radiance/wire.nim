## Bounds-checked readers and writers for the two wire protocols.

import errors

type Reader* = object
  data*: string
  pos*: int

proc protocolError*(what: string): ref ConnectionError =
  connectionError("malformed reply from the server (" & what & ")",
    "Check that the host and port really belong to this kind of database.")

proc reader*(data: sink string, pos = 0): Reader = Reader(data: data, pos: pos)
proc left*(r: Reader): int = r.data.len - r.pos

proc need(r: Reader, n: int) =
  if n < 0 or n > r.data.len - r.pos: raise protocolError("truncated packet")

proc bytes*(r: var Reader, n: int): string =
  r.need(n)
  result = r.data[r.pos ..< r.pos + n]
  r.pos += n

proc rest*(r: var Reader): string = r.bytes(r.left)
proc skip*(r: var Reader, n: int) =
  r.need(n)
  r.pos += n

proc u8*(r: var Reader): int =
  r.need(1)
  result = ord(r.data[r.pos])
  inc r.pos

proc le*(r: var Reader, n: int): uint64 =
  ## Little-endian integer of `n` bytes (MySQL).
  r.need(n)
  for i in 0 ..< n:
    result = result or (uint64(ord(r.data[r.pos + i])) shl (8 * i))
  r.pos += n

proc be*(r: var Reader, n: int): uint64 =
  ## Big-endian integer of `n` bytes (PostgreSQL).
  r.need(n)
  for i in 0 ..< n:
    result = (result shl 8) or uint64(ord(r.data[r.pos + i]))
  r.pos += n

proc i16be*(r: var Reader): int = int(cast[int16](uint16(r.be(2))))
proc i32be*(r: var Reader): int = int(cast[int32](uint32(r.be(4))))

proc cstr*(r: var Reader): string =
  var i = r.pos
  while i < r.data.len and r.data[i] != '\0': inc i
  if i >= r.data.len: raise protocolError("unterminated string")
  result = r.data[r.pos ..< i]
  r.pos = i + 1

proc lenenc*(r: var Reader): uint64 =
  let first = r.u8
  case first
  of 0xfc: r.le(2)
  of 0xfd: r.le(3)
  of 0xfe: r.le(8)
  of 0xfb, 0xff: raise protocolError("unexpected length marker")
  else: uint64(first)

proc lenencStr*(r: var Reader): string =
  let n = r.lenenc
  if n > uint64(r.left): raise protocolError("string longer than packet")
  r.bytes(int(n))

# --- writing ----------------------------------------------------------------

proc addLe*(s: var string, v: uint64, n: int) =
  for i in 0 ..< n: s.add chr(int((v shr (8 * i)) and 0xff))

proc addBe*(s: var string, v: uint64, n: int) =
  for i in countdown(n - 1, 0): s.add chr(int((v shr (8 * i)) and 0xff))

proc addCstr*(s: var string, v: string) =
  s.add v
  s.add '\0'

proc addLenenc*(s: var string, v: uint64) =
  if v < 251: s.add chr(int(v))
  elif v <= 0xffff'u64:
    s.add '\xfc'
    s.addLe(v, 2)
  elif v <= 0xffffff'u64:
    s.add '\xfd'
    s.addLe(v, 3)
  else:
    s.add '\xfe'
    s.addLe(v, 8)
