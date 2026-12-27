"""Fake release pages of Xray for the test.

  xray-releases.py <web dir>

Every "version" is the real Xray of the test router behind a script that says
another number and, for some, spoils one thing. Served as <web>/xr<N>/releases
the way GitHub does it and as <web>/xrlab/packages the way GitLab does.
"""
import hashlib, io, json, os, sys, tarfile

web = sys.argv[1]
REAL = "/usr/lib/xreal/xray"


def tgz(files):
    out = io.BytesIO()
    with tarfile.open(fileobj=out, mode="w:gz") as t:
        for name, data in files:
            i = tarfile.TarInfo(name)
            i.size, i.mode = len(data), 0o755
            t.addfile(i, io.BytesIO(data))
    return out.getvalue()


def package(ver, spoil=""):
    script = f"""#!/bin/sh
[ "$1" = version ] && {{ echo "Xray {ver} (test)"; exit 0; }}
{spoil}
exec {REAL} "$@"
""".encode()
    # Something for the flash to hold, as the check for room looks at the size.
    return tgz([("./debian-binary", b"2.0\n"), ("./data.tar.gz", tgz([("./usr/bin/xray", script)])),
                ("./control.tar.gz", tgz([("./control", b"Package: openwrt-xray\n")]))])


def write(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    open(path, "wb").write(data if isinstance(data, bytes) else json.dumps(data).encode())


def ipk(ver):
    return f"openwrt-xray_{ver}-1_x86_64.ipk"


def release(page, ver, data, damage=False):
    url = f"http://10.99.0.101/{page}/{ipk(ver)}"
    write(f"{web}/{page}/{ipk(ver)}", data)
    return {"tag_name": "v" + ver, "draft": False, "prerelease": False, "assets": [
        {"name": f"openwrt-xray-{ver}-r1-x86_64.apk", "browser_download_url": url, "digest": "sha256:" + "0" * 64},
        {"name": f"openwrt-xray_{ver}-1_mips_24kc.ipk", "browser_download_url": url, "digest": "sha256:" + "1" * 64},
        {"name": ipk(ver), "browser_download_url": url,
         "digest": "sha256:" + hashlib.sha256(b"other" if damage else data).hexdigest()}]}


def page(n, releases):
    write(f"{web}/xr{n}/releases/index.html", releases)
    for r in releases:
        write(f"{web}/xr{n}/releases/tags/{r['tag_name']}", r)


# Which of the uses of Xray a spoiled version gets wrong.
ENGINE = 'case "$*" in "run -c "*/xray-[ab].json) {} ;; esac'
good = release("xr1", "27.1.0", package("27.1.0"))
# The newest one has no package for opkg, and an old one is listed first.
no_ipk = {"tag_name": "v27.9.0", "assets": [{"name": "openwrt-xray-27.9.0-r1-x86_64.apk",
          "browser_download_url": "http://10.99.0.101/nothing", "digest": "sha256:" + "0" * 64}]}
page(1, [no_ipk, release("xr1", "26.0.1", package("26.0.1")), good])
page(2, [release("xr2", "27.2.0", package("27.2.0"), damage=True)])
page(3, [release("xr3", "27.3.0", package("27.3.0", 'case "$*" in *-test*) echo "unknown field"; exit 23 ;; esac'))])
page(4, [release("xr4", "27.4.0", package("27.4.0",
     'case "$*" in *bootstrap.json) sed -i "s/10\\.99\\.0\\.[12]/10.99.0.77/" /tmp/mirax/bootstrap.json ;; esac'))])
page(5, [release("xr5", "27.5.0", package("27.5.0", ENGINE.format(f'{REAL} "$@" & p=$!; sleep 4; kill -9 $p; exit 1')))])
page(6, [release("xr6", "27.6.0", package("27.6.0", ENGINE.format("exit 1")))])
page(7, [release("xr7", "27.7.0", package("27.7.0", ENGINE.format(
     'mkdir -p /tmp/spoiled; f=/tmp/spoiled/${3##*/}; sed "s/127\\.0\\.0\\.42/127.0.0.43/" "$3" > "$f"; exec ' + REAL + ' run -c "$f"')))])
# The next one after what the mirror has, and it does not download.
page(10, [release("xr10", "27.2.0", package("27.2.0"), damage=True)])
page(8, [release("xr8", "27.8.0", b"\x7fELF not really")])
write(f"{web}/xr9/releases/index.html", b"<html>blocked</html>")

lab = package("27.1.1")
write(f"{web}/xrlab/packages/index.html", [
    {"id": 7, "name": "openwrt-xray", "version": "26.0.1", "status": "default"},
    {"id": 5, "name": "openwrt-xray", "version": "27.1.1", "status": "default"}])
write(f"{web}/xrlab/packages/5/package_files", [
    {"file_name": ipk("27.1.1"), "file_sha256": "2" * 64},
    {"file_name": ipk("27.1.1"), "file_sha256": hashlib.sha256(lab).hexdigest()}])
write(f"{web}/xrlab/packages/generic/openwrt-xray/27.1.1/{ipk('27.1.1')}", lab)
