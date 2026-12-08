## The age file format (age-encryption.org/v1): header with recipient stanzas, header
## HMAC, STREAM payload in 64 KiB chunks. Kits use the standard X25519 recipient, so any
## age implementation opens them with the identity. The identity itself is stored under
## age's standard passphrase stanza, `scrypt`. A caller may first stretch the passphrase with the
## stanza's own salt (`Prehash`): the file stays a standard one, its passphrase is then that result.
## All primitives come from libsodium.

import std/[strutils, base64]
import sodium

type
  AgeErrorKind* = enum
    aeHeader = "header failure", aeNoMatch = "no match", aeHmac = "HMAC failure",
    aePayload = "payload failure"

  AgeError* = object of ValueError
    kind*: AgeErrorKind

  Prehash* = proc (salt: string): string {.closure.}
    ## turns the stanza's 16-byte salt into the passphrase scrypt gets

  Stanza* = object
    args*: seq[string]       ## the first is the type
    body*: string

const
  Intro = "age-encryption.org/v1"
  ChunkSize = 64 * 1024
  X25519Label = "age-encryption.org/v1/X25519"
  RecipientHrp = "age"
  IdentityHrp = "age-secret-key-"
  ScryptLabel = "age-encryption.org/v1/scrypt"
  MaxLogN = 22                ## what age itself accepts by default
  DefaultLogN* = 20
    ## 1 GiB, a few seconds on a fast desktop: the PIN is only 20 bits if the master leaks

proc fail(kind: AgeErrorKind, msg: string) {.noreturn.} =
  var e = newException(AgeError, $kind & ": " & msg)
  e.kind = kind
  raise e

# ---------------------------------------------------------------- base64 (no padding, canonical)

const B64Chars = {'A'..'Z', 'a'..'z', '0'..'9', '+', '/'}

proc b64(s: string): string = base64.encode(s).strip(leading = false, chars = {'='})

proc unb64(s: string, kind = aeHeader): string =
  if not s.allCharsInSet(B64Chars) or s.len mod 4 == 1: fail kind, "invalid base64"
  let padded = s & repeat('=', (4 - s.len mod 4) mod 4)
  try: result = base64.decode(padded)
  except ValueError: fail kind, "invalid base64"
  if b64(result) != s: fail kind, "non-canonical base64"

# ---------------------------------------------------------------- bech32 (BIP 173, no length limit)

const Bech32Chars = "qpzry9x8gf2tvdw0s3jn54khce6mua7l"

proc polymod(values: seq[int]): int =
  const gen = [0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3]
  result = 1
  for v in values:
    let b = result shr 25
    result = ((result and 0x1ffffff) shl 5) xor v
    for i in 0 ..< 5:
      if ((b shr i) and 1) == 1: result = result xor gen[i]

proc hrpExpand(hrp: string): seq[int] =
  for c in hrp: result.add ord(c) shr 5
  result.add 0
  for c in hrp: result.add ord(c) and 31

proc convertBits(data: seq[int], frombits, tobits: int, pad: bool): seq[int] =
  var acc, bits = 0
  let maxv = (1 shl tobits) - 1
  for v in data:
    acc = (acc shl frombits) or v
    bits += frombits
    while bits >= tobits:
      bits -= tobits
      result.add (acc shr bits) and maxv
  if pad:
    if bits > 0: result.add (acc shl (tobits - bits)) and maxv
  elif bits >= frombits or ((acc shl (tobits - bits)) and maxv) != 0:
    raise newException(ValueError, "invalid bech32 padding")

proc bech32Encode*(hrp, data: string): string =
  var values: seq[int]
  for c in data: values.add ord(c)
  let d = convertBits(values, 8, 5, true)
  let pm = polymod(hrpExpand(hrp) & d & @[0, 0, 0, 0, 0, 0]) xor 1
  result = hrp & "1"
  for v in d: result.add Bech32Chars[v]
  for i in 0 ..< 6: result.add Bech32Chars[(pm shr (5 * (5 - i))) and 31]

