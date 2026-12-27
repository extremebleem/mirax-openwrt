#!/bin/sh
# mirax: which Xray there is, and replacing it under a running VPN.
#
# The VPN is what people reach the internet with, and often what they reach
# this router with. So a new version has to prove itself beside the one at
# work - it runs here, takes the config, gets through to the node - before it
# is given any traffic, and until it has carried some the old file stays.
#
# There is a build for OpenWrt in the releases of yichya/openwrt-xray and the
# same files in a mirror. Only the program is taken out of the package: opkg
# would delete the old one first and leave nothing to go back to.

. /usr/lib/mirax/common.sh
. /usr/lib/mirax/engine.sh
. /usr/lib/mirax/probe.sh

XRAY_LATEST='/tmp/mirax/xray.latest'        # there only when it is newer
XRAY_PREVIOUS="$MIRAX_DIR/xray.previous"
XRAY_ORIGIN="$MIRAX_DIR/xray.origin"        # "<sha256 of the download>  <version>"
XRAY_MIN=26                                 # older ones fail at REALITY
XRAY_RELEASES='https://api.github.com/repos/yichya/openwrt-xray'
XRAY_MIRROR='https://gitlab.com/api/v4/projects/extremebleem%2Fopenwrt-xray'

# ---- what is out there -------------------------------------------------------------

# Is version $1 newer than $2? Nothing at all is older than anything.
_xray_newer() {
	awk -v a="$1" -v b="$2" 'BEGIN {
		split(a, x, "."); split(b, y, ".")
		for (i = 1; i <= 4; i++) {
			if (x[i] + 0 > y[i] + 0) exit 0
			if (x[i] + 0 < y[i] + 0) exit 1
		}
		exit 1
	}'
}

# Reads a page of $1 (github, or gitlab and gitlab-files for its two steps).
# Of several versions the newest with a package for this router counts: some
# releases come without one.
_xray_page() {
	ucode -e '
		import { readfile } from "fs";
		let kind = ARGV[0], file = ARGV[1], arch = ARGV[2], base = ARGV[3], ver = ARGV[4];
		let page, best;
		try { page = json(readfile(file)); } catch (e) { exit(1); }
		if (type(page) == "object") page = [ page ];
		if (type(page) != "array") exit(1);

		let name = v => sprintf("openwrt-xray_%s-1_%s.ipk", v, arch);
		let sha = s => (type(s) == "string" && length(s) == 64 && match(s, /^[0-9a-f]+$/)) ? s : null;
		let newer = function(a, b) {
			a = split(a, "."); b = split(b, ".");
			for (let i = 0; i < 4; i++)
				if (+(a[i] ?? 0) != +(b[i] ?? 0)) return +(a[i] ?? 0) > +(b[i] ?? 0);
			return false;
		};
		let offer = function(v, line) { if (!best || newer(v, best[0])) best = [ v, line ]; };
		let number = s => match(s ?? "", /^v?([0-9]+(\.[0-9]+)+)$/)?.[1];

		for (let r in page) {
			if (kind == "github") {
				let v = number(r.tag_name);
				if (!v || r.draft || r.prerelease) continue;
				for (let a in r.assets ?? []) {
					let sum = sha(replace(a.digest ?? "", /^sha256:/, ""));
					if (a.name == name(v) && sum && match(a.browser_download_url, /^https?:[^ ]+$/))
						offer(v, a.browser_download_url + " " + sum);
				}
			}
			else if (kind == "gitlab") {
				let v = number(r.version);
				if (v && r.status == "default") offer(v, sprintf("%d", r.id));
			}
			// Uploaded twice, the later one is what a download gives.
			else if (r.file_name == name(ver) && sha(r.file_sha256))
				best = [ ver, sprintf("%s/packages/generic/openwrt-xray/%s/%s %s", base, ver, name(ver), r.file_sha256) ];
		}
		if (!best) exit(1);
		print(best[0], " ", best[1], "\n");' -- "$@"
}

