## The few OpenSSL primitives needed for authentication.

import std/openssl
import errors

type
  EvpMd = pointer
  EvpPkey = pointer
  EvpPkeyCtx = pointer

{.push cdecl, dynlib: DLLUtilName, importc.}
proc EVP_sha1(): EvpMd
proc EVP_sha256(): EvpMd
proc EVP_md5(): EvpMd
proc EVP_Digest(data: pointer, count: csize_t, md: pointer, size: ptr cuint,
                kind: EvpMd, engine: pointer): cint
proc HMAC(kind: EvpMd, key: pointer, keyLen: cint, data: pointer, n: csize_t,
          md: pointer, mdLen: ptr cuint): pointer
proc PKCS5_PBKDF2_HMAC(pass: cstring, passLen: cint, salt: pointer, saltLen: cint,
                       iterations: cint, digest: EvpMd, keyLen: cint,
                       output: pointer): cint
proc RAND_bytes(buf: pointer, num: cint): cint
proc BIO_new_mem_buf(buf: pointer, len: cint): pointer
proc BIO_free(bio: pointer): cint
proc PEM_read_bio_PUBKEY(bio: pointer, x, cb, u: pointer): EvpPkey
proc EVP_PKEY_free(key: EvpPkey)
proc EVP_PKEY_CTX_new(key: EvpPkey, engine: pointer): EvpPkeyCtx
proc EVP_PKEY_CTX_free(ctx: EvpPkeyCtx)
proc EVP_PKEY_encrypt_init(ctx: EvpPkeyCtx): cint
proc EVP_PKEY_CTX_ctrl_str(ctx: EvpPkeyCtx, name, value: cstring): cint
proc EVP_PKEY_encrypt(ctx: EvpPkeyCtx, output: pointer, outLen: ptr csize_t,
                      input: pointer, inLen: csize_t): cint
{.pop.}

proc data(s: string): pointer =
  if s.len == 0: cstring("").pointer else: unsafeAddr s[0]

proc digest(kind: EvpMd, s: string): string =
  var buf = newString(64)
  var size: cuint
  if EVP_Digest(data(s), csize_t(s.len), addr buf[0], addr size, kind, nil) != 1:
    raise authError("OpenSSL could not compute a digest",
                    "MD5 may be disabled (FIPS mode). Use SCRAM or caching_sha2_password.")
  buf.setLen(int(size))
  buf

proc sha1*(s: string): string = digest(EVP_sha1(), s)
proc sha256*(s: string): string = digest(EVP_sha256(), s)
proc md5*(s: string): string = digest(EVP_md5(), s)

proc hmacSha256*(key, msg: string): string =
  result = newString(32)
  var size: cuint
  if HMAC(EVP_sha256(), data(key), cint(key.len), data(msg), csize_t(msg.len),
          addr result[0], addr size) == nil:
    raise authError("OpenSSL HMAC failed")

proc pbkdf2Sha256*(password, salt: string, iterations: int): string =
  result = newString(32)
  if PKCS5_PBKDF2_HMAC(cstring(password), cint(password.len), data(salt),
      cint(salt.len), cint(iterations), EVP_sha256(), 32, addr result[0]) != 1:
    raise authError("OpenSSL PBKDF2 failed")

proc randomBytes*(n: int): string =
  result = newString(n)
  if n > 0 and RAND_bytes(addr result[0], cint(n)) != 1:
    raise authError("OpenSSL could not generate random bytes")

proc xorBytes*(a, b: string): string =
  ## XOR of `a` with `b` repeated as needed.
  result = newString(a.len)
  for i in 0 ..< a.len:
    result[i] = chr(ord(a[i]) xor ord(b[i mod b.len]))

proc rsaOaepEncrypt*(publicKeyPem, plain: string): string =
  let bio = BIO_new_mem_buf(data(publicKeyPem), cint(publicKeyPem.len))
  let key = if bio != nil: PEM_read_bio_PUBKEY(bio, nil, nil, nil) else: nil
  if bio != nil: discard BIO_free(bio)
  if key == nil:
    raise authError("the server's RSA public key could not be parsed")
  defer: EVP_PKEY_free(key)
  let ctx = EVP_PKEY_CTX_new(key, nil)
  if ctx == nil: raise authError("OpenSSL could not use the RSA public key")
  defer: EVP_PKEY_CTX_free(ctx)
  var outLen: csize_t
  if EVP_PKEY_encrypt_init(ctx) != 1 or
     EVP_PKEY_CTX_ctrl_str(ctx, "rsa_padding_mode", "oaep") <= 0 or
     EVP_PKEY_encrypt(ctx, nil, addr outLen, data(plain), csize_t(plain.len)) != 1:
    raise authError("RSA encryption of the password failed",
                    "The password may be too long for the server key. Use TLS instead.")
  result = newString(int(outLen))
  if EVP_PKEY_encrypt(ctx, addr result[0], addr outLen, data(plain),
                      csize_t(plain.len)) != 1:
    raise authError("RSA encryption of the password failed",
                    "The password may be too long for the server key. Use TLS instead.")
  result.setLen(int(outLen))
