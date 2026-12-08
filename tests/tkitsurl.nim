## Where keeper recover downloads the kits from.
import std/unittest
import recover

suite "the kits' address":
  test "a site, with or without https://":
    check kitsArchive("kits.example.org") == "https://kits.example.org/k.tar.gz"
    check kitsArchive("https://kits.example.org/") == "https://kits.example.org/k.tar.gz"
    check kitsArchive("https://kits.example.org/other.tar.gz") == "https://kits.example.org/other.tar.gz"
    check kitsArchive(" kits.example.org/k.tar.gz ") == "https://kits.example.org/k.tar.gz"
  test "a GitHub repo: its latest tree":
    check kitsArchive("https://github.com/alice/kits") == "https://github.com/alice/kits/archive/HEAD.tar.gz"
    check kitsArchive("github.com/alice/kits.git") == "https://github.com/alice/kits/archive/HEAD.tar.gz"
  test "here or a site: only when it says so":
    check isLocal("/mnt/usb/kits") and isLocal("./kits") and isLocal("~/kits") and isLocal("file:///x")
    check isLocal("k.tar.gz")
    check not isLocal("kits") and not isLocal("kits.example.org") and not isLocal("kits/k.tar.gz")
  test "only https, and a name that is a name":
    expect IOError: discard kitsArchive("http://kits.example.org/")
    expect IOError: discard kitsArchive("my kits")
    expect IOError: discard kitsArchive("kits:8443")
    check kitsArchive("kits//") == "https://kits.pages.dev/k.tar.gz"
  test "a bare name: a Cloudflare Pages site":
    check kitsArchive("kits") == "https://kits.pages.dev/k.tar.gz"
    check kitsArchive("kits/k.tar.gz") == "https://kits.pages.dev/k.tar.gz"
    expect IOError: discard kitsArchive("")