# "<version> <url> <sha256>" into file $3. $1 github|gitlab, $2 a version or
# nothing for the newest.
_xray_find() {
	local src="$1" want="$2" out="$3" json="$3.json" arch base ver id
	arch="$(. /etc/openwrt_release; echo "$DISTRIB_ARCH")"

	if [ "$src" = github ]; then
		base="$(mirax_get main xray_releases "$XRAY_RELEASES")/releases"
		[ -n "$want" ] && base="$base/tags/v$want" || base="$base?per_page=10"
		mirax_download "$base" "$json" 4194304 && _xray_page github "$json" "$arch" > "$out"
	else
		base="$(mirax_get main xray_mirror "$XRAY_MIRROR")"
		mirax_download "$base/packages?package_name=openwrt-xray&per_page=50${want:+&package_version=$want}" "$json" 4194304 \
			&& _xray_page gitlab "$json" "$arch" > "$out" \
			&& read -r ver id < "$out" \
			&& mirax_download "$base/packages/$id/package_files?per_page=100" "$json" 4194304 \
			&& _xray_page gitlab-files "$json" "$arch" "$base" "$ver" > "$out"
	fi
	set -- $?
	rm -f "$json"
	[ "$1" = 0 ] || return 1
	[ -z "$want" ] || [ "$(cut -d' ' -f1 "$out")" = "$want" ]
}

# Leave a note for the panel when $1 is newer than what is installed. The
# mirror may lag behind: what is known to be out does not go away over that.
_xray_note_latest() {
	local have known
	have="$(xray_version)"
	known="$(cat "$XRAY_LATEST" 2>/dev/null)"
	_xray_newer "$known" "$1" && set -- "$known"
	if _xray_newer "$1" "$have"; then
		echo "$1" > "$XRAY_LATEST"
	else
		rm -f "$XRAY_LATEST"
	fi
}

# A directory for downloads. In /tmp it takes memory, so those of runs that were
# killed go first.
_xray_tmp() {
	local d
	for d in /tmp/mirax/xray.[0-9]*; do
		[ -d "$d" ] && [ ! -d "/proc/${d##*.}" ] && rm -rf "$d"
	done
	rm -rf "/tmp/mirax/xray.$$"
	mkdir -p "/tmp/mirax/xray.$$" && echo "/tmp/mirax/xray.$$"
}

# Once a night: is there something new? It is not installed on its own.
xray_look() {
	local tmp src ver=''
	mirax_init
	tmp="$(_xray_tmp)" || return 1
	for src in github gitlab; do
		_xray_find "$src" '' "$tmp/rel" && ver="$(cut -d' ' -f1 "$tmp/rel")"
		[ -n "$ver" ] && [ "$src" = github ] && rm -f "$XRAY_LATEST"
		mirax_download_end
		[ -z "$ver" ] || break
	done
	rm -rf "$tmp"
	[ -n "$ver" ] && _xray_note_latest "$ver"
}

# ---- replacing it --------------------------------------------------------------------

