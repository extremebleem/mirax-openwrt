#!/bin/sh
# mirax: keep the routing lists on disk, fetched through the VPN.
#
# Xray reads all community lists from a single geosite.dat, so this is one
# file rather than a set of them. It is still pulled through a throwaway
# tunnel: the source (github releases) is frequently among the blocked
# destinations, and a router that cannot reach it would otherwise route
# nothing.

. /usr/lib/mirax/common.sh

GEOSITE_CACHE='/tmp/mirax/geosite.dat'
BOOTSTRAP_CONFIG='/tmp/mirax/bootstrap.json'
BOOTSTRAP_PIDFILE='/tmp/mirax/bootstrap.pid'

mirax_geosite_path() { echo "$MIRAX_ASSETS/geosite.dat"; }

mirax_geosite_url() {
	local base
	base="$(jsonfilter -i "$MIRAX_CATALOG" -e '@.base_url' 2>/dev/null)"
	echo "$base/geosite.dat"
}

mirax_enabled_lists() {
	local name
	for name in $(uci -q get mirax.routing.community); do
		jsonfilter -i "$MIRAX_CATALOG" -e '@.sets[*].name' 2>/dev/null \
			| grep -qx "$name" && echo "$name"
	done
}

# ---- bootstrap tunnel ------------------------------------------------------

mirax_bootstrap_stop() {
	local pid
	[ -f "$BOOTSTRAP_PIDFILE" ] || return 0
	pid="$(cat "$BOOTSTRAP_PIDFILE")"
	[ -n "$pid" ] && kill "$pid" 2>/dev/null
	rm -f "$BOOTSTRAP_PIDFILE" "$BOOTSTRAP_CONFIG"
	return 0
}

# $1 optional node tag; defaults to the active one.
mirax_bootstrap_start() {
	local port node i pid

	port="$(mirax_get main bootstrap_port 1603)"
	mkdir -p /tmp/mirax
	mirax_bootstrap_stop
	mirax_xray_env

	node="$("$MIRAX_GEN_BOOTSTRAP" "$BOOTSTRAP_CONFIG" "$port" "${1:-}")" || {
		mirax_err "cannot build the bootstrap config"
		return 1
	}

	"$XRAY_BIN" run -c "$BOOTSTRAP_CONFIG" >/tmp/mirax/bootstrap.log 2>&1 &
	pid=$!
	echo "$pid" > "$BOOTSTRAP_PIDFILE"

	i=0
	while [ "$i" -lt 15 ]; do
		kill -0 "$pid" 2>/dev/null || {
			mirax_err "bootstrap xray exited: $(tail -2 /tmp/mirax/bootstrap.log | cut -c1-200)"
			mirax_bootstrap_stop
			return 1
		}
		if netstat -lnt 2>/dev/null | grep -q "127.0.0.1:$port[[:space:]]"; then
			mirax_log "bootstrap tunnel up on 127.0.0.1:$port via $node"
			return 0
		fi
		sleep 1
		i=$((i + 1))
	done

	mirax_err "bootstrap tunnel did not come up"
	mirax_bootstrap_stop
	return 1
}

# ---- geosite ---------------------------------------------------------------

mirax_geosite_fresh() {
	local ttl now age file
	file="$GEOSITE_CACHE"
	[ -s "$file" ] || return 1

	ttl="$(mirax_get main ruleset_cache_ttl 600)"
	now="$(date +%s)"
	age=$((now - $(date -r "$file" +%s 2>/dev/null || echo 0)))

	[ "$age" -le "$ttl" ]
}

# $1 = "vpn" or "direct"
_mirax_geosite_fetch() {
	local via="$1" url tmp port
	url="$(mirax_geosite_url)"
	tmp="$GEOSITE_CACHE.new"

	mkdir -p /tmp/mirax

	if [ "$via" = 'vpn' ]; then
		port="$(mirax_get main bootstrap_port 1603)"
		curl -fsSL -m 90 --socks5-hostname "127.0.0.1:$port" -o "$tmp" "$url" 2>/dev/null
	else
		curl -fsSL -m 90 -o "$tmp" "$url" 2>/dev/null
	fi

	if [ -s "$tmp" ]; then
		mv "$tmp" "$GEOSITE_CACHE"
		return 0
	fi

	rm -f "$tmp"
	return 1
}

mirax_rulesets_sync() {
	local via ok=0

	mirax_init

	if mirax_geosite_fresh; then
		mirax_log "geosite cache is fresh, skipping download"
		cp "$GEOSITE_CACHE" "$(mirax_geosite_path)"
		return 0
	fi

	if mirax_bootstrap_start; then
		via='vpn'
	else
		mirax_log "falling back to a direct download"
		via='direct'
	fi

	if _mirax_geosite_fetch "$via"; then
		ok=1
	elif [ "$via" = 'vpn' ] && _mirax_geosite_fetch 'direct'; then
		mirax_log "geosite came over the direct route"
		ok=1
	fi

	mirax_bootstrap_stop

	if [ "$ok" = 1 ]; then
		cp "$GEOSITE_CACHE" "$(mirax_geosite_path)"
		mirax_log "geosite.dat updated ($(wc -c < "$GEOSITE_CACHE") bytes)"
		return 0
	fi

	if [ -s "$(mirax_geosite_path)" ]; then
		mirax_log "could not refresh geosite.dat, keeping the stored copy"
		return 0
	fi

	mirax_err "geosite.dat is unavailable and was never stored - community lists will not route"
	return 1
}

mirax_rulesets_list() {
	local path
	path="$(mirax_geosite_path)"

	if [ -s "$path" ]; then
		printf '  geosite.dat  %s bytes  %s\n' \
			"$(wc -c < "$path")" "$(date -r "$path" '+%F %T')"
	else
		printf '  geosite.dat  missing\n'
	fi

	printf '  enabled:     %s\n' "$(mirax_enabled_lists | tr '\n' ' ')"
}