proc bech32Decode*(s: string): (string, string) =
  ## (hrp, data). Mixed case is invalid.
  if s != s.toLowerAscii and s != s.toUpperAscii: raise newException(ValueError, "mixed-case bech32")
  let t = s.toLowerAscii
  let sep = t.rfind('1')
  if sep < 1 or sep + 7 > t.len: raise newException(ValueError, "invalid bech32")
  let hrp = t[0 ..< sep]
  var d: seq[int]
  for c in t[sep + 1 .. ^1]:
    let i = Bech32Chars.find(c)
    if i < 0: raise newException(ValueError, "invalid bech32 character")
    d.add i
  if polymod(hrpExpand(hrp) & d) != 1: raise newException(ValueError, "bad bech32 checksum")
  var data = ""
  for v in convertBits(d[0 ..< d.len - 6], 5, 8, false): data.add chr(v)
  (hrp, data)

# ---------------------------------------------------------------- keys

proc recipientOf*(secret: string): string =
  ## "age1…" of a 32-byte X25519 secret.
  bech32Encode(RecipientHrp, x25519Base(secret))

proc parseRecipient*(s: string): string =
  ## The 32-byte public key in "age1…".
  let (hrp, data) = try: bech32Decode(s)
                    except ValueError as e: raise newException(ValueError, "invalid recipient: " & e.msg)
  if hrp != RecipientHrp or data.len != 32 or s != s.toLowerAscii:
    raise newException(ValueError, "invalid recipient (expected age1...)")
  data

proc formatIdentity*(secret: string): string =
  bech32Encode(IdentityHrp, secret).toUpperAscii

proc parseIdentity*(s: string): string =
  ## The 32-byte secret in "AGE-SECRET-KEY-1…".
  let (hrp, data) = try: bech32Decode(s.strip)
                    except ValueError as e: raise newException(ValueError, "invalid identity: " & e.msg)
  if hrp != IdentityHrp or data.len != 32: raise newException(ValueError, "invalid identity")
  data

proc newIdentity*(): string = randomBytes(32)

# ---------------------------------------------------------------- header

proc isArg(s: string): bool =
  s.len > 0 and s.allCharsInSet({'\x21'..'\x7e'})

proc formatHeader(stanzas: seq[Stanza], fileKey: string): string =
  result = Intro & "\n"
  for st in stanzas:
    result.add "-> " & st.args.join(" ") & "\n"
    let body = b64(st.body)
    var i = 0
    while true:
      let line = body[i ..< min(i + 64, body.len)]
      result.add line & "\n"
      i += 64
      if line.len < 64: break
  result.add "---"
  let mac = hmacSha256(hkdf(fileKey, "", "header"), result)
  result.add " " & b64(mac) & "\n"

proc parseHeader*(data: string): (seq[Stanza], string, string, int) =
  ## (stanzas, the header up to and including "---", the MAC, offset of the payload)
  var pos = 0
  proc nextLine(): string =
    let nl = data.find('\n', pos)
    if nl < 0: fail aeHeader, "unexpected end of header"
    result = data[pos ..< nl]
    pos = nl + 1
  if nextLine() != Intro: fail aeHeader, "not an age v1 file"
  var stanzas: seq[Stanza]
  while true:
    let start = pos
    let line = nextLine()
    if line.startsWith("--- "):
      let mac = unb64(line[4 .. ^1])
      if mac.len != 32: fail aeHeader, "bad MAC length"
      return (stanzas, data[0 ..< start + 3], mac, pos)
    if not line.startsWith("-> "): fail aeHeader, "malformed stanza"
    let args = line[3 .. ^1].split(' ')
    for a in args:
      if not a.isArg: fail aeHeader, "malformed stanza argument"
    var body = ""
    while true:
      let b = nextLine()
      if b.len > 64: fail aeHeader, "stanza line too long"
      body.add b
      if b.len < 64: break
    stanzas.add Stanza(args: args, body: unb64(body))

# ---------------------------------------------------------------- STREAM