# $1 a version, or nothing for the newest
xray_update() {
	local want="${1#v}" have tmp src ver='' url sum got='' free rc
	case "$want" in
		*[!0-9.]*|.*|*.) mirax_err "not a version: $1"; return 1 ;;
	esac
	[ -z "$want" ] || [ "${want%%.*}" -ge "$XRAY_MIN" ] || {
		mirax_err "Xray $want is too old, $XRAY_MIN is the least that works"
		return 1
	}
	mirax_init
	# Not while another update is at it: that version may not stay.
	mirax_lock 120 || { mirax_err "another mirax operation is still running"; return 1; }
	xray_settle
	have="$(xray_version)"
	mirax_unlock
	[ -z "$want" ] || [ "$want" != "$have" ] || { mirax_log "Xray $have is installed already"; return 0; }

	tmp="$(_xray_tmp)" || return 1

	for src in github gitlab; do
		mirax_log "looking for Xray${want:+ $want} at $src"
		if _xray_find "$src" "$want" "$tmp/rel"; then
			read -r ver url sum < "$tmp/rel"
			if [ -z "$want" ]; then
				[ "$src" = github ] && rm -f "$XRAY_LATEST"
				_xray_note_latest "$ver"
				_xray_newer "$ver" "$have" || { got=none; mirax_download_end; break; }
			fi
			# Room for the download and maybe a tunnel for it, too.
			mirax_download_end
			mirax_lock 120 && _xray_room_in_memory || { rm -rf "$tmp"; return 1; }
			mirax_unlock
			mirax_log "downloading Xray $ver"
			if ! mirax_download "$url" "$tmp/xray.ipk" 50331648; then
				mirax_err "the Xray download failed"
			elif [ "$(sha256sum "$tmp/xray.ipk" | cut -d' ' -f1)" != "$sum" ]; then
				mirax_err "the Xray download is damaged (checksum), ignoring it"
			else
				got=1
			fi
		fi
		# Its memory is needed for trying out what came.
		mirax_download_end
		[ -z "$got" ] || break
	done

	case "$got" in
		none)
			rc=0
			if [ -s "$XRAY_LATEST" ]; then
				mirax_err "Xray $(cat "$XRAY_LATEST") is out, but the Xray download failed"
				rc=1
			else
				mirax_log "Xray $have is the newest version there is for this router"
			fi ;;
		1)
			xray_install "$tmp/xray.ipk"
			rc=$? ;;
		*)
			[ -n "$ver" ] || mirax_err "cannot find an Xray${want:+ $want} for this router"
			rc=1 ;;
	esac
	rm -rf "$tmp"
	return "$rc"
}

xray_rollback() {
	local v
	v="$(cat "$XRAY_PREVIOUS" 2>/dev/null)"
	[ -n "$v" ] || { mirax_err "there is no previous version of Xray"; return 1; }
	xray_update "$v"
}

# A second Xray has to fit beside the one at work. That one grows with the
# hours, and starting it over once is better than changing to the new version
# untried and without a handover. Runs under the lock.
_xray_room_in_memory() {
	local avail rss
	avail="$(mirax_mem_available)"
	[ "${avail:-999}" -lt "$(handover_needs)" ] || return 0

	if mirax_xray_running && rss="$(mirax_slot_rss "$(mirax_slot_active)")" \
		&& [ $((avail + rss - $(mirax_get main handover_need 30))) -ge "$(handover_needs)" ]; then
		mirax_log "only ${avail}MB of memory free, starting the engine over to get some back"
		engine_refresh || return 1
		avail="$(mirax_mem_available)"
	fi
	[ "$avail" -ge 40 ] && return 0
	mirax_err "only ${avail}MB of memory free, 40MB are needed to try a new Xray"
	return 1
}

# Move to the Xray in file $1: a package, or the bare program. In /tmp the file
# is used up, because there it takes memory the trial needs.
xray_install() {
	local rc=1 f
	for f in "$XRAY_BIN" "$XRAY_NEW" "$XRAY_OLD"; do
		[ "$1" -ef "$f" ] && { mirax_err "$1 is not a new Xray"; return 1; }
	done
	if mirax_lock 120; then
		xray_settle
		_xray_unpack "$1" && _xray_try && _xray_swap
		rc=$?
		rm -f "$XRAY_NEW"
		# Turned off in the meantime. Whoever did that may have got tired of
		# waiting for the lock.
		if ! mirax_wanted && { mirax_steering_active || mirax_xray_running; }; then
			mirax_steering_down
			xray_stop
		fi
	else
		mirax_err "another mirax operation is still running"
	fi
	_xray_used_up "$1"
	return "$rc"
}

