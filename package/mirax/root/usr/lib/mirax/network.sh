#!/bin/sh
# mirax: transparent-proxy steering (nftables + policy routing + dnsmasq).

. /usr/lib/mirax/common.sh

# Where dnsmasq actually looks for extra configuration. OpenWrt 24.10 gives
# every instance a directory of its own (/tmp/dnsmasq.<section>.d); before
# that, or when confdir is set by hand, it is something else. The generated
# config knows, so ask it - a file in the wrong directory is ignored without
# a word, and the DNS interception silently does nothing.
mirax_dnsmasq_dir() {
	local dir section
	dir="$(sed -n 's/^conf-dir=\([^,]*\).*/\1/p' /var/etc/dnsmasq.conf* 2>/dev/null | head -1)"

	if [ -z "$dir" ]; then
		dir="$(uci -q get dhcp.@dnsmasq[0].confdir)"
		dir="${dir%%,*}"
	fi
	if [ -z "$dir" ]; then
		if grep -q 'dnsmasq${cfg:+' /etc/init.d/dnsmasq 2>/dev/null; then
			section="$(uci -q show dhcp.@dnsmasq[0] | sed -n 's/^dhcp\.\([^.=]*\)=dnsmasq$/\1/p')"
			case "$section" in
				@*) section="$(ucode -e 'import { cursor } from "uci";
					let c = cursor(); c.load("dhcp");
					c.foreach("dhcp", "dnsmasq", s => { print(s[".name"]); return false; });')" ;;
			esac
			dir="/tmp/dnsmasq${section:+.$section}.d"
		else
			dir='/tmp/dnsmasq.d'
		fi
	fi
	echo "$dir"
}

# Install stdin as $1 in dnsmasq's directory and restart it if that changed
# anything. A reload only makes dnsmasq re-read hosts files; options dropped
# into conf-dir need a restart, which costs a second of failed lookups.
mirax_dnsmasq_put() {
	local dir stale
	dir="$(mirax_dnsmasq_dir)"
	mkdir -p "$dir"

	# Left behind by a version that wrote to a fixed path.
	stale="/tmp/dnsmasq.d/$1"
	[ "$dir" != '/tmp/dnsmasq.d' ] && rm -f "$stale"

	mirax_write_if_changed "$dir/$1" || return 0
	chmod 644 "$dir/$1"
	/etc/init.d/dnsmasq restart >/dev/null 2>&1
}

mirax_dnsmasq_drop() {
	local dir
	dir="$(mirax_dnsmasq_dir)"
	[ -f "$dir/$1" ] || return 0
	rm -f "$dir/$1"
	/etc/init.d/dnsmasq restart >/dev/null 2>&1
}

mirax_nft_file() { echo "/tmp/mirax/mirax.nft"; }

_nft_set_elements() {
	# UCI list -> nft set elements, without the comments the text editor
	# allows and without anything that is not an IPv4 range: one bad line
	# would make nft refuse the whole table.
	ucode -e '
		import { cursor } from "uci";
		import { active_entries, clean_subnet } from "mirax";
		let c = cursor();
		c.load("mirax");
		print(join(", ", filter(map(active_entries(c.get("mirax", "routing", ARGV[0])),
		                            s => clean_subnet(s)), s => s != null)));
	' -- "$1"
}

