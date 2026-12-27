#!/bin/sh
# mirax: the Xray process - building its config, starting, replacing and
# watching it.
#
# All of the LAN's traffic and DNS pass through this one process, including
# what ends up going direct. So the rule everything here follows is: steering
# never points at an engine that is not there. When an engine cannot be
# brought back, the steering goes and the LAN falls back to a plain route.

. /usr/lib/mirax/common.sh
. /usr/lib/mirax/network.sh
. /usr/lib/mirax/rulesets.sh

TMP_CONFIG='/tmp/mirax/config.json'
ENGINE_SUM='/var/run/mirax/engine.sum'     # what the running engine was built from
XRAY_NEW="$XRAY_BIN.new"                   # an Xray nobody has tried yet
XRAY_OLD="$XRAY_BIN.old"                   # there only while a new one is on trial
XRAY_TRIAL=''

# ---- the program --------------------------------------------------------------

# $1 which one, by default the one in use. Echoes its version, or fails.
xray_version() {
	local v
	v="$("${1:-$XRAY_BIN}" version 2>/dev/null | sed -n '1s/^Xray \([0-9][0-9.]*\).*/\1/p')"
	[ -n "$v" ] && echo "$v"
}

# A new version whose judge is gone - the power went, the update was killed -
# has not been found good. Runs under the lock, so nobody is judging right now.
xray_recover() {
	[ -z "$XRAY_TRIAL" ] || return 0
	rm -f "$XRAY_NEW"
	[ -e "$XRAY_OLD" ] || return 0
	xray_put_back
	mirax_err "an interrupted Xray update was undone, back to $(xray_version)"
}

# Cut short before the new file came in, both names mean the same file. Then
# mv does nothing and calls it a success, so the other name is removed as well.
xray_put_back() {
	mv -f "$XRAY_OLD" "$XRAY_BIN" && rm -f "$XRAY_OLD"
	sync
}

# The same for what is running: it may be the version nobody approved of.
xray_settle() {
	if [ -e "$XRAY_OLD" ] && mirax_wanted && [ -s "$MIRAX_NODES" ]; then
		engine_apply
	else
		xray_recover
	fi
}

# ---- process -----------------------------------------------------------------

# $1 slot
xray_start_slot() {
	local slot="$1" pid cfg log limit

	mirax_slot_running "$slot" && return 0

	[ -x "$XRAY_BIN" ] || { mirax_err "$XRAY_BIN is missing - install the Xray binary first"; return 1; }

	cfg="$(mirax_slot_config "$slot")"
	[ -s "$cfg" ] || { mirax_err "no config for slot $slot - run 'mirax generate' first"; return 1; }

	mirax_init
	mirax_xray_env
	log="$(mirax_slot_log "$slot")"
	limit="$(mirax_mem_limit)"

	# Appending, so that cutting the log under a running engine works.
	: > "$log"
	(
		[ "${limit:-0}" -gt 0 ] && export GOMEMLIMIT="${limit}MiB"
		exec "$XRAY_BIN" run -c "$cfg" </dev/null >>"$log" 2>&1 8>&- 9>&-
	) &
	pid=$!
	echo "$pid" > "$(mirax_slot_pidfile "$slot")"

	if mirax_xray_stable "$slot"; then
		mirax_log "xray[$slot] is running on port $(mirax_engine_port "$slot") (pid $pid, memory limit ${limit:-0}MB)"
		return 0
	fi

	tail -6 "$log" 2>/dev/null | cut -c1-240 >&2
	xray_stop_slot "$slot"
	return 1
}

# Wait for a process to go, then insist. $1 pid
_xray_kill() {
	local i=0
	kill "$1" 2>/dev/null || return 0
	while [ "$i" -lt 4 ] && kill -0 "$1" 2>/dev/null; do
		# A zombie has already let go of its ports and memory.
		grep -q '^State:[[:space:]]*Z' "/proc/$1/status" 2>/dev/null && return 0
		sleep 1
		i=$((i + 1))
	done
	kill -9 "$1" 2>/dev/null
	return 0
}

