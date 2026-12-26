#!/bin/sh
# mirax: zapret2 (nfqws2) as a part of mirax.
#
# Sites blocked by DPI do not need a tunnel: their traffic leaves directly and
# nfqws2 rearranges the first packets so that the filter does not recognise
# them. It works on everything that leaves through the WAN - for a LAN whose
# traffic Xray sends out directly as well as for one with the VPN off - except
# the VPN's own tunnel, which Xray marks (see tunnel_mark in mirax.uc).
#
# The program and its Lua files come from the author's releases and are kept
# here by version, so that an update can be tried and taken back.

. /usr/lib/mirax/common.sh
. /usr/lib/mirax/rulesets.sh

ZAPRET_DIR="$MIRAX_DIR/zapret"               # strategies/ lists/ fake/, the user's
ZAPRET_LIB='/usr/lib/mirax-zapret'           # v1.0.9/ v0.9.2/ current previous
ZAPRET_RUN='/var/run/mirax-zapret'           # what runs, readable for nfqws2
ZAPRET_STAGE='/tmp/mirax/zapret.stage'       # what the panel wants saved
ZAPRET_TABLE='mirax_zapret'
ZAPRET_INIT='/etc/init.d/mirax-zapret'
ZAPRET_GEN='/usr/share/mirax/gen-zapret.uc'
ZAPRET_DEFAULTS='/usr/share/mirax/zapret'
ZAPRET_STOPPED="$MIRAX_STATE/zapret.stopped"
ZAPRET_LATEST='/tmp/mirax/zapret.latest'
ZAPRET_CHECK='/tmp/mirax/zapret.check.json'
ZAPRET_LOCK='/var/lock/mirax-zapret.lock'
ZAPRET_RELEASES='https://api.github.com/repos/bol-van/zapret2/releases'

# The separate package this replaces.
ZAPRET_OLD='/opt/zapret2'
ZAPRET_OLD_INIT='/etc/init.d/zapret2'

zapret_enabled() { [ "$(mirax_get zapret enabled 0)" = 1 ]; }
zapret_wanted()  { zapret_enabled && [ ! -e "$ZAPRET_STOPPED" ]; }

zapret_set() {
	[ -n "$(uci -q get mirax.zapret)" ] || \
		flock "$MIRAX_UCI_LOCK" sh -c 'uci set mirax.zapret=zapret && uci commit mirax'
	mirax_set zapret "$1" "$2"
}

# $1 current|previous. Echoes the version, or fails.
zapret_version() {
	local v
	v="$(readlink "$ZAPRET_LIB/$1")" && [ -x "$ZAPRET_LIB/$v/nfqws2" ] && echo "$v"
}

zapret_lock() {
	[ -n "$ZAPRET_LOCKED" ] && return 0
	mkdir -p "$(dirname "$ZAPRET_LOCK")"
	exec 6>"$ZAPRET_LOCK"
	local left="${1:-60}"
	while ! flock -n 6; do
		[ "$left" -gt 0 ] || {
			exec 6>&-
			[ "${1:-60}" -lt 60 ] || mirax_err "another zapret operation is still running"
			return 1
		}
		sleep 1
		left=$((left - 1))
	done
	ZAPRET_LOCKED=1
	_zapret_recover
}

zapret_unlock() {
	[ -n "$ZAPRET_LOCKED" ] || return 0
	exec 6>&-
	ZAPRET_LOCKED=''
}

# ---- surviving a power cut -------------------------------------------------------

# Replace the user's files by $1 as a whole. Whenever the power goes, one
# complete set is left: under its own name, or under one _zapret_recover knows.
_zapret_swap() {
	sync
	if [ -d "$ZAPRET_DIR" ]; then
		rm -rf "$ZAPRET_DIR.old"
		mv "$ZAPRET_DIR" "$ZAPRET_DIR.old" || return 1
	fi
	mv "$1" "$ZAPRET_DIR" || { mv "$ZAPRET_DIR.old" "$ZAPRET_DIR"; return 1; }
	sync
}

# Finish or undo what was cut short. Runs with the lock held, so whoever left
# it like this is gone.
_zapret_recover() {
	local d old prev
	if [ ! -d "$ZAPRET_DIR" ]; then
		for d in "$ZAPRET_DIR.old" "$ZAPRET_DIR.new"; do
			[ -n "$(ls "$d/strategies" 2>/dev/null)" ] || continue
			mv "$d" "$ZAPRET_DIR"
			mirax_err "zapret: an interrupted save was undone"
			break
		done
	fi

	# A version on trial when its judge disappeared.
	[ -f "$ZAPRET_LIB/trying" ] || return 0
	read -r old prev < "$ZAPRET_LIB/trying"
	if [ -n "$old" ] && [ -x "$ZAPRET_LIB/$old/nfqws2" ]; then
		_zapret_link "$old" current
		[ -n "$prev" ] && _zapret_link "$prev" previous
		# What runs was built for the other one.
		rm -f "$ZAPRET_RUN/table.nft"
		mirax_err "zapret: an interrupted update was undone, back to $old"
	fi
	rm -f "$ZAPRET_LIB/trying"
	return 0
}

# ---- state -------------------------------------------------------------------

# One pid per running strategy.
zapret_pids() {
	grep -ls "^$ZAPRET_LIB/[^/]*/nfqws2" /proc/[0-9]*/cmdline | cut -d/ -f3
}

zapret_steering() { nft list table inet "$ZAPRET_TABLE" >/dev/null 2>&1; }