# $1 optional tproxy port; defaults to the active slot's.
mirax_nft_build() {
	local mark port lan file v4
	mark="$(mirax_get main route_mark 0x1602)"
	port="${1:-$(mirax_engine_port "$(mirax_slot_active)")}"
	lan="$(mirax_get main lan_device br-lan)"
	file="$(mirax_nft_file)"

	mkdir -p /tmp/mirax
	v4="$(_nft_set_elements exclude_subnet)"

	{
		# Replace the table in a single transaction: without the delete the
		# rules would be appended to the old ones, and doing the delete as a
		# separate command would leave a gap where nothing is steered.
		echo "table inet $NFT_TABLE"
		echo "delete table inet $NFT_TABLE"
		echo
		echo "table inet $NFT_TABLE {"
		echo "	set bypass4 {"
		echo "		type ipv4_addr"
		echo "		flags interval"
		echo "		auto-merge"
		[ -n "$v4" ] && echo "		elements = { $v4 }"
		echo "	}"
		echo
		echo "	chain prerouting {"
		echo "		type filter hook prerouting priority mangle; policy accept;"
		echo
		# TCP only, deliberately. For TCP this is the usual divert shortcut:
		# packets of an accepted connection go straight to their socket. For
		# UDP it breaks the flow - xray opens a transparent socket bound to
		# the original destination to answer from, every later packet of the
		# same flow matches that socket instead of the tproxy listener, and
		# xray never reads from it. Only the first datagram of any UDP flow
		# would get a reply: DNS, QUIC, games and WebRTC all silently die.
		echo "		# packets of an accepted TCP connection go straight to their socket"
		echo "		meta l4proto tcp socket transparent 1 meta mark set $mark accept"
		echo
		echo "		# only steer traffic coming from the LAN"
		echo "		iifname != \"$lan\" return"
		echo
		echo "		# never steer traffic addressed to the router itself"
		echo "		fib daddr type local return"
		echo "		ip daddr @bypass4 return"
		echo
		echo "		meta l4proto tcp counter tproxy ip to 127.0.0.1:$port meta mark set $mark accept"
		echo "		meta l4proto udp counter tproxy ip to 127.0.0.1:$port meta mark set $mark accept"
		echo "	}"
		echo "}"
	} > "$file"

	echo "$file"
}

# $1 optional tproxy port.
mirax_nft_apply() {
	local file
	file="$(mirax_nft_build "${1:-}")"

	# A load is one transaction: it either replaces the table or changes
	# nothing, so there is no point in a separate dry run.
	nft -f "$file" || { mirax_err "nftables refused the ruleset ($file)"; return 1; }

	mirax_log "nftables table inet $NFT_TABLE loaded"
}

# Repoint steering at another tproxy port without a gap: the chain is
# replaced in one nft transaction, so no packet sees an empty table.
mirax_nft_retarget() {
	local port="$1" file

	mirax_steering_active || return 1

	file="$(mirax_nft_build "$port")"
	if nft -f "$file"; then
		mirax_log "steering now points at 127.0.0.1:$port"
		return 0
	fi

	mirax_err "could not repoint steering to $port"
	return 1
}

mirax_nft_clear() {
	nft delete table inet "$NFT_TABLE" 2>/dev/null
	rm -f "$(mirax_nft_file)"
}

# The ip built into BusyBox - what a stock install has - only knows table
# numbers up to 255 and refuses the default of 1602. ip-full takes any.
mirax_route_table() {
	local table
	table="$(mirax_get main route_table 1602)"
	if [ "$table" -gt 255 ] 2>/dev/null; then
		case "$(readlink -f "$(command -v ip)")" in
			*/busybox) table=162 ;;
		esac
	fi
	echo "$table"
}

mirax_route_apply() {
	local mark table
	mark="$(mirax_get main route_mark 0x1602)"
	table="$(mirax_route_table)"

	while ip rule del pref 1602 2>/dev/null; do :; done
	ip rule add fwmark "$mark" lookup "$table" pref 1602 \
		&& ip route replace local default dev lo table "$table" \
		|| { mirax_err "cannot install the policy route"; return 1; }

	mirax_log "policy route: fwmark $mark -> table $table"
}

mirax_route_clear() {
	local table
	table="$(mirax_route_table)"

	while ip rule del pref 1602 2>/dev/null; do :; done
	ip route flush table "$table" 2>/dev/null
}

mirax_dns_apply() {
	local listen

	listen="$(mirax_engine_dns "$(mirax_slot_active)")"
	[ -n "$listen" ] || { mirax_dns_clear; return 0; }

	{
		echo "# generated by mirax - do not edit"
		echo "no-resolv"
		echo "server=$listen#53"
	} | mirax_dnsmasq_put mirax.conf
}

mirax_dns_clear() {
	mirax_dnsmasq_drop mirax.conf
}

# ---- the hold ---------------------------------------------------------------
#
# While Xray restarts there is nothing behind the tproxy port, and what the
# steering rules match either gets an RST or slips past them to the plain
# route - an instant error, or a request for a blocked site leaving outside the
# tunnel. Dropping those packets instead makes the client retransmit: the
# connection waits a few seconds and then goes through, which is what a brief
# restart should feel like.
#
# Runs at a slightly earlier priority than the steering chain so the drop wins
# while it exists, and is deleted the moment Xray is listening again.

