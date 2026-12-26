#!/usr/bin/env bash
# Copy Xray packages from the upstream GitHub release into the GitLab
# package registry, from this machine.
#
# The scheduled GitLab job does this on its own; this script is for seeding
# the registry the first time, or for pushing a specific version by hand.
#
# Needs a gitlab.com token with the `api` scope in .env:
#     GITLAB_COM_TOKEN=glpat-...
#
#   ./scripts/mirror-xray.sh              newest upstream release that has .ipk files
#   ./scripts/mirror-xray.sh v26.9.9      a specific tag
set -euo pipefail

cd "$(dirname "$0")/.."
set -a; . ./.env; set +a

UPSTREAM='yichya/openwrt-xray'
PROJECT='extremebleem%2Fopenwrt-xray'
PKG_NAME='openwrt-xray'
ARCHS=${MIRROR_ARCHS:-'aarch64_cortex-a53 aarch64_cortex-a72 aarch64_generic x86_64'}

: "${GITLAB_COM_TOKEN:?set GITLAB_COM_TOKEN in .env (a gitlab.com token with the api scope)}"

TAG="${1:-}"
# Not releases/latest: a release may come out without the .ipk files.
[ -n "$TAG" ] || TAG="$(curl -fsSL "https://api.github.com/repos/$UPSTREAM/releases?per_page=20" \
	| python3 -c '
import sys, json
pkg, archs = sys.argv[1], sys.argv[2].split()
for r in json.load(sys.stdin):
    if r["draft"] or r["prerelease"]: continue
    ver = r["tag_name"].removeprefix("v")
    names = {a["name"] for a in r["assets"]}
    if any(f"{pkg}_{ver}-1_{a}.ipk" in names for a in archs):
        print(r["tag_name"]); break' "$PKG_NAME" "$ARCHS")"
[ -n "$TAG" ] || { echo "none of the last releases has an .ipk for: $ARCHS" >&2; exit 1; }
VER="${TAG#v}"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

API="https://gitlab.com/api/v4/projects/$PROJECT"
BASE="$API/packages/generic/$PKG_NAME/$VER"
AUTH=(--header "PRIVATE-TOKEN: $GITLAB_COM_TOKEN")

echo "==> upstream $TAG -> package version $VER"

# Files already mirrored for this version, so a re-run is cheap.
have="$(curl -fsSL "${AUTH[@]}" "$API/packages?package_name=$PKG_NAME&package_version=$VER" 2>/dev/null \
	| python3 -c '
import sys, json
try: pkgs = json.load(sys.stdin)
except Exception: pkgs = []
print(pkgs[0]["id"] if pkgs else "")' )"

present=''
if [ -n "$have" ]; then
	present="$(curl -fsSL "${AUTH[@]}" "$API/packages/$have/package_files" 2>/dev/null \
		| python3 -c '
import sys, json
try: files = json.load(sys.stdin)
except Exception: files = []
print("\n".join(f["file_name"] for f in files))' )"
fi

uploaded=0 skipped=0 missing=0
: > "$WORK/SHA256SUMS"

for arch in $ARCHS; do
	file="${PKG_NAME}_${VER}-1_${arch}.ipk"

	if grep -qx "$file" <<<"$present"; then
		echo "  = $file"
		skipped=$((skipped + 1))
		continue
	fi

	if ! curl -fsSL --retry 3 -o "$WORK/$file" \
	     "https://github.com/$UPSTREAM/releases/download/$TAG/$file"; then
		echo "  ! $file not published upstream"
		missing=$((missing + 1))
		continue
	fi

	curl -fsS "${AUTH[@]}" --upload-file "$WORK/$file" "$BASE/$file" >/dev/null
	echo "  + $file ($(du -h "$WORK/$file" | cut -f1))"
	( cd "$WORK" && sha256sum "$file" >> SHA256SUMS )
	rm -f "$WORK/$file"
	uploaded=$((uploaded + 1))
done

if [ -s "$WORK/SHA256SUMS" ]; then
	curl -fsSL "$BASE/SHA256SUMS" -o "$WORK/old" 2>/dev/null || : > "$WORK/old"
	sort -u -k2 "$WORK/old" "$WORK/SHA256SUMS" > "$WORK/merged"
	curl -fsS "${AUTH[@]}" --upload-file "$WORK/merged" "$BASE/SHA256SUMS" >/dev/null
	echo "  + SHA256SUMS"
fi

echo "==> uploaded=$uploaded already-present=$skipped unavailable=$missing"

echo "==> verifying anonymous download"
probe="${PKG_NAME}_${VER}-1_aarch64_cortex-a53.ipk"
code="$(curl -s -o /dev/null -w '%{http_code}' -L "$BASE/$probe")"
if [ "$code" = '200' ]; then
	echo "    ok - $probe is publicly downloadable"
else
	echo "    http $code - the registry is not anonymously readable; check project visibility" >&2
	exit 1
fi