zapret_running() {
	local want
	want="$(ls "$ZAPRET_RUN/args" 2>/dev/null | wc -l)"
	[ "$want" -gt 0 ] && [ "$(zapret_pids | wc -l)" = "$want" ] && zapret_steering
}

# Up, and still the same processes a moment later.
zapret_stable() {
	local i=0 before
	while [ "$i" -lt 10 ]; do
		zapret_running && break
		sleep 1
		i=$((i + 1))
	done
	before="$(zapret_pids)"
	sleep 3
	zapret_running && [ "$(zapret_pids)" = "$before" ] && return 0
	mirax_err "nfqws2 does not stay up: $(logread -e nfqws2 2>/dev/null | tail -1 | cut -c1-200)"
	return 1
}

# Interfaces that lead to the internet.
zapret_wan() {
	local set
	set="$(mirax_get zapret wan_device)"
	[ -n "$set" ] && { echo "$set"; return; }
	{
		ubus call network.interface dump 2>/dev/null | ucode -e '
			import { stdin } from "fs";
			let d = {};
			try { d = json(stdin.read("all")); } catch (e) {}
			for (let i in d.interface ?? [])
				if (i.up && length(filter(i.route ?? [], r => r.mask == 0)))
					print((i.l3_device ?? i.device) + "\n");'
		# BusyBox ip lists every route when asked for the default one.
		ip route show 2>/dev/null | sed -n 's/^default .*dev \([^ ]*\).*/\1/p'
	} | sort -u | tr '\n' ' '
}

# The old package would work on the same packets.
zapret_old_active() {
	[ -x "$ZAPRET_OLD_INIT" ] || return 1
	# Not by its nft table: an empty one stays behind when it is stopped.
	"$ZAPRET_OLD_INIT" enabled 2>/dev/null \
		|| [ -n "$(grep -ls "^$ZAPRET_OLD/[^ ]*nfqws2" /proc/[0-9]*/cmdline)" ]
}

# ---- building ----------------------------------------------------------------

# Read the arguments of one strategy into the caller's positional parameters:
#   eval "$(_zapret_args file)"
_zapret_args() {
	echo 'set --'
	sed "s/'/'\\\\''/g; s/.*/set -- \"\$@\" '&'/" "$1"
}

# Build from $1 (default: what is stored) with engine $2 (default: current) and
# prove that nft and nfqws2 accept it. The result waits in $ZAPRET_RUN.new.
_zapret_build() {
	local src="${1:-$ZAPRET_DIR}" engine new="$ZAPRET_RUN.new" f name out
	engine="$ZAPRET_LIB/${2:-$(zapret_version current)}"

	[ -x "$engine/nfqws2" ] || { mirax_err "zapret2 is not installed"; return 1; }

	rm -rf "$new"
	mkdir -p "$new/args" "$new/lists" "$new/fake"
	chmod -R 755 "$new"

	# shellcheck disable=SC2046
	out="$(umask 022; ucode "$ZAPRET_GEN" "$src" "$engine" "$new" $(zapret_wan) 2>&1)" || {
		mirax_err "zapret: ${out:-the settings could not be read}"
		return 1
	}
	[ -n "$out" ] && printf '%s\n' "$out" | while read -r f; do mirax_log "zapret: ${f#mirax: }"; done

	out="$(nft -c -f "$new/table.nft" 2>&1)" || {
		mirax_err "zapret: nft does not accept the rules: $(printf '%s' "$out" | head -2 | tr '\n' ' ')"
		return 1
	}

	for f in "$new"/args/*; do
		name="${f##*/}"
		# The first looks at options and files, the second at the Lua part.
		out="$(eval "$(_zapret_args "$f")"; "$engine/nfqws2" "$@" --dry-run 2>&1 </dev/null \
			&& "$engine/nfqws2" "$@" --intercept=0 2>&1 </dev/null)" || {
			mirax_err "zapret: nfqws2 does not accept $name: $(printf '%s\n' "$out" \
				| grep -vE '^(LUA |JIT:|Loaded |[Ll]oading |we have |github version|$)' | grep -vE '^ *--' | tail -2 | tr '\n' ' ' | cut -c1-300)"
			return 1
		}
		# Verified where it was built, used where it will run.
		sed -i "s#$new/#$ZAPRET_RUN/#g" "$f"
	done

	echo "$engine" > "$new/engine"
}

# Put what was built in place. nfqws2 re-reads a changed list by itself, so
# lists are only touched when they differ and nothing restarts over them.
_zapret_install() {
	local new="$ZAPRET_RUN.new" dir f
	mkdir -p "$ZAPRET_RUN/args" "$ZAPRET_RUN/lists" "$ZAPRET_RUN/fake"
	chmod 755 "$ZAPRET_RUN" "$ZAPRET_RUN"/*/

	for dir in lists fake args; do
		for f in "$new/$dir"/*; do
			[ -f "$f" ] || continue
			cmp -s "$f" "$ZAPRET_RUN/$dir/${f##*/}" || { chmod 644 "$f"; mv "$f" "$ZAPRET_RUN/$dir/${f##*/}"; }
		done
	done
	# Compared by name: what moved is gone from the new directory by now.
	for f in "$ZAPRET_RUN"/args/*; do
		[ -f "$f" ] && ! grep -qxF "${f##*/}" "$new/names" && rm -f "$f"
	done
	mv "$new/table.nft" "$ZAPRET_RUN/table.nft"
	mv "$new/engine" "$ZAPRET_RUN/engine"
	rm -rf "$new"
}

zapret_build() {
	_zapret_build "$@" || { rm -rf "$ZAPRET_RUN.new"; return 1; }
	ls "$ZAPRET_RUN.new/args" > "$ZAPRET_RUN.new/names"
}

