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
GEOSITE_TRIED='/tmp/mirax/geosite.tried'
BOOTSTRAP_CONFIG='/tmp/mirax/bootstrap.json'
BOOTSTRAP_PIDFILE='/tmp/mirax/bootstrap.pid'

mirax_geosite_path() { echo "$MIRAX_ASSETS/geosite.dat"; }

mirax_geosite_url() {
	local base
	base="$(jsonfilter -i "$MIRAX_CATALOG" -e '@.base_url' 2>/dev/null)"
	echo "$base/geosite.dat"
}

mirax_enabled_lists() {
	local name known
	known="$(jsonfilter -i "$MIRAX_CATALOG" -e '@.sets[*].name' 2>/dev/null)"
	for name in $(uci -q get mirax.routing.community; uci -q get mirax.routing.community_zapret); do
		printf '%s\n' "$known" | grep -qx "$name" && echo "$name"
	done
}

# ---- bootstrap tunnel ------------------------------------------------------
#
# One port, one pidfile, several users - a list download, a single ping, a
# full measurement. They take turns: descriptor 8 is held from start to stop.

BOOTSTRAP_LOCK='/var/lock/mirax-bootstrap.lock'
BOOTSTRAP_MAP='/tmp/mirax/bootstrap.map'      # "<socks user>\t<node tag>"

mirax_bootstrap_stop() {
	local pid
	pid="$(cat "$BOOTSTRAP_PIDFILE" 2>/dev/null)"
	[ -n "$pid" ] && grep -q 'bootstrap\.json' "/proc/$pid/cmdline" 2>/dev/null && kill "$pid"
	rm -f "$BOOTSTRAP_PIDFILE" "$BOOTSTRAP_CONFIG" "$BOOTSTRAP_MAP"
	exec 8>&-
	return 0
}

# A tunnel whose owner was killed would sit in memory until the next one needs
# the port. While somebody is using it, the lock is taken.
mirax_bootstrap_reap() {
	[ -f "$BOOTSTRAP_PIDFILE" ] || return 0
	exec 8>"$BOOTSTRAP_LOCK"
	flock -n 8 || { exec 8>&-; return 0; }
	[ -f "$BOOTSTRAP_PIDFILE" ] && mirax_log "removing a test tunnel nobody is using"
	mirax_bootstrap_stop
}

# The proxy URL that leads to one node of the running tunnel. $1 socks user
mirax_bootstrap_url() {
	echo "socks5h://${1:-n0}:mirax@127.0.0.1:$(mirax_get main bootstrap_port 1603)"
}

# $1 node tag, --all for every node, empty for the active one.
# $2 seconds to wait for another user of the tunnel (default 60)
mirax_bootstrap_start() {
	local port i pid left="${2:-60}"

	port="$(mirax_get main bootstrap_port 1603)"
	mkdir -p /tmp/mirax "$(dirname "$BOOTSTRAP_LOCK")"

	exec 8>"$BOOTSTRAP_LOCK"
	while ! flock -n 8; do
		[ "$left" -gt 0 ] || {
			exec 8>&-
			mirax_err "the test tunnel is busy"
			return 1
		}
		sleep 1
		left=$((left - 1))
	done

	# A killed run may have left its engine behind.
	pid="$(cat "$BOOTSTRAP_PIDFILE" 2>/dev/null)"
	[ -n "$pid" ] && grep -q 'bootstrap\.json' "/proc/$pid/cmdline" 2>/dev/null && {
		kill "$pid"
		sleep 1
	}

	(umask 077; "$MIRAX_GEN_BOOTSTRAP" "$BOOTSTRAP_CONFIG" "$port" "${1:-}" > "$BOOTSTRAP_MAP") || {
		mirax_err "cannot build the bootstrap config"
		mirax_bootstrap_stop
		return 1
	}

	(
		export GOMEMLIMIT=32MiB
		exec "$XRAY_BIN" run -c "$BOOTSTRAP_CONFIG" </dev/null >/tmp/mirax/bootstrap.log 2>&1 6>&- 8>&- 9>&-
	) &
	pid=$!
	echo "$pid" > "$BOOTSTRAP_PIDFILE"
	# If memory runs out while it is up, it goes before the real engine does.
	mirax_oom_bias "$pid" 900

	i=0
	while [ "$i" -lt 15 ]; do
		if netstat -lnt 2>/dev/null | grep -q "127.0.0.1:$port[[:space:]]"; then
			return 0
		fi
		kill -0 "$pid" 2>/dev/null || {
			mirax_err "bootstrap xray exited: $(tail -2 /tmp/mirax/bootstrap.log | cut -c1-200)"
			mirax_bootstrap_stop
			return 1
		}
		sleep 1
		i=$((i + 1))
	done

	mirax_err "bootstrap tunnel did not come up"
	mirax_bootstrap_stop
	return 1
}

# Download $1 into file $2, $3 bytes at most: directly if that works and through
# the VPN if it does not, for the places programs come from are themselves among
# what gets blocked. Once raised the tunnel is kept for the next file, until
# mirax_download_end. Not for a $( ): the tunnel would be lost with the subshell.
DOWNLOAD_TUNNEL=''