# $1 slot
xray_stop_slot() {
	local pid
	if pid="$(mirax_slot_pid "$1")"; then
		_xray_kill "$pid"
		mirax_log "xray[$1] stopped"
	fi
	rm -f "$(mirax_slot_pidfile "$1")"
}

xray_stop() {
	local pid

	xray_stop_slot a
	xray_stop_slot b
	rm -f "$ENGINE_SUM" "$XRAY_LEGACY_PIDFILE"

	# Anything of ours that outlived its pidfile - a crash, a kill -9, an
	# interrupted handover, the single-slot layout of old - still holds a
	# port and would answer with a stale config. The bootstrap tunnel is not
	# touched: it belongs to a measurement that may be running right now.
	for pid in $(ps w 2>/dev/null | grep "[x]ray run -c $MIRAX_DIR/xray" | awk '{print $1}'); do
		_xray_kill "$pid"
		mirax_log "swept an orphaned engine (pid $pid)"
	done
}

# ---- config ------------------------------------------------------------------

# Everything that would make a restart worthwhile, minus the tproxy port,
# which differs purely because of the slot. The lists count too: Xray reads
# geosite.dat once, at startup, so a new file needs a new process even when
# the config text is identical. And so does Xray itself.
_engine_sum() {
	{
		sed "s/\"port\": $2,/\"port\": TPROXY,/" "$1"
		cat "$(mirax_geosite_path)" 2>/dev/null
		mirax_mem_limit
		date -r "$XRAY_BIN" +%s
		ls -l "$XRAY_BIN" | awk '{ print $5 }'
	} | md5sum | cut -d' ' -f1
}

# Build and check a config for slot $1. Leaves it in $TMP_CONFIG and its
# fingerprint in $BUILD_SUM; nothing that is running is touched.
engine_build() {
	local slot="$1" port active out='' line

	[ -s "$MIRAX_NODES" ] || { mirax_err "no cached subscription - run 'mirax update' first"; return 1; }
	[ -x "$XRAY_BIN" ] || { mirax_err "$XRAY_BIN is missing - install the Xray binary first"; return 1; }

	mirax_init
	mirax_xray_env
	port="$(mirax_slot_port "$slot")"

	active="$(umask 077; "$MIRAX_GEN" "$TMP_CONFIG" "$port" 2>"$TMP_CONFIG.warn")" || out=failed
	# What was skipped and why; the watchdog has nobody to print it for.
	while IFS= read -r line; do mirax_log "${line#mirax: }"; done < "$TMP_CONFIG.warn"
	rm -f "$TMP_CONFIG.warn"
	[ -z "$out" ] || { mirax_err "config generation failed"; return 1; }

	out="$("$XRAY_BIN" run -test -c "$TMP_CONFIG" 2>&1)" || {
		mirax_err "xray rejected the generated config: $(printf '%s' "$out" | tail -1 | cut -c1-300)"
		rm -f "$TMP_CONFIG"
		return 1
	}

	BUILD_SUM="$(_engine_sum "$TMP_CONFIG" "$port")"

	if [ "$(mirax_get main active_node)" != "$active" ]; then
		[ -n "$(mirax_get main active_node)" ] && \
			mirax_log "node '$(mirax_get main active_node)' is not in the subscription, using '$active'"
		mirax_set main active_node "$active"
	fi
	return 0
}

_engine_install() {
	local cfg
	cfg="$(mirax_slot_config "$1")"
	mv "$TMP_CONFIG" "$cfg" && chmod 600 "$cfg"
}

# ---- replacing the engine ----------------------------------------------------

# What matters is what a *fresh* engine costs while it starts, not what the
# running one has grown to over hours of traffic - the old one is still holding
# its own memory, we only need room beside it. Measured on this router: ~28MB
# at startup against ~59MB after a while. Echoes MB.
handover_needs() {
	echo $(($(mirax_get main handover_need 30) + $(mirax_get main handover_margin 20)))
}