# Bring what runs in line with $ZAPRET_RUN. procd restarts only the instances
# whose command line changed.
_zapret_start() {
	mkdir -p "$MIRAX_STATE"
	rm -f "$ZAPRET_STOPPED"
	"$ZAPRET_INIT" start
	zapret_stable
}

# ---- everyday operations -------------------------------------------------------

# Rebuild from what is stored. Whatever is wrong with it, what runs keeps running.
zapret_apply() {
	zapret_lock || return 1
	zapret_build || { zapret_running && mirax_err "zapret keeps working on the previous settings"; return 1; }
	if ! zapret_wanted; then
		rm -rf "$ZAPRET_RUN.new"
		mirax_log "zapret: saved; it takes effect when zapret is turned on"
		return 0
	fi
	_zapret_install
	_zapret_start || return 1
	mirax_log "zapret $(zapret_version current) works, $(ls "$ZAPRET_RUN/args" | wc -l) strategies"
}

# After a change on the VPN side: the list of its sites is one of ours.
zapret_follow() {
	zapret_wanted && [ -n "$(zapret_version current)" ] || return 0
	grep -q '/lists/vpn\.txt' "$ZAPRET_RUN"/args/* 2>/dev/null || return 0
	( zapret_apply ) >/dev/null 2>&1
	return 0
}

# Take over what the panel left in $ZAPRET_STAGE, if it works.
zapret_save() {
	local new="$ZAPRET_DIR.new" dir f auto cover rc=0
	[ -d "$ZAPRET_STAGE" ] || { mirax_err "there is nothing to save"; return 1; }
	zapret_lock || return 1

	# Start from what is stored: the page sends only what it shows. Every copy
	# is checked - on a full flash half a list would still be a valid list.
	rm -rf "$new"
	mkdir -p "$ZAPRET_DIR"
	cp -r "$ZAPRET_DIR" "$new" && mkdir -p "$new/strategies" "$new/lists" || rc=1
	for dir in strategies lists; do
		for f in "$ZAPRET_STAGE/$dir"/*; do
			[ -f "$f" ] || continue
			# Empty strategy: deleted. An empty list is still a list.
			if [ "$dir" = strategies ] && [ ! -s "$f" ]; then rm -f "$new/$dir/${f##*/}"
			else cp "$f" "$new/$dir/${f##*/}" || rc=1; fi
		done
	done
	auto="$(sed -n 's/^auto_update \([01]\)$/\1/p' "$ZAPRET_STAGE/options" 2>/dev/null)"
	cover="$(sed -n 's/^cover_vpn \([01]\)$/\1/p' "$ZAPRET_STAGE/options" 2>/dev/null)"
	rm -rf "$ZAPRET_STAGE"
	[ "$rc" = 0 ] || { rm -rf "$new"; mirax_err "zapret: no space left to save this, nothing was changed"; return 1; }

	if [ -n "$(zapret_version current)" ]; then
		zapret_build "$new" || rc=1
		rm -rf "$ZAPRET_RUN.new"
	fi
	[ "$rc" = 0 ] || { rm -rf "$new"; mirax_err "zapret: nothing was changed"; return 1; }

	_zapret_swap "$new" || { mirax_err "zapret: could not store this"; return 1; }
	[ -n "$auto" ] && zapret_set auto_update "$auto"
	[ -n "$cover" ] && zapret_set cover_vpn "$cover"

	if [ -n "$(zapret_version current)" ] && ! zapret_apply; then
		mv "$ZAPRET_DIR.old" "$new" && _zapret_swap "$new"
		zapret_apply
		mirax_err "zapret: went back to the previous settings"
		return 1
	fi
	rm -rf "$ZAPRET_DIR.old"
}

_zapret_seed() {
	local dir f
	for dir in strategies lists; do
		mkdir -p "$ZAPRET_DIR/$dir"
		[ -n "$(ls "$ZAPRET_DIR/$dir")" ] && [ "$dir" = strategies ] && return 0
		for f in "$ZAPRET_DEFAULTS/$dir"/*; do
			[ -e "$ZAPRET_DIR/$dir/${f##*/}" ] || cp "$f" "$ZAPRET_DIR/$dir/"
		done
	done
}

zapret_enable() {
	zapret_old_active && {
		mirax_err "the separate zapret2 package is at work - take it over with 'mirax zapret import'"
		return 1
	}
	_zapret_seed
	[ -n "$(zapret_version current)" ] || zapret_update || return 1

	zapret_set enabled 1
	"$ZAPRET_INIT" enabled || "$ZAPRET_INIT" enable
	mkdir -p "$MIRAX_STATE"
	rm -f "$ZAPRET_STOPPED"
	zapret_apply && return 0

	zapret_disable
	return 1
}

zapret_disable() {
	zapret_set enabled 0
	zapret_lock || return 1
	"$ZAPRET_INIT" stop
	rm -f "$ZAPRET_STOPPED"
	mirax_log "zapret is off"
}

# The WAN went up or down, or is another one now.
zapret_net() {
	local i list=''
	zapret_steering || return 0
	for i in $(zapret_wan); do list="$list${list:+, }\"$i\""; done
	{
		echo "flush set inet $ZAPRET_TABLE wanif"
		[ -n "$list" ] && echo "add element inet $ZAPRET_TABLE wanif { $list }"
	} | nft -f -
}

