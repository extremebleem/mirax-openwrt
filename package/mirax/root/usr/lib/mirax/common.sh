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
XRAY_LOG='/tmp/mirax/xray.log'

# Two slots so a config change can be handed over instead of cut: the new
# engine is raised beside the old one on its own tproxy port, traffic is
# repointed, and only then does the old one go. The second process exists
# for the few seconds of the handover, not permanently.
XRAY_SLOT_FILE='/var/run/mirax/slot'
XRAY_LEGACY_PIDFILE='/var/run/mirax-xray.pid'

mirax_slot_active() {
	local slot
	slot="$(cat "$XRAY_SLOT_FILE" 2>/dev/null)"
	case "$slot" in
		a|b) echo "$slot" ;;
		*)   echo a ;;
	esac
}

mirax_slot_other() {
	[ "$(mirax_slot_active)" = a ] && echo b || echo a
}

mirax_slot_set() {
	mkdir -p "$(dirname "$XRAY_SLOT_FILE")"
	printf '%s\n' "$1" > "$XRAY_SLOT_FILE"
}

mirax_slot_config()  { echo "$MIRAX_DIR/xray-$1.json"; }
mirax_slot_pidfile() { echo "/var/run/mirax-xray-$1.pid"; }
mirax_slot_log()     { echo "/tmp/mirax/xray-$1.log"; }

mirax_slot_port() {
	local base
	base="$(mirax_get main tproxy_port 1602)"
	[ "$1" = a ] && echo "$base" || echo "$((base + 2))"
}

# Memory headroom for a second engine, in MB. MemAvailable already counts
# the cache the kernel would drop, so it is the honest number here.
mirax_mem_available() {
	awk '/^MemAvailable:/ { print int($2 / 1024) }' /proc/meminfo 2>/dev/null
}

# There is no swap on this box, so running out of memory means the OOM killer
# picks a victim by score - and hostapd and dnsmasq sit close behind xray on
# that list. A standby engine is marked as the preferred victim so that a
# handover which does not fit costs the newcomer, never the Wi-Fi.
mirax_oom_bias() {
	local pid="$1" value="$2"
	[ -n "$pid" ] || return 1
	echo "$value" > "/proc/$pid/oom_score_adj" 2>/dev/null
}

mirax_slot_rss() {
	local pid
	pid="$(cat "$(mirax_slot_pidfile "$1")" 2>/dev/null)" || return 1
	[ -n "$pid" ] || return 1
	awk '/^VmRSS:/ { print int($2 / 1024) }' "/proc/$pid/status" 2>/dev/null
}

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

mirax_slot_pid() {
	local pid file
	file="$(mirax_slot_pidfile "$1")"
	[ -f "$file" ] || return 1
	pid="$(cat "$file" 2>/dev/null)"
	[ -n "$pid" ] || return 1
	kill -0 "$pid" 2>/dev/null || return 1
	echo "$pid"
}

mirax_slot_running() {
	mirax_slot_pid "$1" >/dev/null
}

mirax_xray_pid() {
	mirax_slot_pid "$(mirax_slot_active)"
}

mirax_xray_running() {
	mirax_xray_pid >/dev/null
}

# Wait for the tproxy inbound to accept connections, then make sure the
# process is still the same one a moment later - a config Xray parses but
# cannot serve shows up as an immediate exit, not as a startup error.
# $1 slot
mirax_xray_stable() {
	local i pid1 pid2 port
	port="$(mirax_slot_port "${1:-$(mirax_slot_active)}")"

	i=0
	while [ "$i" -lt 15 ]; do
		pid1="$(mirax_slot_pid "${1:-$(mirax_slot_active)}")" || pid1=''
		if [ -n "$pid1" ] && netstat -lnt 2>/dev/null | grep -q ":$port[[:space:]]"; then
			break
		fi
		sleep 1
		i=$((i + 1))
	done

	[ -n "$pid1" ] || { mirax_err "xray never started"; return 1; }

	sleep 3

	pid2="$(mirax_slot_pid "${1:-$(mirax_slot_active)}")" || { mirax_err "xray exited after starting"; return 1; }
	[ "$pid1" = "$pid2" ] || { mirax_err "xray is restarting in a loop"; return 1; }

	return 0
}
