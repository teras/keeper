## The age format against the official test vectors (C2SP/CCTV, age/testdata; fetched by
## scripts/test.sh into target/age-testkit), and round trips of our own files.

import std/[os, strutils, unittest, tempfiles]
import sodium, agefile

initSodium()

type Vector = object
  name, expect, payload: string
  identities, passphrases: seq[string]
  skip: string
  data: string

proc readVector(path: string): Vector =
  let raw = readFile(path)
  let sep = raw.find("\n\n")
  result.name = path.extractFilename
  result.data = raw[sep + 2 .. ^1]
  for line in raw[0 ..< sep].splitLines:
    let i = line.find(": ")
    let (k, v) = (line[0 ..< i], line[i + 2 .. ^1])
    case k
    of "expect": result.expect = v
    of "payload": result.payload = v
    of "identity":
      if v.startsWith("AGE-SECRET-KEY-1"): result.identities.add v
      else: result.skip = "not an X25519 identity"
    of "armored": result.skip = "armored"
    of "compressed": result.skip = "compressed"
    of "passphrase": result.passphrases.add v

proc run(v: Vector): (string, string) =
  ## (outcome as the vectors name it, sha256 of the released plaintext)
  var plain = ""
  var outcome = "success"
  for pw in v.passphrases:
    try:
      decryptWithPassphraseInto(pw, v.data, plain)
    except AgeError as e:
      outcome = $e.kind
  for id in v.identities:
    plain = ""
    try:
      decryptInto(parseIdentity(id), v.data, plain)
      outcome = "success"
      break
    except AgeError as e:
      outcome = $e.kind
      if e.kind != aeNoMatch: break
  (outcome, sha256(plain).toHex.toLowerAscii)

suite "age test vectors":
  let dir = getEnv("AGE_TESTKIT", currentSourcePath.parentDir.parentDir / "target/age-testkit")
  test "vectors present":
    check dirExists(dir)
  var ran, skipped = 0
  for kind, path in walkDir(dir):
    if kind != pcFile: continue
    let v = readVector(path)
    if v.skip.len > 0 or v.identities.len + v.passphrases.len == 0:
      inc skipped
      continue
    inc ran
    test v.name:
      let (outcome, hash) = run(v)
      check outcome == v.expect
      if v.expect in ["success", "payload failure"]: check hash == v.payload
  test "enough vectors ran":
    echo "    ", ran, " vectors, ", skipped, " skipped (armor, zlib, ML-KEM)"
    check ran >= 65

suite "round trips":
  test "X25519, sizes around the chunk boundary":
    let secret = newIdentity()
    let recipient = parseRecipient(recipientOf(secret))
    for size in [0, 1, 65535, 65536, 65537, 2 * 65536, 200_000]:
      let plain = randomBytes(size)
      check decrypt(secret, encrypt(recipient, plain)) == plain

  test "wrong identity is no match":
    let a = newIdentity()
    let f = encrypt(parseRecipient(recipientOf(a)), "secret")
    expect AgeError:
      discard decrypt(newIdentity(), f)

  test "identity text round trip":
    let s = newIdentity()
    check parseIdentity(formatIdentity(s)) == s
    check formatIdentity(s).startsWith("AGE-SECRET-KEY-1")
    check recipientOf(s).startsWith("age1")

  test "scrypt passphrase":
    let f = encryptWithPassphrase("master123456", "AGE-SECRET-KEY-1X", 10)
    check decryptWithPassphrase("master123456", f) == "AGE-SECRET-KEY-1X"
    try:
      discard decryptWithPassphrase("master123457", f)
      check false
    except AgeError as e:
      check e.kind == aeNoMatch

  test "tampered payload":
    let s = newIdentity()
    var f = encrypt(parseRecipient(recipientOf(s)), "hello world")
    f[^3] = chr(ord(f[^3]) xor 1)
    try:
      discard decrypt(s, f)
      check false
    except AgeError as e:
      check e.kind == aePayload

suite "the age tool":
  # both ways, sizes across the chunk boundary; skipped where age is not installed
  test "age encrypts, we decrypt; we encrypt, age decrypts":
    if findExe("age").len == 0 or findExe("age-keygen").len == 0: skip()
    else:
      let dir = createTempDir("keeper-age", "")
      defer: removeDir(dir)
      check execShellCmd("age-keygen -o " & quoteShell(dir / "key") & " 2>/dev/null") == 0
      var keyLine = ""
      for l in readFile(dir / "key").splitLines:
        if l.startsWith("AGE-SECRET-KEY-1"): keyLine = l
      let secret = parseIdentity(keyLine)
      let recipient = recipientOf(secret)
      for size in [0, 1, 65536, 200_000]:
        let plain = randomBytes(size)
        writeFile(dir / "plain", plain)
        check execShellCmd("age -r " & recipient & " -o " & quoteShell(dir / "a.age") & " " & quoteShell(dir / "plain")) == 0
        check decrypt(secret, readFile(dir / "a.age")) == plain
        writeFile(dir / "b.age", encrypt(parseRecipient(recipient), plain))
        check execShellCmd("age -d -i " & quoteShell(dir / "key") & " -o " & quoteShell(dir / "out") & " " & quoteShell(dir / "b.age")) == 0
        check readFile(dir / "out") == plain