# The watchdog's look, once a minute. procd brings back a process that died;
# this is for the rules, and for an engine lost to a firmware upgrade.
zapret_check_up() {
	zapret_wanted || return 0
	if [ -z "$(zapret_version current)" ]; then
		[ "$(( $(date +%s) - $(date -r "$ZAPRET_LATEST" +%s 2>/dev/null || echo 0) ))" -gt 600 ] || return 0
		touch "$ZAPRET_LATEST"
		zapret_update && zapret_apply
		return
	fi
	zapret_running && [ ! -f "$ZAPRET_LIB/trying" ] && return 0
	# Busy means that somebody is at it right now.
	zapret_lock 0 || return 0
	zapret_running && [ -s "$ZAPRET_RUN/table.nft" ] && return 0
	mirax_err "zapret is not complete, putting it back"
	[ -s "$ZAPRET_RUN/table.nft" ] || { zapret_build && _zapret_install; } || return 1
	_zapret_start
}

# ---- does it help? ---------------------------------------------------------------

# Ask some sites the way a direct visitor does. The router's own requests never
# go through the VPN, so this is about zapret alone. Echoes how many answered.
zapret_test() {
	local sites s dir=/tmp/mirax/zapret.check n=0 pids=''
	sites="$(uci -q get mirax.zapret.check_site)"
	[ -n "$sites" ] || sites='www.youtube.com redirector.googlevideo.com discord.com'

	rm -rf "$dir"; mkdir -p "$dir"
	for s in $sites; do
		case "$s" in *[!A-Za-z0-9.:/_-]*) continue ;; esac
		(
			case "$s" in http*://*) url="$s" ;; *) url="https://$s/" ;; esac
			r="$(curl -s -o /dev/null --connect-timeout 6 -m 10 -w '%{http_code} %{time_total}' "$url")" || r="000 0"
			echo "$s $r" > "$dir/$n"
		) 6>&- 8>&- 9>&- &
		pids="$pids $!"
		n=$((n + 1))
	done
	[ -n "$pids" ] && wait $pids

	cat "$dir"/* 2>/dev/null | awk '
		BEGIN { printf "{ \"at\": '"$(date +%s)"', \"sites\": [" }
		{ printf "%s{ \"site\": \"%s\", \"ok\": %s, \"code\": %d, \"ms\": %d }", (NR > 1 ? ", " : " "),
			$1, ($2 != "000" ? "true" : "false"), $2, $3 * 1000 }
		END { print " ] }" }' > "$ZAPRET_CHECK.new"
	mv "$ZAPRET_CHECK.new" "$ZAPRET_CHECK"
	cat "$dir"/* 2>/dev/null | awk '$2 != "000"' | wc -l
	rm -rf "$dir"
}

# ---- versions ----------------------------------------------------------------------

# Download, directly if that works and through the VPN if it does not: the
# source is itself among the things that get slowed down.
_zapret_get() {
	local url="$1" out="$2" max="$3"
	if [ -z "$ZAPRET_TUNNEL" ]; then
		curl -fsSL --connect-timeout 10 --speed-limit 20000 --speed-time 15 -m 240 \
			--max-filesize "$max" -o "$out" "$url" 2>/dev/null && return 0
		[ -s "$MIRAX_NODES" ] && [ -x "$XRAY_BIN" ] || return 1
		mirax_log "no luck directly, trying through the VPN"
		mirax_bootstrap_start || return 1
		ZAPRET_TUNNEL=1
	fi
	curl -fsSL --connect-timeout 10 -m 240 --max-filesize "$max" \
		-x "$(mirax_bootstrap_url)" -o "$out" "$url" 2>/dev/null
}

# What the author's newest release is: "<tag> <url> <sha256>", into file $2.
# Not on stdout: in a $( ) the tunnel would be lost with the subshell.
_zapret_release() {
	local tag="$1" out="$2" json=/tmp/mirax/zapret.json url
	url="$(mirax_get zapret release_url "$ZAPRET_RELEASES")"
	mkdir -p /tmp/mirax
	_zapret_get "$url/${tag:+tags/}${tag:-latest}" "$json" 4194304 || {
		mirax_err "zapret: cannot reach the release page"
		return 1
	}
	ucode -e '
		import { readfile } from "fs";
		let r;
		try { r = json(readfile(ARGV[0])); } catch (e) { exit(1); }
		if (!match(r?.tag_name ?? "", /^v[0-9][0-9.]*$/)) exit(1);
		for (let a in r.assets ?? []) {
			let sum = match(a.digest ?? "", /^sha256:([0-9a-f]+)$/);
			if (match(a.name, /-openwrt-embedded\.tar\.gz$/) && sum && length(sum[1]) == 64) {
				print(r.tag_name, " ", a.browser_download_url, " ", sum[1], "\n");
				exit(0);
			}
		}
		exit(1);' -- "$json" > "$out" || {
		rm -f "$json"
		mirax_err "zapret: the release page makes no sense"
		return 1
	}
	rm -f "$json"
}

zapret_arch() {
	local a
	a="$(. /etc/openwrt_release; echo "$DISTRIB_ARCH")"
	case "$a" in
		aarch64*)  echo linux-arm64 ;;
		arm*)      echo linux-arm ;;
		x86_64)    echo linux-x86_64 ;;
		i386*)     echo linux-x86 ;;
		mips64*)   echo linux-mips64 ;;
		mipsel*)   echo linux-mipsel ;;
		mips*)     echo linux-mips ;;
		riscv64*)  echo linux-riscv64 ;;
		powerpc*)  echo linux-ppc ;;
		*)         return 1 ;;
	esac
}

# Fetch a release into $ZAPRET_LIB/<tag>. Echoes the tag.
_zapret_fetch() {
	local tag url sum arch top tmp="$1" want="$2"
	_zapret_release "$want" "$tmp/rel" || return 1
	read -r tag url sum < "$tmp/rel"
	echo "$tag" > "$ZAPRET_LATEST"
	[ -x "$ZAPRET_LIB/$tag/nfqws2" ] && { echo "$tag"; return 0; }

	arch="$(zapret_arch)" || { mirax_err "zapret2 has no build for this router"; return 1; }
	mirax_log "downloading zapret2 $tag"
	_zapret_get "$url" "$tmp/z.tgz" 33554432 || { mirax_err "zapret: the download failed"; return 1; }
	[ "$(sha256sum "$tmp/z.tgz" | cut -d' ' -f1)" = "$sum" ] || {
		mirax_err "zapret: the download is damaged (checksum), ignoring it"
		return 1
	}

	top="$(tar -tzf "$tmp/z.tgz" 2>/dev/null | head -1 | cut -d/ -f1)"
	case "$top" in ''|.|..|-*) mirax_err "zapret: unexpected archive"; return 1 ;; esac
	# Just what is needed, by name: unpacked, the whole of it is some 20MB.
	tar -tzf "$tmp/z.tgz" 2>/dev/null \
		| grep -E "^[^/]+/(binaries/$arch/nfqws2|lua/[^/]+|files/fake/[^/]+)\$" > "$tmp/want"
	grep -q '/nfqws2$' "$tmp/want" && tar -xzf "$tmp/z.tgz" -C "$tmp" -T "$tmp/want" 2>/dev/null || {
		mirax_err "zapret: the archive has no $arch build"
		return 1
	}
	rm -f "$tmp/z.tgz"
	_zapret_add "$tag" "$tmp/$top/binaries/$arch/nfqws2" "$tmp/$top/lua" "$tmp/$top/files/fake" || return 1
	echo "$tag"
}

# $1 version, $2 binary, $3 lua directory, $4 directory with fakes
_zapret_add() {
	local dir="$ZAPRET_LIB/$1" need free
	"$2" --version >/dev/null 2>&1 || { mirax_err "zapret2 $1 does not run on this router"; return 1; }

	mkdir -p "$ZAPRET_LIB"
	need="$(du -sk "$2" "$3" "$4" | awk '{ s += $1 } END { print s }')"
	free="$(df -k "$ZAPRET_LIB" | awk 'END { print $4 }')"
	[ "$free" -gt "$((need + 512))" ] || { mirax_err "zapret2 $1 needs ${need}KB, only ${free}KB of storage are free"; return 1; }

	rm -rf "$dir.new"
	mkdir -p "$dir.new/lua" "$dir.new/fake"
	cp "$2" "$dir.new/nfqws2" && cp "$3"/zapret-*.lua* "$dir.new/lua/" && cp "$4"/*.bin "$dir.new/fake/" || {
		rm -rf "$dir.new"
		mirax_err "zapret2 $1 could not be stored"
		return 1
	}
	chown -R root:root "$dir.new"
	chmod 755 "$dir.new" "$dir.new/nfqws2" "$dir.new/lua" "$dir.new/fake"
	chmod 644 "$dir.new"/lua/* "$dir.new"/fake/*
	rm -rf "$dir"
	mv "$dir.new" "$dir"
}

_zapret_link() {
	ln -sfn "$1" "$ZAPRET_LIB/$2"
}

# Only the version in use and the one before it stay.
_zapret_prune() {
	local d v
	for d in "$ZAPRET_LIB"/*/; do
		d="${d%/}"; v="${d##*/}"
		[ -L "$d" ] && continue
		[ "$v" = "$(readlink "$ZAPRET_LIB/current")" ] || [ "$v" = "$(readlink "$ZAPRET_LIB/previous")" ] || rm -rf "$d"
	done
}