_xray_used_up() {
	case "$1" in /tmp/*) rm -f "$1" ;; esac
}

# Get the program out of $1, next to the one in use. Sets NEW_VERSION, NEW_SUM.
_xray_unpack() {
	local file="$1" need free rc packed=''
	[ -s "$file" ] || { mirax_err "no such file: $file"; return 1; }
	NEW_SUM="$(sha256sum "$file" | cut -d' ' -f1)"

	# How well the flash compresses it is not known beforehand. At the very
	# least it takes what the package takes.
	tar -tzf "$file" ./data.tar.gz >/dev/null 2>&1 && packed=1
	need="$(if [ -n "$packed" ]; then cat "$file"; else gzip -c "$file"; fi | wc -c)"
	need=$((need / 1024 + 1024))
	free="$(df -k "${XRAY_BIN%/*}" | awk 'END { print $4 }')"
	[ "$free" -gt "$need" ] || {
		mirax_err "a second Xray needs ${need}KB, only ${free}KB of storage are free"
		return 1
	}

	if [ -n "$packed" ]; then
		tar -xzOf "$file" ./data.tar.gz 2>/dev/null | tar -xzOf - ./usr/bin/xray > "$XRAY_NEW" 2>/dev/null
	else
		cp "$file" "$XRAY_NEW" 2>/dev/null
	fi
	rc=$?
	_xray_used_up "$file"
	chmod 755 "$XRAY_NEW" 2>/dev/null
	[ "$rc" = 0 ] && NEW_VERSION="$(xray_version "$XRAY_NEW")" || {
		mirax_err "the new Xray cannot be unpacked or does not run on this router"
		return 1
	}
	[ "${NEW_VERSION%%.*}" -ge "$XRAY_MIN" ] || {
		mirax_err "Xray $NEW_VERSION is too old, $XRAY_MIN is the least that works"
		return 1
	}
	# On this flash a rename can reach the disk before the content does.
	sync
}

# Does it do its job, as far as that can be seen without giving it traffic?
_xray_try() {
	local node ms
	[ -s "$MIRAX_NODES" ] || return 0

	( XRAY_BIN="$XRAY_NEW"; engine_build "$(mirax_slot_active)" ) || {
		mirax_err "Xray $NEW_VERSION does not take this config, nothing was changed"
		return 1
	}
	rm -f "$TMP_CONFIG"

	# With the VPN down there is nothing to lose.
	mirax_xray_running || return 0
	_xray_room_in_memory || return 1

	node="$(mirax_get main active_node)"
	if ms="$(XRAY_BIN="$XRAY_NEW"; mirax_ping_one "$node")" && [ -n "$ms" ]; then
		mirax_log "Xray $NEW_VERSION gets through to the node, $ms ms"
		return 0
	fi
	# Is it the version or the node?
	if ms="$(mirax_ping_one "$node")" && [ -n "$ms" ]; then
		mirax_err "Xray $NEW_VERSION does not get through to the node, the present one does ($ms ms); nothing was changed"
	else
		mirax_err "the node does not answer now, so Xray $NEW_VERSION cannot be judged; nothing was changed"
	fi
	return 1
}

# Put it in place, give it the traffic and look at how it does.
_xray_swap() {
	local old had='' pid
	old="$(xray_version)"

	# There is an Xray under the usual name at every moment, and while the
	# other name exists the new one is on trial: see xray_recover.
	if [ -e "$XRAY_BIN" ]; then
		ln -f "$XRAY_BIN" "$XRAY_OLD" || { mirax_err "cannot keep the present Xray, nothing was changed"; return 1; }
		had=1
	fi
	mv -f "$XRAY_NEW" "$XRAY_BIN" || { rm -f "$XRAY_OLD"; mirax_err "the new Xray could not be put in place"; return 1; }
	sync

	if mirax_wanted && [ -s "$MIRAX_NODES" ] && ! _xray_works; then
		mirax_err "Xray $NEW_VERSION does not work out${old:+, going back to $old}"
		pid="$(mirax_xray_pid)"
		if [ -n "$had" ]; then xray_put_back; else rm -f "$XRAY_BIN"; fi
		if [ -n "$old" ] && engine_apply; then
			mirax_err "went back to Xray $old"
			return 1
		fi
		# Better no VPN than the engine that was just found to be no good.
		if [ -z "$old" ] || { [ -n "$pid" ] && [ "$(mirax_xray_pid)" = "$pid" ]; }; then
			mirax_steering_down
			xray_stop
		fi
		mirax_err "${old:+went back to Xray $old, but }the VPN did not come up yet"
		return 1
	fi

	rm -f "$XRAY_OLD"
	[ -z "$old" ] || [ "$old" = "$NEW_VERSION" ] || echo "$old" > "$XRAY_PREVIOUS"
	echo "$NEW_SUM  $NEW_VERSION" > "$XRAY_ORIGIN"
	_xray_tell_opkg
	[ -s "$XRAY_LATEST" ] && _xray_note_latest "$(cat "$XRAY_LATEST")"
	sync
	mirax_log "Xray ${old:+$old -> }$NEW_VERSION"
}

_xray_works() {
	local before pid dns name left try
	before="$(mirax_xray_pid)"
	XRAY_TRIAL=1
	engine_apply
	left=$?
	XRAY_TRIAL=''
	[ "$left" = 0 ] || return 1
	pid="$(mirax_xray_pid)" && [ "$pid" != "$before" ] || { mirax_err "the new Xray did not take over"; return 1; }

	# Until the old engine is gone it answers for the new one.
	left=$(($(mirax_get main drain_seconds 8) + 10))
	while [ "$left" -gt 0 ] && [ -n "$before" ] && kill -0 "$before" 2>/dev/null \
		&& [ "$(mirax_xray_pid)" = "$pid" ]; do
		sleep 1
		left=$((left - 1))
	done
	[ "$(mirax_xray_pid)" != "$pid" ] || sleep 2

	[ "$(mirax_xray_pid)" = "$pid" ] || { mirax_err "the new Xray died"; return 1; }
	mirax_steering_complete || { mirax_err "the proxy rules are incomplete"; return 1; }

	# Every name on the LAN is asked for here.
	dns="$(mirax_engine_dns "$(mirax_slot_active)")"
	[ -n "$dns" ] || return 0
	name="${PROBE_URL#*://}"; name="${name%%/*}"
	for try in 1 2 3 4; do
		# An answer without an address counts as success for nslookup.
		nslookup -type=a "$name" "$dns" 2>/dev/null \
			| awk '/^Name:/ { n = 1 } n && /^Address/ { ok = 1 } END { exit !ok }' && return 0
		sleep 2
	done
	mirax_err "names do not resolve through the new Xray"
	return 1
}

# opkg still counts the program as its own; let it know the right version.
_xray_tell_opkg() {
	local db=/usr/lib/opkg/status
	grep -qx 'Package: openwrt-xray' "$db" 2>/dev/null || return 0
	awk -v v="$NEW_VERSION-1" '
		/^Package: / { ours = ($2 == "openwrt-xray") }
		ours && /^Version: / { $0 = "Version: " v }
		{ print }' "$db" > "$db.mirax" && [ -s "$db.mirax" ] && sync && mv "$db.mirax" "$db" || rm -f "$db.mirax"
}

xray_main() {
	local action="${1:-status}"
	shift 2>/dev/null
	case "$action" in
		status)
			printf 'installed:    %s\n' "$(xray_version || echo none)"
			printf 'previous:     %s\n' "$(cat "$XRAY_PREVIOUS" 2>/dev/null || echo none)"
			printf 'newer:        %s\n' "$(cat "$XRAY_LATEST" 2>/dev/null || echo 'none known')" ;;
		update)   xray_update "$@" ;;
		rollback) xray_rollback ;;
		install)  [ -n "$1" ] || mirax_die "usage: mirax xray install <file>"; xray_install "$1" ;;
		look)     xray_look ;;
		*)        mirax_die "usage: mirax xray status|update [version]|rollback|install <file>" ;;
	esac
}