# Is there room to run a second engine for the length of a handover?
handover_possible() {
	local avail need

	[ "$(mirax_get main handover 1)" = '1' ] || return 1
	mirax_steering_active || return 1
	mirax_xray_running || return 1

	need="$(handover_needs)"
	avail="$(mirax_mem_available)"
	[ -n "$avail" ] || return 1

	if [ "$avail" -lt "$need" ]; then
		mirax_log "only ${avail}MB free, a handover needs ~${need}MB - restarting in place instead"
		return 1
	fi
	return 0
}

# Raise the new engine beside the old one, move traffic across, let the old
# one finish what it was carrying. Connections in flight survive the switch;
# only what is still open when the drain ends is cut.
_engine_handover() {
	local from="$1" to="$2" old drain

	old="$(mirax_slot_pid "$from")"
	drain="$(mirax_get main drain_seconds 8)"

	xray_start_slot "$to" || {
		mirax_err "the new engine would not start - leaving the running one alone"
		return 1
	}

	# Until it takes over, the newcomer is the one the kernel should sacrifice.
	mirax_oom_bias "$(mirax_slot_pid "$to")" 800

	# Both engines cannot own the DNS address; the newcomer has been serving
	# it alongside the old one since it started (SO_REUSEPORT).
	mirax_nft_retarget "$(mirax_engine_port "$to")" || {
		xray_stop_slot "$to"
		return 1
	}

	mirax_slot_set "$to"
	mirax_oom_bias "$(mirax_slot_pid "$to")" 0
	# From here on the old engine is the expendable one.
	mirax_oom_bias "$old" 800
	mirax_log "handover $from -> $to, the old engine drains for ${drain}s"

	# Nobody has to wait for the drain. The pid is captured now, so this
	# cannot hit a later engine that reuses the slot.
	(
		sleep "$drain"
		_xray_kill "$old"
		[ "$(cat "$(mirax_slot_pidfile "$from")" 2>/dev/null)" = "$old" ] \
			&& rm -f "$(mirax_slot_pidfile "$from")"
	) </dev/null >/dev/null 2>&1 8>&- 9>&- &

	return 0
}

# Swap the engine where it stands, with traffic held - dropped rather than
# refused - so clients wait instead of getting an error. The config it
# replaces is kept, because "the new one does not start" is exactly when the
# old one is needed.
_engine_replace() {
	local slot="$1" cfg had=''

	cfg="$(mirax_slot_config "$slot")"
	# Whether or not it is running right now: an engine that just died was
	# still running on a config that starts.
	[ -s "$cfg" ] && { cp -p "$cfg" "$cfg.prev"; had=1; }
	_engine_install "$slot"

	mirax_hold_up
	xray_stop

	if xray_start_slot "$slot"; then
		rm -f "$cfg.prev"
		mirax_hold_down
		return 0
	fi

	if [ -n "$had" ]; then
		mv "$cfg.prev" "$cfg"
		# Not the config is on trial but the program, and the way back is
		# with whoever tries it. The traffic stays held meanwhile.
		[ -z "$XRAY_TRIAL" ] || return 1
		if xray_start_slot "$slot"; then
			mirax_hold_down
			mirax_err "the new config would not start - the previous one is running again"
			return 1
		fi
	fi

	engine_give_up
	return 1
}

# Start the engine over as it is, to get back what it has grown by. The traffic
# is held for the two or three seconds this takes.
engine_refresh() {
	local slot
	slot="$(mirax_slot_active)"
	mirax_hold_up
	xray_stop_slot "$slot"
	if xray_start_slot "$slot"; then
		mirax_hold_down
		return 0
	fi
	engine_give_up
	return 1
}

# Steering into an Xray that will not run is a black hole. Drop it, so the
# LAN keeps working over the plain route; the watchdog keeps trying.
engine_give_up() {
	mirax_steering_active || return 0
	mirax_err "xray is not running - removing the proxy rules so the LAN keeps working"
	mirax_steering_down
}