# Move to version $1. With $2 set, also compare how many sites answer before and
# after: a new version can start fine and still no longer get past the filter.
zapret_use() {
	local new="$1" compare="$2" old before after
	old="$(zapret_version current)"
	[ -x "$ZAPRET_LIB/$new/nfqws2" ] || { mirax_err "zapret2 $new is not here"; return 1; }
	[ "$new" = "$old" ] && return 0
	zapret_lock || return 1

	if [ -n "$old" ]; then
		zapret_build "$ZAPRET_DIR" "$new" || {
			rm -rf "$ZAPRET_RUN.new"
			mirax_err "zapret2 $new does not take these strategies, staying with $old"
			return 1
		}
	fi

	if [ -z "$old" ] || ! zapret_wanted || ! zapret_running; then
		rm -rf "$ZAPRET_RUN.new"
		[ -n "$old" ] && _zapret_link "$old" previous
		_zapret_link "$new" current
		_zapret_prune
		mirax_log "zapret2 $new installed"
		return 0
	fi

	[ -n "$compare" ] && before="$(zapret_test)"
	# Until it is judged, the way back is on record.
	echo "$old $(readlink "$ZAPRET_LIB/previous")" > "$ZAPRET_LIB/trying"
	sync
	_zapret_link "$new" current
	_zapret_install
	if _zapret_start; then
		[ -n "$compare" ] || before=0
		after="$before"
		[ -n "$compare" ] && after="$(zapret_test)"
		# One failed request proves nothing; look twice.
		[ "$after" -lt "$before" ] && { sleep 3; after="$(zapret_test)"; }
		if [ "$after" -ge "$before" ]; then
			_zapret_link "$old" previous
			rm -f "$ZAPRET_LIB/trying"
			_zapret_prune
			mirax_log "zapret2 $old -> $new${compare:+, $after site(s) answer (before: $before)}"
			return 0
		fi
		mirax_err "with zapret2 $new only $after site(s) answer instead of $before"
	fi

	_zapret_link "$old" current
	rm -f "$ZAPRET_LIB/trying"
	zapret_build && _zapret_install && _zapret_start
	mirax_err "zapret: went back to $old"
	return 1
}

