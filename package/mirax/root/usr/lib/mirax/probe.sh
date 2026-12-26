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

# $1 socks user of the running tunnel. Echoes milliseconds, or fails.
_mirax_probe() {
	local ms
	# curl prints the elapsed time even when the request fails, so the exit
	# code - not the output - decides whether this is a real measurement.
	ms="$(curl -sf -o /dev/null -m 10 -x "$(mirax_bootstrap_url "$1")" \
		-w '%{time_total}' "$PROBE_URL" 2>/dev/null)" || return 1
	echo "$ms" | awk '{ printf "%d", $1 * 1000 }'
}

# Node details: "<tag>\t<server>\t<port>", one usable node per line.
mirax_node_table() {
	[ -s "$MIRAX_NODES" ] || return 1
	ucode -e '
		import { usable_nodes } from "mirax";
		for (let n in usable_nodes())
			printf("%s\t%s\t%d\n", n.tag, n.server, n.port);
	'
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

# Measure one node and remember the result.
mirax_ping_one() {
	local tag="$1" ms=''
	mirax_bootstrap_start "$tag" 30 || return 1
	ms="$(_mirax_probe n0)" || ms=''
	mirax_bootstrap_stop
	mirax_ping_cache_put "$tag" "$ms"
	[ -n "$ms" ] && echo "$ms"
}

# Measure every node through a single tunnel, three at a time: one process
# instead of one per node, and seconds instead of a minute.
mirax_ping_all() {
	local tab user tag n=0 pids='' avail dir=/tmp/mirax/pings.d

	avail="$(mirax_mem_available)"
	[ "${avail:-999}" -ge 40 ] || {
		mirax_err "only ${avail}MB of memory free - not starting a second engine to measure nodes"
		return 1
	}

	mirax_bootstrap_start --all 1 || return 1
	touch "$PING_LOCK"
	rm -rf "$dir"; mkdir -p "$dir"

	tab="$(printf '\t')"
	while IFS="$tab" read -r user tag; do
		( _mirax_probe "$user" > "$dir/$user" ) </dev/null 2>/dev/null 8>&- 9>&- &
		pids="$pids $!"
		n=$((n + 1))
		# By pid: a bare `wait` would also wait for the tunnel itself.
		[ $((n % 3)) = 0 ] && { wait $pids; pids=''; }
	done < "$BOOTSTRAP_MAP"
	[ -n "$pids" ] && wait $pids

	while IFS="$tab" read -r user tag; do
		mirax_ping_cache_put "$tag" "$(cat "$dir/$user" 2>/dev/null)"
	done < "$BOOTSTRAP_MAP"

	mirax_log "measured $n node(s), $(find "$dir" -type f -size +0 | wc -l) answered"
	mirax_bootstrap_stop
	rm -rf "$dir" "$PING_LOCK"
}
