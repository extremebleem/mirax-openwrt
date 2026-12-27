#!/usr/bin/env bash
# Put a current Xray-core on the router.
#
# Why not the OpenWrt feed: it ships 25.1.30, which cannot complete the
# REALITY handshake with this provider's servers - only Xray >= 26 can.
#
# Source order:
#   1. github.com/yichya/openwrt-xray  - CI-built .ipk per OpenWrt arch
#   2. the GitLab mirror               - same files, reachable when GitHub is not
#   3. the upstream XTLS zip           - a plain binary, no package manager
#
# With mirax on the router the running VPN is handed over to the new version,
# and the old one returns if it is no good; `mirax xray update` there does the
# same without a computer. Before mirax is installed this script is the way.
#
#   ./scripts/install-xray.sh              latest release
#   ./scripts/install-xray.sh v26.9.9      a specific tag
#   ./scripts/install-xray.sh --source=gitlab   skip straight to the mirror
#   ./scripts/install-xray.sh --source=zip      upstream binary, no .ipk
#   ./scripts/install-xray.sh --dry-run         fetch and check, install nothing
set -euo pipefail

cd "$(dirname "$0")/.."
set -a; . ./.env; set +a

GH_REPO='yichya/openwrt-xray'
GL_PROJECT='extremebleem%2Fopenwrt-xray'
MIN_MAJOR=26

TAG=''
SOURCE='auto'
DRY=0
for arg in "$@"; do
	case "$arg" in
		--source=*) SOURCE="${arg#--source=}" ;;
		--dry-run)  DRY=1 ;;
		v*)         TAG="$arg" ;;
		*)          echo "unknown argument: $arg" >&2; exit 1 ;;
	esac
done

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

say()  { printf '==> %s\n' "$*"; }
note() { printf '    %s\n' "$*"; }

# ---- what the router actually wants ----------------------------------------

say "detecting the router"
ARCH_UNAME="$(./scripts/rsh 'uname -m' 2>/dev/null | tr -d '\r\n')"
# opkg knows the exact package architecture, e.g. aarch64_cortex-a53.
PKG_ARCH="$(./scripts/rsh "opkg print-architecture 2>/dev/null | awk '\$3 > 1 && \$2 != \"all\" {print \$2; exit}'" 2>/dev/null | tr -d '\r\n')"
[ -n "$PKG_ARCH" ] || PKG_ARCH="$ARCH_UNAME"
note "$ARCH_UNAME / package arch $PKG_ARCH"

resolve_tag() {
	[ -n "$TAG" ] && { echo "$TAG"; return; }
	curl -fsSL "https://api.github.com/repos/$GH_REPO/releases/latest" 2>/dev/null \
		| sed -n 's/.*"tag_name": *"\([^"]*\)".*/\1/p' | head -1
}

# ---- candidate sources ------------------------------------------------------

fetch_github_ipk() {
	local tag ver file
	tag="$(resolve_tag)"
	[ -n "$tag" ] || return 1
	ver="${tag#v}"
	file="openwrt-xray_${ver}-1_${PKG_ARCH}.ipk"

	note "github: $tag / $file"
	curl -fsSL --connect-timeout 15 -o "$WORK/xray.ipk" \
		"https://github.com/$GH_REPO/releases/download/$tag/$file" || return 1
	echo "$ver" > "$WORK/version"
}

# The mirror publishes the same files through GitLab's generic package
# registry; see gitlab/mirror-ci.yml for the job that fills it.
fetch_gitlab_ipk() {
	local ver file base
	base="https://gitlab.com/api/v4/projects/$GL_PROJECT/packages/generic/openwrt-xray"

	if [ -n "$TAG" ]; then
		ver="${TAG#v}"
	else
		ver="$(curl -fsSL --connect-timeout 15 \
			"https://gitlab.com/api/v4/projects/$GL_PROJECT/packages?order_by=created_at&sort=desc&per_page=1" 2>/dev/null \
			| sed -n 's/.*"version":"\([^"]*\)".*/\1/p' | head -1)"
	fi
	[ -n "$ver" ] || return 1

	file="openwrt-xray_${ver}-1_${PKG_ARCH}.ipk"
	note "gitlab: $ver / $file"
	curl -fsSL --connect-timeout 15 -o "$WORK/xray.ipk" "$base/$ver/$file" || return 1
	echo "$ver" > "$WORK/version"
}