# $1 a tag, or nothing for the newest
zapret_update() {
	local tmp tag rc
	mkdir -p /tmp/mirax
	[ "$(mirax_mem_available)" -ge 24 ] || { mirax_err "not enough free memory to update zapret"; return 1; }
	tmp="$(mktemp -d /tmp/mirax/zapret.XXXXXX)" || return 1
	ZAPRET_TUNNEL=''
	# In this shell, not in $( ): the tunnel is shared by both downloads.
	_zapret_fetch "$tmp" "$1" > "$tmp/tag"
	rc=$?
	tag="$(cat "$tmp/tag")"
	[ -n "$ZAPRET_TUNNEL" ] && mirax_bootstrap_stop
	rm -rf "$tmp"
	[ "$rc" = 0 ] || return 1

	if [ "$tag" = "$(zapret_version current)" ]; then
		mirax_log "zapret2 $tag is the newest version"
		return 0
	fi
	zapret_use "$tag" compare
}

zapret_rollback() {
	local v
	v="$(zapret_version previous)" || { mirax_err "there is no previous version of zapret2"; return 1; }
	zapret_use "$v"
}

# Once a night: is there something new? Installed only if asked to.
zapret_nightly() {
	local rel
	ZAPRET_TUNNEL=''
	if [ "$(mirax_get zapret auto_update 0)" = 1 ]; then
		zapret_update
		return
	fi
	mkdir -p /tmp/mirax
	_zapret_release '' /tmp/mirax/zapret.rel && rel="$(cut -d' ' -f1 /tmp/mirax/zapret.rel)"
	[ -n "$ZAPRET_TUNNEL" ] && mirax_bootstrap_stop
	rm -f /tmp/mirax/zapret.rel
	[ -n "$rel" ] && echo "$rel" > "$ZAPRET_LATEST"
}

zapret_nightly_due() {
	zapret_enabled || return 1
	case "$(date +%H)" in 04|05) ;; *) return 1 ;; esac
	[ "$(( $(date +%s) - $(date -r "$MIRAX_STATE/zapret.night" +%s 2>/dev/null || echo 0) ))" -gt 14400 ] || return 1
	touch "$MIRAX_STATE/zapret.night"
}

# ---- from the separate package, and back -------------------------------------------

