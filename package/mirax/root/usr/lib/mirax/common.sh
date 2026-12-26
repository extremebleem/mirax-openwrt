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

# Set by `mirax stop`, cleared by `mirax start`: the difference between "the
# engine died" and "somebody turned it off", which the watchdog and the
# firewall hook must not confuse.
MIRAX_STOPPED='/var/run/mirax/stopped'
MIRAX_LOCK='/var/lock/mirax.lock'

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

# What an engine really listens on is what its own config says. The settings
# may have moved on since - saved but not applied yet, or applied and rolled
# back - and rules built from them would point at nobody.
# $1 slot
mirax_engine_port() {
	local port
	port="$(jsonfilter -i "$(mirax_slot_config "$1")" -e '@.inbounds[@.tag="tproxy-in"].port' 2>/dev/null)"
	echo "${port:-$(mirax_slot_port "$1")}"
}

# Its DNS address, or nothing when it does not serve DNS. $1 slot
mirax_engine_dns() {
	jsonfilter -i "$(mirax_slot_config "$1")" -e '@.inbounds[@.tag="dns-in"].listen' 2>/dev/null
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
# How much memory the Go runtime inside Xray may take before it starts
# collecting harder. Without a limit the heap grows until the kernel kills the
# process: on a 234MB router that happened at ~100MB, five times in 16 days.
# This is a soft limit - it costs a little CPU near the edge, not connections.
#
# Echoes MB; `memory_limit` overrides it, 0 turns it off.
mirax_mem_limit() {
	local limit
	limit="$(mirax_get main memory_limit)"
	case "$limit" in
		''|*[!0-9]*) ;;
		*) echo "$limit"; return 0 ;;
	esac

	awk '/^MemTotal:/ {
		mb = int($2 / 1024 * 0.28)
		print (mb < 48) ? 48 : (mb > 384) ? 384 : mb
	}' /proc/meminfo 2>/dev/null
}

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

# Set one option and commit. The personal pages write to the same file from
# their own process; under this lock neither side loses the other's change.
MIRAX_UCI_LOCK='/var/lock/mirax-uci.lock'

mirax_set() {
	# mirax_set <section> <option> <value>
	flock "$MIRAX_UCI_LOCK" sh -c 'uci set "$1" && uci commit mirax' _ "mirax.$1.$2=$3"
}

mirax_unset() {
	# mirax_unset <section> <option>
	flock "$MIRAX_UCI_LOCK" sh -c 'uci -q delete "$1"; uci commit mirax' _ "mirax.$1.$2"
}

# Several changes that belong together: run a function under the same lock.
# It must not call mirax_set or mirax_unset, which take the lock themselves.
mirax_uci_locked() {
	( flock 7; "$@" ) 7>"$MIRAX_UCI_LOCK"
}

mirax_enabled() {
	[ "$(mirax_get main enabled 0)" = "1" ]
}

# Should the VPN be carrying traffic right now?
mirax_wanted() {
	mirax_enabled && [ ! -e "$MIRAX_STOPPED" ]
}

# ---- one operation at a time -------------------------------------------------
#
# Everything that touches the engine, the nft table or the generated config
# runs under one lock: two browser tabs, the portal, the watchdog and the
# firewall hook would otherwise start engines over each other. The lock is a
# file descriptor, so it goes away with its owner no matter how that ends -
# which is also why every long-lived child has to be started with 9>&-.

# $1 seconds to wait (0 = do not wait)
mirax_lock() {
	[ -n "$MIRAX_LOCKED" ] && return 0

	mkdir -p "$(dirname "$MIRAX_LOCK")"
	exec 9>"$MIRAX_LOCK"

	local left="${1:-120}"
	while ! flock -n 9; do
		[ "$left" -gt 0 ] || { exec 9>&-; return 1; }
		sleep 1
		left=$((left - 1))
	done

	MIRAX_LOCKED=1
	return 0
}

mirax_unlock() {
	[ -n "$MIRAX_LOCKED" ] || return 0
	exec 9>&-
	MIRAX_LOCKED=''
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
	# A pid from before a crash may belong to somebody else by now.
	grep -q "xray-$1\.json" "/proc/$pid/cmdline" 2>/dev/null || return 1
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
	local slot="${1:-$(mirax_slot_active)}" i=0 pid port up=''
	port="$(mirax_engine_port "$slot")"

	while [ "$i" -lt 15 ]; do
		pid="$(mirax_slot_pid "$slot")" || {
			# The very first look can land between fork and exec.
			[ "$i" = 0 ] || { mirax_err "xray exited right after starting"; return 1; }
			sleep 1
			i=1
			continue
		}
		if netstat -lnt 2>/dev/null | grep -q ":$port[[:space:]]"; then
			up=1
			break
		fi
		sleep 1
		i=$((i + 1))
	done

	[ -n "$up" ] || { mirax_err "xray is running but never opened port $port"; return 1; }

	sleep 1
	[ "$(mirax_slot_pid "$slot")" = "$pid" ] || {
		mirax_err "xray exited after starting"
		return 1
	}
	return 0
}

# Both logs live in RAM, so they are kept short: past the limit only the tail
# survives. The engine appends (>>), so cutting the file under it is safe.
MIRAX_LOG_MAX=262144

mirax_log_trim() {
	local slot file
	for slot in a b; do
		file="$(mirax_slot_log "$slot")"
		[ -f "$file" ] || continue
		if ! mirax_slot_running "$slot" && [ "$slot" != "$(mirax_slot_active)" ]; then
			rm -f "$file"
		elif [ "$(wc -c < "$file")" -gt "$MIRAX_LOG_MAX" ]; then
			tail -c 65536 "$file" > "$file.tail" && cat "$file.tail" > "$file"
			rm -f "$file.tail"
		fi
	done
}