mirax_hold_file() { echo "/tmp/mirax/hold.nft"; }

mirax_hold_active() {
	nft list chain inet "$NFT_TABLE" hold >/dev/null 2>&1
}

mirax_hold_up() {
	local lan file own timeout

	[ "$(mirax_get main hold_on_restart 1)" = '1' ] || return 0
	mirax_steering_active || return 0
	mirax_hold_active && return 0

	lan="$(mirax_get main lan_device br-lan)"
	file="$(mirax_hold_file)"
	mkdir -p /tmp/mirax

	{
		echo "table inet $NFT_TABLE {"
		echo "	chain hold {"
		echo "		type filter hook prerouting priority mangle - 5; policy accept;"
		echo
		# Same reasoning as in the steering chain: matching UDP here would
		# single out the reply socket rather than the flow.
		echo "		# packets of a TCP connection that still has a live socket"
		echo "		meta l4proto tcp socket transparent 1 return"
		echo
		echo "		iifname != \"$lan\" return"
		echo "		fib daddr type local return"
		echo "		ip daddr @bypass4 return"
		echo
		echo "		# make the client wait rather than fail"
		echo "		meta l4proto { tcp, udp } counter drop"
		echo "	}"
		echo "}"
	} > "$file"

	if nft -f "$file" 2>/dev/null; then
		mirax_log "holding LAN traffic while the engine restarts"

		# A hold that outlives the process that set it would silently take
		# the LAN offline, so it expires on its own no matter what happens
		# to us. The token keeps an old timer from ending a newer hold.
		own="$$.$(cut -d' ' -f1 /proc/uptime)"
		timeout="$(mirax_get main hold_timeout 30)"
		echo "$own" > "$MIRAX_STATE/hold"
		(
			sleep "$timeout"
			[ "$(cat "$MIRAX_STATE/hold" 2>/dev/null)" = "$own" ] || exit 0
			if nft list chain inet "$NFT_TABLE" hold >/dev/null 2>&1; then
				nft delete chain inet "$NFT_TABLE" hold 2>/dev/null
				logger -t mirax -p daemon.err -- "hold expired on its own - the restart never finished"
			fi
		) </dev/null >/dev/null 2>&1 8>&- 9>&- &

		return 0
	fi

	mirax_err "could not install the hold rule; the restart will refuse connections"
	return 1
}

mirax_hold_down() {
	rm -f "$MIRAX_STATE/hold"
	mirax_hold_active || return 0
	nft delete chain inet "$NFT_TABLE" hold 2>/dev/null
	rm -f "$(mirax_hold_file)"
	mirax_log "hold released"
}

mirax_offload_warning() {
	local sw hw
	sw="$(uci -q get firewall.@defaults[0].flow_offloading)"
	hw="$(uci -q get firewall.@defaults[0].flow_offloading_hw)"
	if [ "$sw" = "1" ] || [ "$hw" = "1" ]; then
		mirax_log "warning: firewall flow offloading is enabled; offloaded flows skip tproxy"
	fi
}

mirax_steering_up() {
	mirax_nft_apply && mirax_route_apply || return 1
	mirax_dns_apply
	mirax_offload_warning
	return 0
}

# All three pieces, not only the table: a network restart takes the route in
# our table away with the loopback interface, and marked packets then go
# nowhere while the ruleset still looks fine.
mirax_steering_complete() {
	local table slot dns
	table="$(mirax_route_table)"
	slot="$(mirax_slot_active)"
	dns="$(mirax_engine_dns "$slot")"

	nft list chain inet "$NFT_TABLE" prerouting 2>/dev/null \
		| grep -q ":$(mirax_engine_port "$slot") " || return 1
	ip rule 2>/dev/null | grep -q '^1602:' || return 1
	ip route show table "$table" 2>/dev/null | grep -q '^local default' || return 1
	[ -z "$dns" ] || grep -qxF "server=$dns#53" "$(mirax_dnsmasq_dir)/mirax.conf" 2>/dev/null
}

mirax_steering_down() {
	mirax_hold_down
	mirax_dns_clear
	mirax_route_clear
	mirax_nft_clear
	mirax_log "steering removed"
}

mirax_steering_active() {
	nft list table inet "$NFT_TABLE" >/dev/null 2>&1
}