# Its settings are shell: the config sets variables, custom.d scripts call
# functions to start daemons and add rules. Give them functions that write
# down what was asked for instead.
_zapret_convert() {
	(
		OUT="$1"
		ZAPRET_BASE="$ZAPRET_OLD"
		ZAPRET_RW="$ZAPRET_OLD"
		. "$ZAPRET_OLD/common/base.sh"
		. "$ZAPRET_OLD/config"

		# Which sites it works on may be said outside of the strategy.
		case "$MODE_FILTER" in
			ipset) echo "MODE_FILTER=ipset" >> "$OUT/unknown" ;;
			autohostlist)
				case "$NFQWS2_OPT" in *'<HOSTLIST'*) echo "MODE_FILTER=autohostlist" >> "$OUT/unknown" ;; esac ;;
			hostlist)
				. "$ZAPRET_OLD/common/list.sh"
				filter_apply_hostlist_target NFQWS2_OPT ;;
		esac
		[ "$DISABLE_IPV6" = 0 ] && echo 1 > "$OUT/ipv6"

		# $1 options. Paths become names in our directories.
		options() {
			printf '%s\n' "$1" | sed \
				-e 's/<HOSTLIST[A-Z_]*>//g' -e 's/\.txt\.gz/.txt/g' \
				-e "s#$ZAPRET_OLD/ipset/zapret[-_]hosts\.txt#{lists}/all.txt#g" \
				-e "s#$ZAPRET_OLD/ipset/zapret[-_]hosts[-_]\(hosts_\)\{0,1\}#{lists}/#g" \
				-e "s#$ZAPRET_OLD/ipset/zapret_ipset_\(ipset_\)\{0,1\}#{lists}/ip_#g" \
				-e "s#$ZAPRET_OLD/files/fake/#{fake}/#g" \
				-e "s#$ZAPRET_OLD/lua/#{lua}/#g" \
				-e 's/[[:space:]][[:space:]]*/ /g' \
				-e 's/ *--new */\n--new /g' | sed 's/^ *//; s/ *$//; /^$/d'
		}
		count() { case "$1" in keepalive) echo all ;; '') echo 0 ;; *) echo "$1" ;; esac; }

		n=80
		alloc_dnum() { eval "$1=0"; }
		alloc_qnum() { eval "$1=0"; }
		do_nfqws() { [ "$1" = 0 ] || options "$(echo "$3" | sed 's/--qnum=[0-9]*//')" >> "$FILE.opt"; }
		run_nfqws() { do_nfqws 1 "$@"; }
		nft_fw_nfqws_post() {
			[ -z "$1" ] || [ "$DISABLE_IPV4" = 1 ] || echo "@match4 $1" >> "$FILE.nft"
		}
		nft_fw_nfqws_pre() { echo "incoming" >> "$FILE.bad"; }
		nft_fw_nfqws_both() { nft_fw_nfqws_post "$1" "$2" "$3"; nft_fw_nfqws_pre; }

		if [ "$NFQWS2_ENABLE" = 1 ]; then
			{
				echo "# Основная"
				[ -n "$NFQWS2_PORTS_TCP" ] && echo "@tcp $NFQWS2_PORTS_TCP out=$(count "$NFQWS2_TCP_PKT_OUT") in=$(count "$NFQWS2_TCP_PKT_IN")"
				[ -n "$NFQWS2_PORTS_UDP" ] && echo "@udp $NFQWS2_PORTS_UDP out=$(count "$NFQWS2_UDP_PKT_OUT") in=$(count "$NFQWS2_UDP_PKT_IN")"
				options "$NFQWS2_OPT"
			} > "$OUT/strategies/90-main.conf"
		fi

		# Each script puts its rules in front of those before it.
		[ "$DISABLE_CUSTOM" = 1 ] || for script in "$ZAPRET_OLD"/init.d/openwrt/custom.d/*; do
			[ -f "$script" ] || continue
			name="$(basename "$script" .sh | sed 's/^[0-9]*-//; s/[^A-Za-z0-9_-]/-/g')"
			FILE="$OUT/$name"
			unset -f zapret_custom_daemons zapret_custom_firewall_nft
			. "$script"
			type zapret_custom_daemons >/dev/null 2>&1 && zapret_custom_daemons 1
			type zapret_custom_firewall_nft >/dev/null 2>&1 && zapret_custom_firewall_nft
			if [ -s "$FILE.opt" ] && [ -s "$FILE.nft" ] && [ ! -e "$FILE.bad" ]; then
				case "$name" in
					stun4all*)              title='Звонки (STUN)' ;;
					*discord*voice*)        title='Голос в Discord' ;;
					dsmedia*|discord?media*) title='Медиа Discord' ;;
					*)                      title="$name" ;;
				esac
				{ echo "# $title"; cat "$FILE.nft" "$FILE.opt"; } > "$OUT/strategies/$n-$name.conf"
				n=$((n - 1))
			else
				echo "$name" >> "$OUT/left"
			fi
			rm -f "$FILE.opt" "$FILE.nft" "$FILE.bad"
		done
	) >/dev/null
}

# The profile meant for everything gets the VPN's sites as well.
_zapret_cover_vpn() {
	local file="$1/strategies/90-main.conf" line
	[ -f "$file" ] || return 0
	line="$(grep -n -- '--name=global ' "$file" | head -1 | cut -d: -f1)"
	[ -n "$line" ] || line="$(awk '/--filter-tcp/ { n = gsub(/--hostlist=/, "&"); if (n > m) { m = n; at = NR } } END { print at }' "$file")"
	[ -n "$line" ] && sed -i "${line}s# --hostlist=# --hostlist={lists}/vpn.txt --hostlist=#" "$file"
}

# $* addresses zapret keeps away from
_zapret_except() {
	flock "$MIRAX_UCI_LOCK" sh -c '
		uci -q delete mirax.zapret.exclude
		for n in $1; do uci add_list "mirax.zapret.exclude=$n"; done
		uci commit mirax' _ "$*"
}

zapret_import() {
	local new="$ZAPRET_DIR.new" bin="$ZAPRET_OLD/nfq2/nfqws2" ver name f ref was='' before after kept v6 except full=''

	[ -s "$ZAPRET_OLD/config" ] && [ -x "$bin" ] || { mirax_err "there is no zapret2 in $ZAPRET_OLD"; return 1; }
	zapret_lock || return 1

	mirax_log "reading the settings of the separate zapret2"
	rm -rf "$new"
	mkdir -p "$new/strategies" "$new/lists" "$new/fake"
	_zapret_convert "$new"
	[ -n "$(ls "$new/strategies")" ] || { rm -rf "$new"; mirax_err "no strategy found in $ZAPRET_OLD"; return 1; }
	[ -s "$new/left" ] && {
		mirax_err "not taken over, please look at them by hand: $(tr '\n' ' ' < "$new/left")"
		rm -f "$new/left"
	}
	if [ -s "$new/unknown" ]; then
		mirax_err "not understood: $(cat "$new/unknown"). Put the sites into a list of the strategy (--hostlist=) first"
		rm -rf "$new"
		return 1
	fi
	if grep -q "$ZAPRET_OLD" "$new"/strategies/*; then
		mirax_err "not understood: $(grep -ho "[^ =]*$ZAPRET_OLD[^ ]*" "$new"/strategies/* | sort -u | tr '\n' ' ')"
		rm -rf "$new"
		return 1
	fi
	_zapret_cover_vpn "$new"

	# Lists and fakes the strategies refer to.
	for ref in $(grep -ho '{lists}/[A-Za-z0-9_.-]*' "$new"/strategies/* | sort -u); do
		name="${ref#*/}"
		[ "$name" = vpn.txt ] && continue
		for f in "$ZAPRET_OLD/ipset/zapret_hosts_hosts_$name" "$ZAPRET_OLD/ipset/zapret_hosts_$name" \
		         "$ZAPRET_OLD/ipset/zapret-hosts-$name" \
		         "$ZAPRET_OLD/ipset/zapret_ipset_ipset_${name#ip_}" "$ZAPRET_OLD/ipset/zapret_ipset_${name#ip_}"; do
			[ "$name" = all.txt ] && f="$ZAPRET_OLD/ipset/zapret-hosts.txt"
			[ -f "$f" ] && { cp "$f" "$new/lists/$name" || full=1; break; }
			[ -f "$f.gz" ] && { gzip -dc "$f.gz" > "$new/lists/$name" || full=1; break; }
		done
		[ -e "$new/lists/$name" ] || { mirax_log "zapret: list $name was missing, it is empty now"; : > "$new/lists/$name"; }
	done
	for ref in $(grep -ho '{fake}/[A-Za-z0-9_.-]*' "$new"/strategies/* | sort -u); do
		[ -f "$ZAPRET_OLD/files/fake/${ref#*/}" ] || continue
		cp "$ZAPRET_OLD/files/fake/${ref#*/}" "$new/fake/" || full=1
	done
	[ -z "$full" ] || { rm -rf "$new"; mirax_err "no space left to take the settings over"; return 1; }
	chmod 644 "$new"/*/* 2>/dev/null

	# The same program as before: what changes now is only who runs it.
	# Updating it is a separate step.
	ver="$("$bin" --version 2>/dev/null | sed -n 's/.*version \(v[0-9][0-9.]*\).*/\1/p' | head -1)"
	[ -n "$ver" ] || { rm -rf "$new"; mirax_err "cannot tell the version of $bin"; return 1; }
	kept="$(zapret_version current)"
	[ -x "$ZAPRET_LIB/$ver/nfqws2" ] || _zapret_add "$ver" "$bin" "$ZAPRET_OLD/lua" "$ZAPRET_OLD/files/fake" || { rm -rf "$new"; return 1; }

	# Settings of its own that are ours in the UCI file; back if this fails.
	v6="$(mirax_get zapret ipv6 0)"
	except="$(uci -q get mirax.zapret.exclude)"
	zapret_set ipv6 "$(cat "$new/ipv6" 2>/dev/null || echo 0)"
	_zapret_except "$(grep -hv '^#' "$ZAPRET_OLD/ipset/zapret-ip-exclude.txt" 2>/dev/null | tr '\n' ' ')"
	rm -f "$new/ipv6"

	zapret_build "$new" "$ver" || {
		rm -rf "$new"
		zapret_set ipv6 "$v6"
		_zapret_except "$except"
		mirax_err "the separate zapret2 stays as it was"
		return 1
	}

	zapret_old_active && { was=1; before="$(zapret_test)"; }

	_zapret_swap "$new" || { mirax_err "could not store the settings"; return 1; }
	if [ -d "$ZAPRET_DIR.old" ]; then
		# The first one is what was here before any import; it stays.
		[ -d "$ZAPRET_DIR.before-import" ] && name=last-import || name=before-import
		rm -rf "$ZAPRET_DIR.last-import"
		mv "$ZAPRET_DIR.old" "$ZAPRET_DIR.$name"
	fi
	[ -n "$kept" ] && [ "$kept" != "$ver" ] && _zapret_link "$kept" previous
	_zapret_link "$ver" current
	_zapret_install

	mirax_log "switching from the separate zapret2 to this one"
	[ -n "$was" ] && { "$ZAPRET_OLD_INIT" stop; "$ZAPRET_OLD_INIT" disable; } >/dev/null 2>&1
	zapret_set enabled 1
	"$ZAPRET_INIT" enabled || "$ZAPRET_INIT" enable

	if _zapret_start; then
		after="$(zapret_test)"
		[ "$after" -lt "${before:-0}" ] && { sleep 3; after="$(zapret_test)"; }
		if [ "$after" -ge "${before:-0}" ]; then
			_zapret_prune
			mirax_log "zapret2 $ver now runs inside mirax, $after site(s) answer (before: ${before:-?})"
			return 0
		fi
		mirax_err "only $after site(s) answer instead of $before"
	fi

	[ -n "$was" ] || { zapret_disable; return 1; }
	zapret_giveback
	return 1
}

