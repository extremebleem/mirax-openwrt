#!/bin/sh
# mirax: measure how a node actually performs.
#
# Xray has no selector with a built-in delay test, so latency is measured the
# honest way: raise a throwaway tunnel on that node and time a real request
# through it. Slower than an API call, but it reports what the node does
# rather than what it claims.

. /usr/lib/mirax/common.sh
. /usr/lib/mirax/rulesets.sh

PROBE_URL='http://cp.cloudflare.com/generate_204'
PING_CACHE='/tmp/mirax/pings.json'
PING_LOCK='/tmp/mirax/pings.running'

# $1 node tag (empty = active). Echoes milliseconds, or nothing on failure.
mirax_probe_node() {
	local tag="$1" port ms

	port="$(mirax_get main bootstrap_port 1603)"

	mirax_bootstrap_start "$tag" >/dev/null 2>&1 || return 1

	# curl prints the elapsed time even when the request fails, so the exit
	# code - not the output - decides whether this is a real measurement.
	if ms="$(curl -sf -o /dev/null -m 15 --socks5-hostname "127.0.0.1:$port" \
		-w '%{time_total}' "$PROBE_URL" 2>/dev/null)"; then
		:
	else
		mirax_bootstrap_stop
		return 1
	fi

	mirax_bootstrap_stop

	[ -n "$ms" ] || return 1

	# curl reports seconds with decimals; report whole milliseconds.
	echo "$ms" | awk '{ printf "%d", $1 * 1000 }'
}

# Node details: "<tag>\t<server>\t<port>", one VLESS node per line.
mirax_node_table() {
	[ -s "$MIRAX_NODES" ] || return 1
	ucode -e '
		import { readfile } from "fs";

		function urldecode(s) {
			let out = "";
			for (let i = 0; i < length(s); i++) {
				let c = substr(s, i, 1);
				if (c == "%" && i + 2 < length(s)) {
					let v = 0, bad = 0;
					for (let k = 1; k <= 2; k++) {
						let d = ord(s, i + k);
						if (d >= 48 && d <= 57) v = v * 16 + d - 48;
						else if (d >= 97 && d <= 102) v = v * 16 + d - 87;
						else if (d >= 65 && d <= 70) v = v * 16 + d - 55;
						else bad = 1;
					}
					if (!bad) { out += chr(v); i += 2; continue; }
				}
				out += c;
			}
			return out;
		}

		let raw = readfile(ARGV[0]);
		for (let line in split(raw, "\n")) {
			line = trim(line);
			let m = match(line, /^vless:\/\/[^@]+@([^:\/?#]+):([0-9]+)[^#]*#(.*)$/);
			if (m) printf("%s\t%s\t%s\n", urldecode(m[3]), m[1], m[2]);
		}
	' -- "$MIRAX_NODES"
}

# Just the tags.
mirax_node_tags() {
	mirax_node_table | cut -f1
}

# ---- results cache ---------------------------------------------------------
#
# Measuring costs a few seconds per node because it raises a real tunnel, so
# results are kept and the UI reads them instead of re-measuring on every
# page load.

mirax_ping_cache_read() {
	[ -s "$PING_CACHE" ] && cat "$PING_CACHE" || echo '{}'
}

# $1 tag, $2 milliseconds (empty = unreachable)
mirax_ping_cache_put() {
	mkdir -p /tmp/mirax
	ucode -e '
		import { readfile, writefile } from "fs";

		let path = ARGV[0], tag = ARGV[1], ms = ARGV[2];
		let db = {};
		let raw = readfile(path);
		if (raw) { try { db = json(raw); } catch (e) { db = {}; } }
		if (type(db) != "object") db = {};

		db[tag] = { ms: (ms == "") ? null : +ms, at: time() };
		writefile(path, sprintf("%.J", db));
	' -- "$PING_CACHE" "$1" "${2:-}"
}

mirax_ping_running() {
	[ -f "$PING_LOCK" ] || return 1
	# A stale lock from a killed run should not block the UI forever.
	[ "$(( $(date +%s) - $(date -r "$PING_LOCK" +%s 2>/dev/null || echo 0) ))" -lt 180 ]
}

# Measure one node and remember the result.
mirax_ping_one() {
	local tag="$1" ms
	ms="$(mirax_probe_node "$tag")" || ms=''
	mirax_ping_cache_put "$tag" "$ms"
	[ -n "$ms" ] && echo "$ms"
}

# Measure every node, one at a time: each probe needs the bootstrap port.
mirax_ping_all() {
	local tag ms

	mirax_ping_running && { mirax_log "a measurement run is already in progress"; return 0; }

	mkdir -p /tmp/mirax
	touch "$PING_LOCK"

	mirax_node_tags | while read -r tag; do
		[ -n "$tag" ] || continue
		ms="$(mirax_ping_one "$tag")"
		mirax_log "ping $tag: ${ms:-unreachable}"
	done

	rm -f "$PING_LOCK"
}