proc chunkNonce(counter: int, last: bool): string =
  result = newString(12)
  var c = counter
  for i in countdown(10, 0):
    result[i] = chr(c and 0xff)
    c = c shr 8
  result[11] = (if last: '\x01' else: '\x00')

proc encryptPayload(fileKey, plain: string): string =
  let nonce = randomBytes(16)
  var key = hkdf(fileKey, nonce, "payload")
  result = nonce
  var i, counter = 0
  while true:
    let n = min(ChunkSize, plain.len - i)
    let last = i + n >= plain.len
    result.add seal(key, chunkNonce(counter, last), plain[i ..< i + n])
    i += n
    inc counter
    if last: break
  key.wipe

proc decryptPayload*(fileKey, data: string, plain: var string): string =
  ## Decrypts into `plain` as far as it goes; returns "" or why it stopped.
  if data.len < 16: return "missing nonce"
  var key = hkdf(fileKey, data[0 ..< 16], "payload")
  defer: key.wipe
  var pos = 16
  var counter = 0
  while true:
    let remaining = data.len - pos
    if remaining == 0: return "missing final chunk"
    let n = min(remaining, ChunkSize + TagBytes)
    if n < TagBytes: return "truncated chunk"
    let last = pos + n == data.len
    let chunk = try: open(key, chunkNonce(counter, last), data[pos ..< pos + n])
                except CryptoError: return "chunk " & $counter & " does not decrypt"
    if last and chunk.len == 0 and counter > 0: return "empty final chunk"
    plain.add chunk
    pos += n
    inc counter
    if last: return ""

# ---------------------------------------------------------------- X25519 recipient

proc wrapX25519(recipient, fileKey: string): Stanza =
  var eph = randomBytes(32)
  let share = x25519Base(eph)
  var shared = x25519(eph, recipient)
  var wrapKey = hkdf(shared, share & recipient, X25519Label)
  result = Stanza(args: @["X25519", b64(share)], body: seal(wrapKey, newString(12), fileKey))
  eph.wipe; shared.wipe; wrapKey.wipe

proc unwrapX25519(st: Stanza, secret: string): string =
  ## The file key, or "" when the stanza is not for this identity.
  if st.args.len != 2: fail aeHeader, "malformed X25519 stanza"
  let share = unb64(st.args[1])
  if share.len != 32: fail aeHeader, "malformed X25519 share"
  if st.body.len != 32: fail aeHeader, "malformed X25519 body"
  var shared = try: x25519(secret, share)
               except CryptoError: fail aeHeader, "low-order X25519 share"
  var wrapKey = hkdf(shared, share & x25519Base(secret), X25519Label)
  defer:
    shared.wipe
    wrapKey.wipe
  try: open(wrapKey, newString(12), st.body)
  except CryptoError: ""

# ---------------------------------------------------------------- passphrase stanzas

proc parseCount(s: string, max: int): int =
  ## Decimal, no sign, no leading zero.
  if s.len == 0 or s.len > 5 or not s.allCharsInSet(Digits) or (s.len > 1 and s[0] == '0'):
    fail aeHeader, "malformed passphrase stanza parameter"
  result = parseInt(s)
  if result < 1 or result > max: fail aeHeader, "passphrase stanza parameter out of range"

proc wrapScrypt(pass: Prehash, fileKey: string, logN: int): Stanza =
  let salt = randomBytes(16)
  var passphrase = pass(salt)
  defer: passphrase.wipe
  var key = scrypt(passphrase, ScryptLabel & salt, logN)
  result = Stanza(args: @["scrypt", b64(salt), $logN], body: seal(key, newString(12), fileKey))
  key.wipe

proc unwrapScrypt(st: Stanza, pass: Prehash): string =
  if st.args.len != 3: fail aeHeader, "malformed scrypt stanza"
  let salt = unb64(st.args[1])
  if salt.len != 16: fail aeHeader, "malformed scrypt salt"
  let logN = parseCount(st.args[2], MaxLogN)
  if st.body.len != 32: fail aeHeader, "malformed scrypt body"
  var passphrase = pass(salt)
  defer: passphrase.wipe
  var key = scrypt(passphrase, ScryptLabel & salt, logN)
  defer: key.wipe
  try: open(key, newString(12), st.body)
  except CryptoError: ""

