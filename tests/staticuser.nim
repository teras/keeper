## Built static by scripts/test.sh: dropping privileges must not crash a static
## binary (initgroups did, through glibc's NSS). As a normal user setgroups
## fails with EPERM and becomeUser returns false: that is the expected outcome.
import std/os
import sys
let u = lookupUser(getEnv("USER"))
if isRoot():
  doAssert becomeUser(u)
else:
  doAssert not becomeUser(u)
echo "static user switch ok"
# an unknown user is an error, not a crash; a number is not a name (`getent passwd 0` is root)
for name in ["keeper-no-such-user", "0"]:
  doAssertRaises(OSError): discard lookupUser(name)
echo "static unknown user ok"
