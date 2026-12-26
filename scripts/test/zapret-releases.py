"""Fake release pages of zapret2 for the test, made from a real release.

  zapret-releases.py <real embedded tar.gz> <web dir> <old package dir>

Served as <web>/gh<N>/latest. Also lays out what the separate OpenWrt package
installs, so that taking it over is tested against the real scripts.
"""
import hashlib, io, json, os, sys, tarfile

real, web, old = sys.argv[1:4]
src = tarfile.open(real)
top = src.getnames()[0].split("/")[0]
files = {m.name[len(top) + 1:]: (m, src.extractfile(m).read() if m.isfile() else None)
         for m in src.getmembers() if "/" in m.name}
BIN = "binaries/linux-x86_64/nfqws2"


def release(page, tag, change=None, damage=False):
    body = {n: d for n, (m, d) in files.items()
            if d is not None and (n == BIN or n.startswith(("lua/", "files/fake/")))}
    for name, data in (change or {}).items():
        body[name] = data
    out = io.BytesIO()
    with tarfile.open(fileobj=out, mode="w:gz") as t:
        d = tarfile.TarInfo(f"zapret2-{tag}"); d.type = tarfile.DIRTYPE; d.mode = 0o755
        t.addfile(d)
        for name, data in body.items():
            i = tarfile.TarInfo(f"zapret2-{tag}/{name}")
            i.size, i.mode = len(data), 0o755 if name == BIN else 0o644
            t.addfile(i, io.BytesIO(data))
    data = out.getvalue()
    name = f"zapret2-{tag}-openwrt-embedded.tar.gz"
    os.makedirs(f"{web}/{page}", exist_ok=True)
    open(f"{web}/{page}/{name}", "wb").write(data)
    digest = hashlib.sha256(b"other" if damage else data).hexdigest()
    json.dump({"tag_name": tag, "assets": [
        {"name": f"zapret2-{tag}.zip", "browser_download_url": "http://10.99.0.101/nothing", "digest": "sha256:00"},
        {"name": name, "browser_download_url": f"http://10.99.0.101/{page}/{name}", "digest": "sha256:" + digest},
    ]}, open(f"{web}/{page}/latest", "w"))


release("gh1", "v2.0.0")
release("gh2", "v2.1.0")
# Reports a version, then dies as soon as it is meant to work.
release("gh3", "v2.2.0", {BIN: b'#!/bin/sh\ncase "$*" in *--version*|*--dry-run*|*--intercept=0*) exit 0 ;; esac\nexit 1\n'})
release("gh4", "v2.3.0", damage=True)
# Works, but what it does to the packets does not get through.
release("gh5", "v2.4.0", {"lua/zapret-tests.lua": b"", "lua/zapret-auto.lua":
        b"function http_hostcase(ctx, desync) return VERDICT_DROP end\n"})
# The Lua files changed and no longer have what the strategy uses.
release("gh6", "v2.5.0", {"lua/zapret-auto.lua": b"http_hostcase = nil\n"})
os.makedirs(f"{web}/gh7", exist_ok=True)
open(f"{web}/gh7/latest", "w").write("<html>blocked</html>")

for name, (m, data) in files.items():
    if data is None or name.startswith("binaries/") and name != BIN:
        continue
    dst = "nfq2/nfqws2" if name == BIN else name
    path = os.path.join(old, dst)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    open(path, "wb").write(data)
    os.chmod(path, 0o755 if m.mode & 0o100 else 0o644)
