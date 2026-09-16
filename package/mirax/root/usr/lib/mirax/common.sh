#!/bin/sh
# mirax: shared helpers.

MIRAX_DIR='/etc/mirax'
MIRAX_NODES="$MIRAX_DIR/nodes.txt"
MIRAX_ASSETS="$MIRAX_DIR/assets"
MIRAX_STATE='/var/run/mirax'
MIRAX_GEN='/usr/share/mirax/gen-config.uc'
MIRAX_GEN_BOOTSTRAP='/usr/share/mirax/gen-bootstrap.uc'
MIRAX_CATALOG='/usr/share/mirax/catalog.json'

XRAY_BIN='/usr/bin/xray'
XRAY_CONFIG="$MIRAX_DIR/xray.json"
XRAY_BACKUP="$MIRAX_DIR/xray.json.bak"
XRAY_PIDFILE='/var/run/mirax-xray.pid'
XRAY_LOG='/tmp/mirax/xray.log'

NFT_TABLE='mirax'

# Progress goes to syslog always, and to stderr when a human is watching.
# MIRAX_VERBOSE=1 forces the latter, which is how the test harness reads it.
mirax_log() {
	logger -t mirax -p daemon.info -- "$*"
	if [ -t 1 ] || [ "${MIRAX_VERBOSE:-0}" = "1" ]; then
		echo "[$(date '+%F %T')] $*" >&2
	fi
	return 0
}

mirax_err() {
	logger -t mirax -p daemon.err -- "$*"
	echo "[$(date '+%F %T')] ERROR: $*" >&2
	return 0
}

mirax_die() {
	mirax_err "$*"
	exit 1
}

# Write stdin to a file only when it differs. Returns 0 when the file
# changed, 1 when it was already right - so callers can skip restarting a
# service that has nothing new to read. dnsmasq in particular has to be
# restarted, not reloaded, and that briefly breaks name resolution.
mirax_write_if_changed() {
	local file="$1" tmp="$1.mirax-new"

	cat > "$tmp" || return 2

	if [ -f "$file" ] && cmp -s "$tmp" "$file"; then
		rm -f "$tmp"
		return 1
	fi

	mv "$tmp" "$file"
	return 0
}

mirax_get() {
	# mirax_get <section> <option> [default]
	local v
	v="$(uci -q get "mirax.$1.$2")"
	[ -n "$v" ] && echo "$v" || echo "${3:-}"
}

mirax_enabled() {
	[ "$(mirax_get main enabled 0)" = "1" ]
}

mirax_init() {
	mkdir -p "$MIRAX_DIR" "$MIRAX_ASSETS" "$MIRAX_STATE" /tmp/mirax
	chmod 700 "$MIRAX_DIR"
}

# Xray looks for geosite.dat/geoip.dat here.
mirax_xray_env() {
	XRAY_LOCATION_ASSET="$MIRAX_ASSETS"
	export XRAY_LOCATION_ASSET
}

mirax_xray_pid() {
	local pid
	[ -f "$XRAY_PIDFILE" ] || return 1
	pid="$(cat "$XRAY_PIDFILE" 2>/dev/null)"
	[ -n "$pid" ] || return 1
	kill -0 "$pid" 2>/dev/null || return 1
	echo "$pid"
}

mirax_xray_running() {
	mirax_xray_pid >/dev/null
}

# Wait for the tproxy inbound to accept connections, then make sure the
# process is still the same one a moment later - a config Xray parses but
# cannot serve shows up as an immediate exit, not as a startup error.
mirax_xray_stable() {
	local i pid1 pid2 port
	port="$(mirax_get main tproxy_port 1602)"

	i=0
	while [ "$i" -lt 15 ]; do
		pid1="$(mirax_xray_pid)" || pid1=''
		if [ -n "$pid1" ] && netstat -lnt 2>/dev/null | grep -q ":$port[[:space:]]"; then
			break
		fi
		sleep 1
		i=$((i + 1))
	done

	[ -n "$pid1" ] || { mirax_err "xray never started"; return 1; }

	sleep 3

	pid2="$(mirax_xray_pid)" || { mirax_err "xray exited after starting"; return 1; }
	[ "$pid1" = "$pid2" ] || { mirax_err "xray is restarting in a loop"; return 1; }

	return 0
}
