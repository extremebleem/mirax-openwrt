#!/bin/sh
# mirax: several subscriptions, one of them active.
#
# Each lives in its own UCI section; the node list it produced is cached
# per subscription, so switching back to one already fetched is instant and
# works offline.

. /usr/lib/mirax/common.sh

MIRAX_SUBS_DIR="$MIRAX_DIR/subs"

mirax_sub_cache() { echo "$MIRAX_SUBS_DIR/$1.txt"; }

mirax_sub_ids() {
	uci -q show mirax 2>/dev/null \
		| sed -n "s/^mirax\.\([^.=]*\)=subscription$/\1/p"
}

mirax_sub_exists() {
	[ "$(uci -q get "mirax.$1")" = 'subscription' ]
}

mirax_sub_active() {
	local id
	id="$(mirax_get main active_sub)"

	mirax_sub_exists "$id" && { echo "$id"; return 0; }

	# Fall back to the first one so a freshly added subscription just works.
	id="$(mirax_sub_ids | head -1)"
	[ -n "$id" ] || return 1
	echo "$id"
}

mirax_sub_name() {
	local n
	n="$(uci -q get "mirax.$1.name")"
	[ -n "$n" ] && echo "$n" || echo "$1"
}

mirax_sub_url() {
	uci -q get "mirax.$1.url"
}

# A stable, readable section id derived from the name.
_mirax_sub_id_for() {
	local base n=1 id
	base="$(printf '%s' "$1" | tr 'A-Z' 'a-z' | sed 's/[^a-z0-9]\+/_/g; s/^_//; s/_$//' | cut -c1-24)"
	[ -n "$base" ] || base='sub'

	id="$base"
	# Any section, not only a subscription: one called "Main" or "Routing"
	# would otherwise take over the settings, and deleting it would delete them.
	while [ -n "$(uci -q get "mirax.$id")" ]; do
		n=$((n + 1))
		id="${base}_$n"
	done
	echo "$id"
}

mirax_sub_add() { mirax_uci_locked _mirax_sub_add "$@"; }
_mirax_sub_add() {
	local name="$1" url="$2" id

	[ -n "$url" ] || { mirax_err "usage: mirax sub add <name> <url>"; return 1; }
	case "$url" in
		http://*|https://*) ;;
		*) mirax_err "the subscription address has to start with http:// or https://"; return 1 ;;
	esac
	name="$(printf '%s' "$name" | tr '\n\r\t' '   ')"
	[ -n "$name" ] || name='subscription'

	id="$(_mirax_sub_id_for "$name")"

	uci set "mirax.$id=subscription"
	uci set "mirax.$id.name=$name"
	uci set "mirax.$id.url=$url"
	[ -n "$(mirax_get main active_sub)" ] || uci set "mirax.main.active_sub=$id"
	uci commit mirax

	mirax_log "subscription '$name' added as $id"
	echo "$id"
}

mirax_sub_del() { mirax_uci_locked _mirax_sub_del "$@"; }
_mirax_sub_del() {
	local id="$1"
	mirax_sub_exists "$id" || { mirax_err "no such subscription: $id"; return 1; }

	uci delete "mirax.$id"
	rm -f "$(mirax_sub_cache "$id")"

	[ "$(mirax_get main active_sub)" = "$id" ] && uci -q delete mirax.main.active_sub
	uci commit mirax

	mirax_log "subscription $id removed"
}

# Point the engine at a subscription that was already fetched.
mirax_sub_use() { mirax_uci_locked _mirax_sub_use "$@"; }
_mirax_sub_use() {
	local id="$1" cache
	mirax_sub_exists "$id" || { mirax_err "no such subscription: $id"; return 1; }

	uci set "mirax.main.active_sub=$id"
	# The node names differ between subscriptions, so the old pick is moot.
	uci -q delete mirax.main.active_node
	uci commit mirax

	cache="$(mirax_sub_cache "$id")"
	if [ -s "$cache" ]; then
		(umask 077; cp "$cache" "$MIRAX_NODES")
		mirax_log "switched to subscription '$(mirax_sub_name "$id")'"
		return 0
	fi

	mirax_log "subscription '$(mirax_sub_name "$id")' has no cached nodes yet"
	return 2
}

mirax_subs_list() {
	local id active count
	active="$(mirax_sub_active 2>/dev/null)"

	for id in $(mirax_sub_ids); do
		count="$(grep -c '^vless://' "$(mirax_sub_cache "$id")" 2>/dev/null)"
		printf '%s %-20s %-4s %s\n' \
			"$([ "$id" = "$active" ] && echo '*' || echo ' ')" \
			"$id" "${count:-0}" "$(mirax_sub_name "$id")"
	done
}
