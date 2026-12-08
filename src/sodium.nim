## The few libsodium calls keeper needs, linked statically (scripts/sodium.sh builds
## the library). No cryptographic primitive is implemented here.

import std/os

const SodiumLib = currentSourcePath.parentDir.parentDir / "target/sodium/lib/libsodium.a"
when not fileExists(SodiumLib):
  {.error: "missing " & SodiumLib & ": run scripts/sodium.sh".}
{.passL: SodiumLib.}

proc sodium_init(): cint {.importc, cdecl.}
proc randombytes_buf(buf: pointer, size: csize_t) {.importc, cdecl.}
proc sodium_memzero(p: pointer, len: csize_t) {.importc, cdecl.}
proc crypto_scalarmult_curve25519(q, n, p: ptr uint8): cint {.importc, cdecl.}
proc crypto_scalarmult_curve25519_base(q, n: ptr uint8): cint {.importc, cdecl.}
proc crypto_aead_chacha20poly1305_ietf_encrypt(c: ptr uint8, clen: ptr culonglong, m: ptr uint8, mlen: culonglong,
                                               ad: ptr uint8, adlen: culonglong, nsec: pointer,
                                               npub, k: ptr uint8): cint {.importc, cdecl.}
proc crypto_aead_chacha20poly1305_ietf_decrypt(m: ptr uint8, mlen: ptr culonglong, nsec: pointer,
                                               c: ptr uint8, clen: culonglong, ad: ptr uint8, adlen: culonglong,
                                               npub, k: ptr uint8): cint {.importc, cdecl.}
proc crypto_kdf_hkdf_sha256_extract(prk: ptr uint8, salt: ptr uint8, saltLen: csize_t,
                                    ikm: ptr uint8, ikmLen: csize_t): cint {.importc, cdecl.}
proc crypto_kdf_hkdf_sha256_expand(output: ptr uint8, outLen: csize_t, ctx: cstring, ctxLen: csize_t,
                                   prk: ptr uint8): cint {.importc, cdecl.}
proc crypto_auth_hmacsha256(output, input: ptr uint8, inLen: culonglong, key: ptr uint8): cint {.importc, cdecl.}
proc crypto_verify_32(x, y: ptr uint8): cint {.importc, cdecl.}
proc crypto_hash_sha256(output, input: ptr uint8, inLen: culonglong): cint {.importc, cdecl.}
proc crypto_pwhash_scryptsalsa208sha256_ll(passwd: ptr uint8, passwdlen: csize_t, salt: ptr uint8,
    saltlen: csize_t, N: uint64, r, p: uint32, buf: ptr uint8, buflen: csize_t): cint {.importc, cdecl.}
proc crypto_pwhash(output: ptr uint8, outLen: culonglong, passwd: cstring, passwdLen: culonglong,
                   salt: ptr uint8, opslimit: culonglong, memlimit: csize_t, alg: cint): cint {.importc, cdecl.}

type CryptoError* = object of ValueError

const
  Argon2id13 = 2.cint
  TagBytes* = 16

proc check(rc: cint, what: string) =
  if rc != 0: raise newException(CryptoError, what & " failed")

proc initSodium*() =
  if sodium_init() < 0: raise newException(CryptoError, "libsodium could not be initialised")

proc p(s: string): ptr uint8 =
  ## libsodium accepts NULL with a zero length; Nim's empty strings have no buffer.
  if s.len == 0: nil else: cast[ptr uint8](s[0].unsafeAddr)

proc randomBytes*(n: int): string =
  result = newString(n)
  if n > 0: randombytes_buf(result[0].addr, n.csize_t)

proc wipe*(s: var string) =
  if s.len > 0: sodium_memzero(s[0].addr, s.len.csize_t)
  s.setLen 0

proc x25519*(scalar, point: string): string =
  ## Fails on a low-order point (all-zero shared secret), as age requires.
  result = newString(32)
  check crypto_scalarmult_curve25519(p(result), p(scalar), p(point)), "X25519"

proc x25519Base*(scalar: string): string =
  result = newString(32)
  check crypto_scalarmult_curve25519_base(p(result), p(scalar)), "X25519"

proc seal*(key, nonce, plain: string, ad = ""): string =
  ## ChaCha20-Poly1305 (IETF, 12-byte nonce): ciphertext followed by the 16-byte tag.
  result = newString(plain.len + TagBytes)
  var n: culonglong
  check crypto_aead_chacha20poly1305_ietf_encrypt(p(result), n.addr, p(plain), plain.len.culonglong,
                                                  p(ad), ad.len.culonglong, nil, p(nonce), p(key)), "encryption"

proc open*(key, nonce, sealed: string, ad = ""): string =
  if sealed.len < TagBytes: raise newException(CryptoError, "ciphertext too short")
  result = newString(sealed.len - TagBytes)
  var n: culonglong
  if crypto_aead_chacha20poly1305_ietf_decrypt(p(result), n.addr, nil, p(sealed), sealed.len.culonglong,
                                               p(ad), ad.len.culonglong, p(nonce), p(key)) != 0:
    raise newException(CryptoError, "decryption failed (wrong key or damaged data)")

proc hkdf*(ikm, salt, info: string, size = 32): string =
  ## HKDF-SHA256 (RFC 5869).
  var prk = newString(32)
  check crypto_kdf_hkdf_sha256_extract(p(prk), p(salt), salt.len.csize_t, p(ikm), ikm.len.csize_t), "HKDF"
  result = newString(size)
  check crypto_kdf_hkdf_sha256_expand(p(result), size.csize_t, info.cstring, info.len.csize_t, p(prk)), "HKDF"
  prk.wipe

proc hmacSha256*(key, msg: string): string =
  ## `key` must be 32 bytes.
  doAssert key.len == 32
  result = newString(32)
  check crypto_auth_hmacsha256(p(result), p(msg), msg.len.culonglong, p(key)), "HMAC"

proc equal32*(a, b: string): bool =
  ## Constant time.
  a.len == 32 and b.len == 32 and crypto_verify_32(p(a), p(b)) == 0

proc sha256*(data: string): string =
  result = newString(32)
  check crypto_hash_sha256(p(result), p(data), data.len.culonglong), "SHA-256"

proc argon2id*(password, salt: string, ops: int, memMiB: int, size = 32): string =
  ## `salt` must be 16 bytes.
  doAssert salt.len == 16
  result = newString(size)
  if crypto_pwhash(p(result), size.culonglong, password.cstring, password.len.culonglong, p(salt),
                   ops.culonglong, (memMiB.csize_t shl 20), Argon2id13) != 0:
    raise newException(CryptoError, "argon2id failed (not enough memory?)")

proc scrypt*(password, salt: string, logN: int, r = 8, size = 32): string =
  ## scrypt with N = 2^logN and p = 1, as age uses it.
  result = newString(size)
  if crypto_pwhash_scryptsalsa208sha256_ll(p(password), password.len.csize_t, p(salt), salt.len.csize_t,
                                            1'u64 shl logN, r.uint32, 1, p(result), size.csize_t) != 0:
    raise newException(CryptoError, "scrypt failed (not enough memory?)")