mirax_download() {
	local url="$1" out="$2" max="$3"
	if [ -z "$DOWNLOAD_TUNNEL" ]; then
		curl -fsSL --connect-timeout 10 --speed-limit 20000 --speed-time 15 -m 240 \
			--max-filesize "$max" -o "$out" "$url" 2>/dev/null && return 0
		[ -s "$MIRAX_NODES" ] && [ -x "$XRAY_BIN" ] || return 1
		mirax_log "no luck directly, trying through the VPN"
		mirax_bootstrap_start || return 1
		DOWNLOAD_TUNNEL=1
	fi
	curl -fsSL --connect-timeout 10 -m 240 --max-filesize "$max" \
		-x "$(mirax_bootstrap_url)" -o "$out" "$url" 2>/dev/null
}

mirax_download_end() {
	[ -n "$DOWNLOAD_TUNNEL" ] && mirax_bootstrap_stop
	DOWNLOAD_TUNNEL=''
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
	local via="$1" url dir=/tmp/mirax/geosite.new tmp
	url="$(mirax_geosite_url)"
	tmp="$dir/geosite.dat"

	mkdir -p "$dir"
	rm -f "$tmp"

	if [ "$via" = 'vpn' ]; then
		curl -fsSL --connect-timeout 10 -m 60 -x "$(mirax_bootstrap_url)" -o "$tmp" "$url" 2>/dev/null
	else
		curl -fsSL --connect-timeout 10 -m 60 -o "$tmp" "$url" 2>/dev/null
	fi

	# The exit code counts, not only the file: an interrupted download
	# leaves one too, and Xray will not start with half of it.
	if [ "$?" = 0 ] && [ -s "$tmp" ]; then
		return 0
	fi

	rm -rf "$dir"
	return 1
}

# Take over what was downloaded, if it is what it should be. The check is one
# more Xray, so it waits until the download tunnel is gone: next to the main
# engine there is room for one of them, not for both.
_mirax_geosite_accept() {
	local dir=/tmp/mirax/geosite.new

	if _mirax_geosite_valid "$dir"; then
		mv "$dir/geosite.dat" "$GEOSITE_CACHE"
		rm -rf "$dir"
		return 0
	fi

	mirax_err "what came instead of the lists is not usable, ignoring it"
	rm -rf "$dir"
	return 1
}

# Is this a list file at all? A provider's block page also comes with a 200,
# and with one of those in place Xray refuses every config from then on.
# $1 directory holding the geosite.dat to check
_mirax_geosite_valid() {
	local names cfg="$1/check.json" rc
	names="$(mirax_enabled_lists | sed 's/.*/"geosite:&"/' | tr '\n' ',')"
	printf '{"outbounds":[{"protocol":"freedom","tag":"d"}],"routing":{"rules":[{"type":"field","domain":[%s],"outboundTag":"d"}]}}' \
		"${names:-\"geosite:telegram\",}" | sed 's/,]/]/' > "$cfg"
	XRAY_LOCATION_ASSET="$1" "$XRAY_BIN" run -test -c "$cfg" >/dev/null 2>&1
	rc=$?
	rm -f "$cfg"
	return "$rc"
}

# Flash wears, and the file rarely changes: write it only when it did.
_mirax_geosite_store() {
	local path
	path="$(mirax_geosite_path)"
	# The date says when the lists were last known to be current.
	cmp -s "$GEOSITE_CACHE" "$path" && { touch "$path"; return 0; }
	cp "$GEOSITE_CACHE" "$path.new" && mv "$path.new" "$path"
	mirax_log "geosite.dat updated ($(wc -c < "$path") bytes)"
}

mirax_rulesets_sync() {
	local ok='' got=''

	mirax_init
	touch "$GEOSITE_TRIED"

	if mirax_geosite_fresh; then
		mirax_log "the lists were downloaded a moment ago, not doing it again"
		_mirax_geosite_store
		return 0
	fi

	if mirax_bootstrap_start; then
		_mirax_geosite_fetch vpn && got=1
		mirax_bootstrap_stop
		[ -n "$got" ] && _mirax_geosite_accept && ok=1
	fi

	if [ -z "$ok" ]; then
		mirax_log "the lists are not reachable through the VPN, trying directly"
		_mirax_geosite_fetch direct && _mirax_geosite_accept && ok=1
	fi

	[ -n "$ok" ] && { _mirax_geosite_store; return 0; }

	if [ -s "$(mirax_geosite_path)" ]; then
		mirax_log "could not refresh geosite.dat, keeping the stored copy"
		return 0
	fi

	mirax_err "geosite.dat is unavailable and was never stored - community lists will not route"
	return 1
}

# Never stored, wanted, and not tried a moment ago?
mirax_rulesets_missing() {
	[ ! -s "$(mirax_geosite_path)" ] || return 1
	[ -n "$(mirax_enabled_lists)" ] || return 1
	[ "$(( $(date +%s) - $(date -r "$GEOSITE_TRIED" +%s 2>/dev/null || echo 0) ))" -gt 600 ]
}

# Due for the daily refresh? At night, because new lists mean a new engine, and
# that ends whatever has been open for longer than the drain.
mirax_rulesets_stale() {
	[ -s "$(mirax_geosite_path)" ] && [ -n "$(mirax_enabled_lists)" ] || return 1
	case "$(date +%H)" in 04|05) ;; *) return 1 ;; esac
	[ "$(( $(date +%s) - $(date -r "$(mirax_geosite_path)" +%s) ))" -gt 72000 ] || return 1
	[ "$(( $(date +%s) - $(date -r "$GEOSITE_TRIED" +%s 2>/dev/null || echo 0) ))" -gt 1800 ]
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
