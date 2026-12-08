## Run as: unshare -r nsbind <snapdir> <livedir> (see `make test`)
## (a user namespace gives the capabilities needed for mount namespaces)
import std/[os, strutils]
import sys

let (snap, live) = (paramStr(1), paramStr(2))
privateMountNamespace()
let keep = openPath(live / "resolv.conf")   # a handle before the snapshot hides the live file
doAssert keep >= 0, "no live resolv.conf"
bindReadOnly(snap, live)
doAssert readFile(live / "f") == "snapshot\n", "bind not visible"
doAssert readFile(live / "resolv.conf") == "old dns\n", "snapshot's resolv.conf not visible"
bindReadOnly("/proc/self/fd/" & $keep, live / "resolv.conf")
closeFd(keep)
doAssert readFile(live / "resolv.conf") == "new dns\n", "live resolv.conf not back over the snapshot"
doAssert readFile(live / "f") == "snapshot\n", "the rest is no longer the snapshot's"
var readOnly = false
try: writeFile(live / "g", "x")
except IOError: readOnly = true
doAssert readOnly, "bind is writable"
doAssert live in readFile("/proc/self/mountinfo")
echo "ns ok"