# Something in the settings, the node list or the site lists cannot be used, and
# nothing is running - a reboot, typically. The config of last time is still on
# disk and is a better answer than no VPN at all.
_engine_last_resort() {
	mirax_xray_running && return 0
	[ -s "$(mirax_slot_config "$1")" ] || return 1
	mirax_err "using the config that worked last time"
	xray_start_slot "$1" && mirax_steering_up
}

# Bring the running state in line with the configuration: build, and replace
# the engine only if that would change anything.
engine_apply() {
	local from to rc

	xray_recover
	from="$(mirax_slot_active)"

	if handover_possible; then
		to="$(mirax_slot_other)"
		xray_stop_slot "$to"
	else
		to="$from"
	fi

	engine_build "$to" || { _engine_last_resort "$from"; return 1; }

	if mirax_xray_running && [ "$(cat "$ENGINE_SUM" 2>/dev/null)" = "$BUILD_SUM" ]; then
		rm -f "$TMP_CONFIG"
		mirax_log "config unchanged, keeping the engine running"
	else
		rc=1
		if [ "$to" != "$from" ]; then
			_engine_install "$to"
			_engine_handover "$from" "$to" && rc=0
			# The program itself is what is being tried. The old one still
			# runs and carries traffic, so leave it at that.
			[ "$rc" = 0 ] || [ -z "$XRAY_TRIAL" ] || return 1
			# The config for the other slot names the other port, so
			# falling back means building it again for this one.
			[ "$rc" = 0 ] || {
				mirax_err "handover failed, restarting in place"
				engine_build "$from" || return 1
			}
		fi

		[ "$rc" = 0 ] || _engine_replace "$from" || {
			# Back on the previous config. It carries traffic like before,
			# also when this was the first start after a reboot.
			mirax_xray_running && ! mirax_steering_complete && mirax_steering_up
			return 1
		}
		echo "$BUILD_SUM" > "$ENGINE_SUM"
	fi

	mirax_steering_up || { mirax_steering_down; return 1; }
}

# ---- watchdog ----------------------------------------------------------------

# Why did the engine go? The kernel log knows about the usual reason.
_engine_post_mortem() {
	local pid
	pid="$(cat "$(mirax_slot_pidfile "$(mirax_slot_active)")" 2>/dev/null)"

	if [ -n "$pid" ] && dmesg 2>/dev/null | grep -q "Killed process $pid (xray)"; then
		echo "the kernel killed it: out of memory"
	else
		echo "its last words: $(tail -1 "$(mirax_slot_log "$(mirax_slot_active)")" 2>/dev/null | cut -c1-200)"
	fi
}

# One look at the running state; repairs what is missing. Returns 1 when the
# VPN is meant to be up and could not be brought up, 2 when it comes up but
# keeps dying and needs to be left alone for a while.
engine_check() {
	local slot why recent
	slot="$(mirax_slot_active)"

	if ! mirax_slot_running "$slot"; then
		if mirax_steering_active; then
			why="$(_engine_post_mortem)"
			mirax_err "xray is gone${why:+ ($why)} - starting it again"
			date +%s >> "$MIRAX_STATE/restarts"

			# Starting it over and over is worse than not having it: names do
			# not resolve in between. Let the LAN go direct for a while.
			recent="$(awk -v since="$(($(date +%s) - 300))" '$1 > since' "$MIRAX_STATE/restarts" | wc -l)"
			if [ "$recent" -gt 5 ]; then
				mirax_err "xray died $recent times in five minutes"
				xray_stop_slot "$slot"
				engine_give_up
				return 2
			fi

			mirax_hold_up
			# The config is known to have worked, so there is nothing to
			# rebuild and the outage stays at a couple of seconds.
			if xray_start_slot "$slot"; then
				mirax_hold_down
				return 0
			fi
			engine_give_up
			return 1
		fi
		# Up on the previous config counts as up: the reason is in the log,
		# and trying again every minute would not change it.
		engine_apply || { mirax_xray_running && mirax_steering_active; }
		return
	fi

	mirax_steering_complete && return 0

	mirax_log "the proxy rules are incomplete, putting them back"
	mirax_steering_up
}
