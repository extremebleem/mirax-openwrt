#!/bin/sh
# mirax: per-person routing profiles.
#
# Each profile is a UCI section with its own domain and subnet lists. They are
# merged into one Xray config, but edited separately - from LuCI, or from the
# profile's own page on the local domain, so nobody needs the router admin
# panel to add a site they care about.

. /usr/lib/mirax/common.sh

mirax_profile_ids() {
	uci -q show mirax 2>/dev/null \
		| sed -n "s/^mirax\.\([^.=]*\)=profile$/\1/p"
}

mirax_profile_exists() {
	[ "$(uci -q get "mirax.$1")" = 'profile' ]
}

mirax_profile_name() {
	local n
	n="$(uci -q get "mirax.$1.name")"
	[ -n "$n" ] && echo "$n" || echo "$1"
}

mirax_profile_enabled() {
	[ "$(uci -q get "mirax.$1.enabled")" != '0' ]
}

# A profile's id is its host name, so it is limited to what DNS accepts. UCI
# is stricter still and has no dashes in section names: my-pc is stored as
# my_pc, and the page of my_pc is my-pc.<domain>.
mirax_profile_valid_id() {
	case "$1" in
		''|*[!a-z0-9-]*) return 1 ;;
		-*|*-)           return 1 ;;
	esac
	[ "${#1}" -le 30 ]
}

mirax_profile_section() { echo "$1" | tr 'A-Z-' 'a-z_'; }
mirax_profile_host()    { echo "$1" | tr 'A-Z_' 'a-z-'; }

mirax_profile_add() { mirax_uci_locked _mirax_profile_add "$@"; }
_mirax_profile_add() {
	local id="$1" name="$2" section

	mirax_profile_valid_id "$id" || {
		mirax_err "profile id must be lowercase letters, digits and dashes: '$id'"
		return 1
	}
	section="$(mirax_profile_section "$id")"
	[ -z "$(uci -q get "mirax.$section")" ] || { mirax_err "the name '$id' is already taken"; return 1; }

	uci set "mirax.$section=profile" \
		&& uci set "mirax.$section.name=${name:-$id}" \
		&& uci set "mirax.$section.enabled=1" \
		&& uci commit mirax || return 1

	mirax_log "profile '$id' created: http://$id.$(mirax_get main portal_domain mirax.cfg)/"
}

mirax_profile_del() { mirax_uci_locked _mirax_profile_del "$@"; }
_mirax_profile_del() {
	local id="$1"
	mirax_profile_exists "$id" || id="$(mirax_profile_section "$1")"
	mirax_profile_exists "$id" || { mirax_err "no such profile: $1"; return 1; }

	uci delete "mirax.$id"
	uci commit mirax
	mirax_log "profile '$1' removed"
}

# Count of active entries, comments excluded - what actually routes.
mirax_profile_count() {
	ucode -e '
		import { cursor } from "uci";
		import { active_entries } from "mirax";
		let c = cursor();
		c.load("mirax");
		print(length(active_entries(c.get("mirax", ARGV[0], "domain"))) +
		      length(active_entries(c.get("mirax", ARGV[0], "subnet"))));
	' -- "$1"
}

mirax_profiles_list() {
	local id domain
	domain="$(mirax_get main portal_domain mirax.cfg)"

	for id in $(mirax_profile_ids); do
		printf '%s %-12s %-4s %-22s %s\n' \
			"$(mirax_profile_enabled "$id" && echo ' ' || echo 'x')" \
			"$id" \
			"$(mirax_profile_count "$id")" \
			"$(mirax_profile_host "$id").$domain" \
			"$(mirax_profile_name "$id")"
	done
}