# The separate package takes over again, exactly as it was left.
zapret_giveback() {
	[ -x "$ZAPRET_OLD_INIT" ] || { mirax_err "the separate zapret2 is not installed any more"; return 1; }
	zapret_disable || return 1
	"$ZAPRET_OLD_INIT" enable >/dev/null 2>&1
	"$ZAPRET_OLD_INIT" start >/dev/null 2>&1
	mirax_log "the separate zapret2 is at work again"
}

# ---- status ------------------------------------------------------------------------

zapret_status() {
	local kb
	if zapret_running; then
		kb="$(for p in $(zapret_pids); do awk '/^VmRSS:/ { print $2 }' "/proc/$p/status"; done | awk '{ s += $1 } END { print s }')"
		printf 'zapret:       %s, %d strategies, %dMB, on %s\n' "$(zapret_version current)" \
			"$(ls "$ZAPRET_RUN/args" | wc -l)" "$((kb / 1024))" "$(zapret_wan)"
	else
		printf 'zapret:       %s\n' "$(zapret_enabled && echo 'NOT RUNNING' || echo off)"
	fi
}

zapret_main() {
	local action="${1:-status}"
	shift 2>/dev/null
	case "$action" in
		status)   zapret_status ;;
		enable)   zapret_enable ;;
		disable)  zapret_disable ;;
		apply)    zapret_apply ;;
		build)    zapret_lock 5 && zapret_build && _zapret_install ;;
		save)     zapret_save ;;
		update)   zapret_update "$@" ;;
		rollback) zapret_rollback ;;
		test)     zapret_test >/dev/null; cat "$ZAPRET_CHECK" ;;
		import)   zapret_import ;;
		giveback) zapret_giveback ;;
		net)      zapret_net ;;
		nightly)  zapret_nightly ;;
		*)        mirax_die "usage: mirax zapret status|enable|disable|apply|update [version]|rollback|test|import|giveback" ;;
	esac
}
