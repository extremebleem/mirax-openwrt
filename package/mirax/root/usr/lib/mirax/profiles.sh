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

# Profile ids double as host names, so keep them to what DNS accepts.
mirax_profile_valid_id() {
	case "$1" in
		''|*[!a-z0-9-]*) return 1 ;;
		-*|*-)           return 1 ;;
	esac
	[ "${#1}" -le 30 ]
}

mirax_profile_add() {
	local id="$1" name="$2"

	mirax_profile_valid_id "$id" || {
		mirax_err "profile id must be lowercase letters, digits and dashes: '$id'"
		return 1
	}
	mirax_profile_exists "$id" && { mirax_err "profile '$id' already exists"; return 1; }

	uci set "mirax.$id=profile"
	uci set "mirax.$id.name=${name:-$id}"
	uci set "mirax.$id.enabled=1"
	uci commit mirax

	mirax_log "profile '$id' created"
}

mirax_profile_del() {
	local id="$1"
	mirax_profile_exists "$id" || { mirax_err "no such profile: $id"; return 1; }

	uci delete "mirax.$id"
	uci commit mirax
	mirax_log "profile '$id' removed"
}

# Count of active entries, comments excluded - what actually routes.
mirax_profile_count() {
	ucode -e '
		import { cursor } from "uci";
		let c = cursor();
		c.load("mirax");

		let n = 0;
		for (let opt in [ "domain", "subnet" ]) {
			let v = c.get("mirax", ARGV[0], opt);
			if (v == null || v == "") continue;
			for (let item in (type(v) == "array") ? v : [ v ]) {
				item = trim("" + item);
				if (item != "" && substr(item, 0, 1) != "#")
					n++;
			}
		}
		print(n);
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
			"$id.$domain" \
			"$(mirax_profile_name "$id")"
	done
}