# ---------------------------------------------------------------- files

proc finish(data: string, stanzas: seq[Stanza], header, mac: string, offset: int, fileKey: var string,
            plain: var string) =
  defer: fileKey.wipe
  if data.len - offset < 16: fail aeHeader, "missing payload nonce"
  if not equal32(hmacSha256(hkdf(fileKey, "", "header"), header), mac): fail aeHmac, "header MAC mismatch"
  let why = decryptPayload(fileKey, data[offset .. ^1], plain)
  if why.len > 0: fail aePayload, why

proc encrypt*(recipient, plain: string): string =
  ## `recipient`: the 32-byte key (parseRecipient).
  var fileKey = randomBytes(16)
  defer: fileKey.wipe
  formatHeader(@[wrapX25519(recipient, fileKey)], fileKey) & encryptPayload(fileKey, plain)

proc decryptInto*(secret, data: string, plain: var string) =
  ## With an X25519 identity. `plain` gets whatever decrypted before an error.
  let (stanzas, header, mac, offset) = parseHeader(data)
  var fileKey = ""
  for st in stanzas:
    if st.args[0] == "scrypt" and stanzas.len > 1: fail aeHeader, "scrypt stanza must be alone"
  for st in stanzas:
    if st.args[0] == "X25519":
      fileKey = unwrapX25519(st, secret)
      if fileKey.len > 0: break
  if fileKey.len == 0: fail aeNoMatch, "not encrypted to this identity"
  if fileKey.len != 16: fail aeHeader, "bad file key length"
  finish(data, stanzas, header, mac, offset, fileKey, plain)

proc decrypt*(secret, data: string): string =
  decryptInto(secret, data, result)

proc constant(passphrase: string): Prehash =
  ## A fresh copy each time: the caller wipes it, and a literal must not be written to.
  result = proc (salt: string): string =
    result = newStringOfCap(passphrase.len)
    result.add passphrase

proc encryptWithPassphrase*(pass: Prehash, plain: string, logN = DefaultLogN): string =
  ## age's scrypt stanza, its passphrase `pass(salt)`.
  var fileKey = randomBytes(16)
  defer: fileKey.wipe
  formatHeader(@[wrapScrypt(pass, fileKey, logN)], fileKey) & encryptPayload(fileKey, plain)

proc encryptWithPassphrase*(passphrase, plain: string, logN = DefaultLogN): string =
  ## age's scrypt stanza: `age -d` opens it with the same passphrase.
  encryptWithPassphrase(constant(passphrase), plain, logN)

proc decryptWithPassphraseInto*(pass: Prehash, data: string, plain: var string) =
  ## Raises AgeError(aeNoMatch) on a wrong passphrase. `plain` gets whatever decrypted before
  ## an error.
  let (stanzas, header, mac, offset) = parseHeader(data)
  for st in stanzas:
    if st.args[0] == "scrypt" and stanzas.len > 1: fail aeHeader, "scrypt stanza must be alone"
  if stanzas.len != 1 or stanzas[0].args[0] != "scrypt": fail aeNoMatch, "not a passphrase-encrypted file"
  var fileKey = unwrapScrypt(stanzas[0], pass)
  if fileKey.len == 0: fail aeNoMatch, "wrong passphrase"
  if fileKey.len != 16: fail aeHeader, "bad file key length"
  finish(data, stanzas, header, mac, offset, fileKey, plain)

proc decryptWithPassphraseInto*(passphrase, data: string, plain: var string) =
  decryptWithPassphraseInto(constant(passphrase), data, plain)

proc decryptWithPassphrase*(pass: Prehash, data: string): string =
  ## Raises AgeError(aeNoMatch) on a wrong passphrase.
  decryptWithPassphraseInto(pass, data, result)

proc decryptWithPassphrase*(passphrase, data: string): string =
  decryptWithPassphraseInto(constant(passphrase), data, result)
