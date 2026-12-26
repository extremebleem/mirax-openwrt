#!/bin/sh
# mirax: fetch the provider subscription and cache it as plain node URIs.
#
# The base subscription (base64 list of vless:// URIs) is used rather than
# the provider's /singbox profile: Xray is the engine here, and the URI list
# is what every Xray-based client consumes.

. /usr/lib/mirax/common.sh
. /usr/lib/mirax/subs.sh

HWID_FILE='/etc/mirax/hwid'

mirax_hwid() {
	local mid wan_if wan_mac hwid

	# Reuse an existing identity: providers count devices by HWID, and the
	# previous sing-box setup already registered one.
	for f in "$HWID_FILE" /etc/sing-box/remnawave.hwid; do
		if [ -s "$f" ]; then
			cat "$f"
			return 0
		fi
	done

	mid="$(cat /etc/machine-id 2>/dev/null)"
	[ -n "$mid" ] || mid="$(tr -d '-' < /proc/sys/kernel/random/uuid 2>/dev/null)"

	wan_if="$(ubus call network.interface.wan status 2>/dev/null | jsonfilter -e '@.device' 2>/dev/null)"
	[ -n "$wan_if" ] || wan_if='eth0'
	wan_mac="$(cat "/sys/class/net/$wan_if/address" 2>/dev/null)"

	hwid="owrt-$(printf '%s' "${mid}:${wan_mac}:singbox-openwrt-v1" | sha256sum | cut -c1-32)"

	mkdir -p "$(dirname "$HWID_FILE")"
	printf '%s\n' "$hwid" > "$HWID_FILE"
	chmod 600 "$HWID_FILE"
	echo "$hwid"
}

# Decode the payload if it is base64; pass it through when already plain.
_mirax_decode() {
	local src="$1" dst="$2"

	if grep -qE '^(vless|vmess|trojan|ss|hy2|hysteria2)://' "$src" 2>/dev/null; then
		cp "$src" "$dst"
		return 0
	fi

	ucode -e '
		import { readfile, writefile } from "fs";
		let raw = readfile(ARGV[0]);
		if (!raw) exit(1);
		let s = replace(raw, /[ \t\r\n]/g, "");
		// Both the URL-safe alphabet and missing padding are common.
		s = replace(replace(s, /-/g, "+"), /_/g, "/");
		s = replace(s, /=+$/, "");
		while (length(s) % 4) s += "=";
		let out = b64dec(s);
		if (!out) exit(1);
		writefile(ARGV[1], out);
	' -- "$src" "$dst" || return 1

	grep -qE '://' "$dst" 2>/dev/null
}

# A provider that refuses - device limit reached, plan expired - still answers
# 200, with one placeholder node pointing at 0.0.0.0 and the reason in its
# name. Accepting that would wipe a working list, so detect it and say why.
#
# Echoes the reason when the payload is a refusal, nothing when it is real.
mirax_refusal_message() {
	local file="$1" real

	real="$(sed -n 's|^vless://[^@]*@\([^:/?#]*\):.*|\1|p' "$file" | grep -vxc '0.0.0.0')"
	[ "${real:-0}" -eq 0 ] || return 0

	sed -n 's|^vless://.*#\(.*\)$|\1|p' "$file" | head -1 | sed 's/%20/ /g'
}

# $1 optional subscription id; defaults to the active one.
mirax_fetch_subscription() {
	local id url tmp dec hwid os_ver model count real message

	id="${1:-$(mirax_sub_active)}"
	[ -n "$id" ] || mirax_die "no subscription configured - add one first"

	url="$(mirax_sub_url "$id")"
	[ -n "$url" ] || mirax_die "subscription '$id' has no URL"

	mirax_init
	tmp="$(mktemp -t mirax-sub.XXXXXX)"
	dec="$tmp.dec"
	hwid="$(mirax_hwid)"
	os_ver="$(. /etc/openwrt_release; echo "$DISTRIB_RELEASE")"
	model="$(cat /tmp/sysinfo/model 2>/dev/null || echo 'OpenWrt Router')"

	mirax_log "downloading '$(mirax_sub_name "$id")'"

	# These two hold credentials.
	touch "$dec"; chmod 600 "$tmp" "$dec"

	if ! curl -fsSL --connect-timeout 15 -m 45 --max-filesize 4194304 \
		-H "User-Agent: $(mirax_get main user_agent v2rayNG/1.8.0)" \
		-H "x-hwid: $hwid" \
		-H "x-device-os: OpenWRT" \
		-H "x-ver-os: $os_ver" \
		-H "x-device-model: $model" \
		-o "$tmp" "$url"; then
		rm -f "$tmp" "$dec"
		mirax_die "subscription download failed"
	fi

	[ -s "$tmp" ] || { rm -f "$tmp" "$dec"; mirax_die "provider returned an empty response"; }

	if ! _mirax_decode "$tmp" "$dec"; then
		rm -f "$tmp" "$dec"
		mirax_die "subscription payload is neither a URI list nor base64"
	fi

	# Counted by the parser everything else uses: a line that merely starts
	# like a link must not push out a list that works.
	count="$(ucode -e 'import { usable_nodes } from "mirax"; print(length(usable_nodes(ARGV[0])));' -- "$dec")"
	[ "${count:-0}" -gt 0 ] || {
		rm -f "$tmp" "$dec"
		mirax_die "no VLESS nodes in the subscription (Xray cannot use hysteria2)"
	}

	message="$(mirax_refusal_message "$dec")"
	if [ -n "$message" ]; then
		rm -f "$tmp" "$dec"
		mirax_die "provider refused: $message (previous list kept)"
	fi

	# Providers do not always terminate the last line; without this a later
	# append would glue itself onto the final node.
	[ -n "$(tail -c1 "$dec")" ] && printf '\n' >> "$dec"

	mkdir -p "$MIRAX_SUBS_DIR"
	mv "$dec" "$(mirax_sub_cache "$id")"
	chmod 600 "$(mirax_sub_cache "$id")"
	rm -f "$tmp"

	# Only the active subscription feeds the engine.
	if [ "$id" = "$(mirax_sub_active)" ]; then
		cp "$(mirax_sub_cache "$id")" "$MIRAX_NODES"
		chmod 600 "$MIRAX_NODES"
	fi

	mirax_log "'$(mirax_sub_name "$id")' cached: $count VLESS node(s)"
}