# Last resort: the official binary. No package manager, no arch naming that
# matches OpenWrt, so map it by hand.
fetch_upstream_zip() {
	local tag asset
	case "$ARCH_UNAME" in
		aarch64) asset='Xray-linux-arm64-v8a.zip' ;;
		armv7l)  asset='Xray-linux-arm32-v7a.zip' ;;
		x86_64)  asset='Xray-linux-64.zip' ;;
		mips)    asset='Xray-linux-mips32.zip' ;;
		*)       note "no upstream build for $ARCH_UNAME"; return 1 ;;
	esac

	tag="${TAG:-$(curl -fsSL https://api.github.com/repos/XTLS/Xray-core/releases/latest \
		| sed -n 's/.*"tag_name": *"\([^"]*\)".*/\1/p' | head -1)}"
	[ -n "$tag" ] || return 1

	note "upstream: $tag / $asset"
	curl -fsSL --connect-timeout 15 -o "$WORK/xray.zip" \
		"https://github.com/XTLS/Xray-core/releases/download/$tag/$asset" || return 1

	python3 - "$WORK" <<'PY'
import sys, zipfile
work = sys.argv[1]
with zipfile.ZipFile(f'{work}/xray.zip') as z:
    z.extract('xray', work)
PY
	chmod +x "$WORK/xray"
	echo "${tag#v}" > "$WORK/version"
}

# ---- pick a source ----------------------------------------------------------

say "fetching Xray"
GOT=''
case "$SOURCE" in
	github) fetch_github_ipk   && GOT='ipk' ;;
	gitlab) fetch_gitlab_ipk   && GOT='ipk' ;;
	zip)    fetch_upstream_zip && GOT='bin' ;;
	auto)
		if   fetch_github_ipk;   then GOT='ipk'
		elif fetch_gitlab_ipk;   then GOT='ipk'; note "github unreachable, used the mirror"
		elif fetch_upstream_zip; then GOT='bin'; note "no package available, fell back to the raw binary"
		fi
		;;
	*) echo "unknown source: $SOURCE" >&2; exit 1 ;;
esac

[ -n "$GOT" ] || { echo "could not fetch Xray from any source" >&2; exit 1; }

VERSION="$(cat "$WORK/version")"
PAYLOAD="$WORK/xray.ipk"; [ "$GOT" = 'bin' ] && PAYLOAD="$WORK/xray"
SHA="$(sha256sum "$PAYLOAD" | cut -d' ' -f1)"
note "$(du -h "$PAYLOAD" | cut -f1), sha256 ${SHA:0:16}..."

case "${VERSION%%.*}" in
	''|*[!0-9]*) note "cannot read a major version out of '$VERSION' - continuing" ;;
	*) [ "${VERSION%%.*}" -ge "$MIN_MAJOR" ] || {
		echo "Xray $VERSION is older than $MIN_MAJOR and will fail REALITY" >&2
		exit 1
	} ;;
esac

# ---- install ----------------------------------------------------------------

if [ "$DRY" = 1 ]; then
	say "dry run - nothing was installed"
	note "would install Xray $VERSION on $PKG_ARCH from the $GOT payload above"
	exit 0
fi

say "uploading"
if ./scripts/rsh '[ -f /usr/lib/mirax/xray.sh ]' 2>/dev/null; then
	./scripts/rcp "$PAYLOAD" ':/tmp/xray.upload' || {
		echo "upload failed - most likely out of memory on the router" >&2
		exit 1
	}
	say "handing over to it"
	./scripts/rsh 'MIRAX_VERBOSE=1 mirax xray install /tmp/xray.upload'
	exit
elif [ "$GOT" = 'ipk' ]; then
	./scripts/rcp "$PAYLOAD" ':/tmp/xray.ipk' || {
		echo "upload failed - most likely out of space on /overlay" >&2
		exit 1
	}
	./scripts/rsh "
		set -e
		opkg install --force-reinstall /tmp/xray.ipk 2>&1 | tail -2
		rm -f /tmp/xray.ipk
	"
else
	./scripts/rcp "$PAYLOAD" ':/tmp/xray.new' || {
		echo "upload failed - most likely out of space on /overlay" >&2
		exit 1
	}
	./scripts/rsh '
		set -e
		chmod +x /tmp/xray.new
		/tmp/xray.new version >/dev/null 2>&1 || { echo "binary does not run here" >&2; rm -f /tmp/xray.new; exit 1; }
		mv /tmp/xray.new /usr/bin/xray
	'
fi

# Releases carry no checksums, so record what actually landed.
./scripts/rsh "mkdir -p /etc/mirax && printf '%s  %s\n' '$SHA' '$VERSION' > /etc/mirax/xray.origin"

say "verifying"
./scripts/rsh '
	v="$(/usr/bin/xray version 2>/dev/null | head -1)"
	[ -n "$v" ] || { echo "    xray does not run" >&2; exit 1; }
	echo "    $v"
	df -h /overlay | awk "NR==2 {print \"    overlay: \" \$4 \" free\"}"
'
