#!/usr/bin/env bash
# Install the package into the OpenWrt test container and exercise it.
# The container has no real LAN, so this checks generation, syntax and the
# tunnel itself - not live traffic steering.
set -uo pipefail

CT=owrt
IMAGE=owrt-mirax:base
LIVE=ok            # set to "refused" when the provider turns the fetch down
XRAY_LOCAL=/tmp/claude-0/-home--git-lucy-signbox/e97ab430-6788-4597-a76b-1d79b7d336fb/scratchpad/xnew/xray
fail=0

# The daemon does not survive between sessions here; bring it and the
# container back up rather than failing every check with a socket error.
ensure_container() {
	if ! docker info >/dev/null 2>&1; then
		echo "==> starting dockerd"
		setsid dockerd --iptables=false --ip6tables=false >/var/log/dockerd.log 2>&1 &
		for _ in $(seq 1 30); do
			docker info >/dev/null 2>&1 && break
			sleep 1
		done
	fi

	docker info >/dev/null 2>&1 || { echo "dockerd will not start; see /var/log/dockerd.log" >&2; exit 1; }

	if ! docker ps --format '{{.Names}}' | grep -qx "$CT"; then
		echo "==> starting container $CT"
		docker start "$CT" >/dev/null 2>&1 || \
			docker run -d --name "$CT" --network host --privileged \
				-v "$PWD":/work "$IMAGE" tail -f /dev/null >/dev/null
	fi

	docker exec "$CT" sh -c 'mkdir -p /var/lock /var/run /tmp/mirax' >/dev/null 2>&1

	# Current Xray, the whole point of this rewrite: the feed's 25.1.30
	# cannot complete REALITY, so the tests would prove nothing with it.
	if ! docker exec "$CT" sh -c '/usr/bin/xray version 2>/dev/null | head -1 | grep -qE "Xray 2[6-9]"'; then
		echo "==> installing current xray into the container"
		if [ -x "$XRAY_LOCAL" ]; then
			docker cp "$XRAY_LOCAL" "$CT:/usr/bin/xray" >/dev/null
		else
			docker exec "$CT" sh -c '
				set -e
				opkg list-installed 2>/dev/null | grep -q "^unzip " || opkg install unzip >/dev/null 2>&1 || true
				tag=$(curl -fsSL https://api.github.com/repos/XTLS/Xray-core/releases/latest \
					| sed -n "s/.*\"tag_name\": *\"\([^\"]*\)\".*/\1/p" | head -1)
				curl -fsSL -o /tmp/xray.zip \
					"https://github.com/XTLS/Xray-core/releases/download/$tag/Xray-linux-64.zip"
				unzip -o -j /tmp/xray.zip xray -d /usr/bin >/dev/null
				rm -f /tmp/xray.zip
			' || { echo "could not install xray into the container" >&2; exit 1; }
		fi
		docker exec "$CT" chmod +x /usr/bin/xray
	fi
}

ensure_container

say()  { printf '\n\033[1m== %s\033[0m\n' "$*"; }
ok()   { printf '  \033[32mok\033[0m   %s\n' "$*"; }
bad()  { printf '  \033[31mFAIL\033[0m %s\n' "$*"; fail=$((fail + 1)); }

run()  { docker exec -i "$CT" sh -c "$*"; }
try()  { if run "$1" >/tmp/ct.out 2>&1; then ok "$2"; else bad "$2"; sed 's/^/       /' /tmp/ct.out | tail -15; fi; }

say "installing package files"
run 'rm -rf /etc/mirax /etc/config/mirax; mkdir -p /var/lock /var/run /tmp/mirax'
run 'cp -a /work/package/mirax/root/. /'
ok "files copied"
run '/usr/bin/xray version | head -1 | sed "s/^/  /"'

say "shell syntax"
for f in /usr/bin/mirax /usr/lib/mirax/common.sh /usr/lib/mirax/subscription.sh \
         /usr/lib/mirax/network.sh /usr/lib/mirax/rulesets.sh /usr/lib/mirax/probe.sh \
         /etc/init.d/mirax /etc/hotplug.d/firewall/99-mirax; do
	try "sh -n $f" "sh -n $(basename "$f")"
done

say "ucode syntax"
try 'ucode -c -o /dev/null /usr/share/mirax/gen-config.uc'    "gen-config.uc compiles"
try 'ucode -c -o /dev/null /usr/share/mirax/gen-bootstrap.uc' "gen-bootstrap.uc compiles"
try 'ucode -c -o /dev/null /usr/libexec/rpcd/luci.mirax'      "luci.mirax compiles"

say "subscriptions"
SUB_URL="$(sed -n "s/^SUB_URL='\([^']*\)'.*/\1/p" router-snapshot/update-singbox.sh | head -1)"
try "mirax sub add 'Test VPN' '$SUB_URL'" "adding a subscription"
try 'mirax subs | grep -q "test_vpn"' "it is listed"
run 'mirax sub use test_vpn' >/dev/null 2>&1

# The provider answers 200 even when it refuses (device limit), so a failed
# fetch must not stop the rest of the suite - fall back to the last known
# good list captured from the router.
if run '. /usr/lib/mirax/subscription.sh && mirax_fetch_subscription' >/tmp/ct.out 2>&1; then
	ok "fetching and decoding the subscription"
else
	reason="$(sed -n 's/.*provider refused: //p' /tmp/ct.out | head -1)"
	if [ -n "$reason" ] && [ -s router-snapshot/nodes.txt ]; then
		printf '  \033[33mskip\033[0m %s\n' "live fetch refused (${reason%% (*}); using the saved list"
		docker cp router-snapshot/nodes.txt "$CT:/etc/mirax/nodes.txt" >/dev/null
		LIVE=refused
	else
		bad "fetching and decoding the subscription"
		sed 's/^/       /' /tmp/ct.out | tail -5
	fi
fi
run 'echo "  nodes: $(grep -c "^vless://" /etc/mirax/nodes.txt 2>/dev/null)"'

say "a provider refusal never replaces a working list"
run 'printf "%s\n" "vless://x@0.0.0.0:1?security=reality#Limit%20of%20devices%20reached" > /tmp/refusal.txt'
try '. /usr/lib/mirax/subscription.sh && [ "$(mirax_refusal_message /tmp/refusal.txt)" = "Limit of devices reached" ]' \
	"a 0.0.0.0 placeholder is recognised as a refusal"
try '. /usr/lib/mirax/subscription.sh && [ -z "$(mirax_refusal_message /etc/mirax/nodes.txt)" ]' \
	"a real node list is not"
run 'mirax subs | sed "s/^/  /"'
try "mirax sub add 'Second' '$SUB_URL' && mirax subs | grep -q second && mirax sub del second" \
	"a second subscription can be added and removed"

say "rule lists (through the VPN)"
run 'MIRAX_VERBOSE=1 mirax rulesets' 2>&1 | sed 's/^/  /' | tail -4
try 'test -s /etc/mirax/assets/geosite.dat' "geosite.dat stored"
run 'mirax lists'

say "config generation"
try 'mirax generate' "mirax generate"
try 'XRAY_LOCATION_ASSET=/etc/mirax/assets xray run -test -c /etc/mirax/xray.json' "xray accepts the generated config"

say "generated config shape"
run 'echo "  outbound order: $(jsonfilter -i /etc/mirax/xray.json -e "@.outbounds[*].tag" | tr "\n" " ")"'
run 'echo "  inbounds:       $(jsonfilter -i /etc/mirax/xray.json -e "@.inbounds[*].tag" | tr "\n" " ")"'
run 'echo "  routing rules:  $(jsonfilter -i /etc/mirax/xray.json -e "@.routing.rules[*].outboundTag" | tr "\n" " ")"'
run 'echo "  active node:    $(uci -q get mirax.main.active_node)"'

say "commented entries are parked, not applied"
run 'uci -q delete mirax.routing.domain
     uci add_list mirax.routing.domain="# a note"
     uci add_list mirax.routing.domain="#parked.example"
     uci add_list mirax.routing.domain="active.example"
     uci add_list mirax.routing.exclude_subnet="# and here too"
     uci commit mirax; mirax generate' >/dev/null 2>&1
try 'jsonfilter -i /etc/mirax/xray.json -e "@.routing.rules[*].domain[*]" | grep -qx "domain:active.example"' \
	"an active domain reaches the config"
try '! jsonfilter -i /etc/mirax/xray.json -e "@.routing.rules[*].domain[*]" | grep -q "parked\|# "' \
	"commented domains do not"
try '. /usr/lib/mirax/network.sh && f=$(mirax_nft_build) && ! grep -o "elements = {.*}" "$f" | grep -q "#"' \
	"commented subnets stay out of the nft set"
run 'uci -q delete mirax.routing.domain
     uci -q del_list mirax.routing.exclude_subnet="# and here too"
     uci commit mirax; mirax generate' >/dev/null 2>&1

say "DNS upstream accepts both a URL and a bare host"
run 'uci set mirax.main.dns_upstream="https://dns.quad9.net/dns-query"; uci commit mirax; mirax generate' >/dev/null 2>&1
try 'jsonfilter -i /etc/mirax/xray.json -e "@.dns.servers[0]" | grep -qx "https://dns.quad9.net/dns-query"' "full DoH URL is used as given"
run 'uci set mirax.main.dns_upstream="cloudflare-dns.com"; uci commit mirax; mirax generate' >/dev/null 2>&1
try 'jsonfilter -i /etc/mirax/xray.json -e "@.dns.servers[0]" | grep -qx "https://cloudflare-dns.com/dns-query"' "bare host gets the /dns-query path"
try 'XRAY_LOCATION_ASSET=/etc/mirax/assets xray run -test -c /etc/mirax/xray.json' "xray still accepts the config"
run 'uci set mirax.main.dns_upstream="https://dns.google/dns-query"; uci commit mirax; mirax generate' >/dev/null 2>&1

say "nodes"
try 'mirax nodes' "mirax nodes"
run 'mirax nodes | sed "s/^/  /"'

say "the tunnel actually carries traffic"
# While the provider is refusing the subscription it also refuses the
# tunnel, so a failure here says nothing about the code.
if [ "$LIVE" = 'refused' ] && ! run 'mirax ping' >/dev/null 2>&1; then
	printf '  \033[33mskip\033[0m %s\n' "node unreachable while the subscription is refused"
	run 'mirax pings >/dev/null 2>&1 || true'
else
	try 'mirax ping' "ping the active node through a real request"
	run 'mirax ping 2>/dev/null | sed "s/^/  /"'
	try 'mirax pings | grep -q "\"ms\""' "the measurement is cached for the UI"
fi

say "unsupported nodes are still listed, with a reason"
run 'printf "%s\n" "hy2://secret@example.org:12443?sni=example.org#Hysteria node" >> /etc/mirax/nodes.txt'
try 'echo "{}" | /usr/libexec/rpcd/luci.mirax call nodes | grep -q "hysteria2"' \
	"the hysteria2 entry is reported with its reason"
run 'echo "{}" | /usr/libexec/rpcd/luci.mirax call nodes | grep -A2 "\"hy2\"" | sed "s/^/  /"'
run 'sed -i "/^hy2:/d" /etc/mirax/nodes.txt'

say "nftables ruleset"
# The `socket` expression needs nft_socket, which the WSL kernel under this
# container does not provide; the router has it, so check the rest here.
if run 'lsmod 2>/dev/null | grep -q nft_socket'; then
	try '. /usr/lib/mirax/network.sh && f=$(mirax_nft_build) && nft -c -f "$f"' "generated nft ruleset is valid"
else
	try '. /usr/lib/mirax/network.sh && f=$(mirax_nft_build) && grep -v "socket transparent" "$f" > /tmp/mirax/nosock.nft && nft -c -f /tmp/mirax/nosock.nft' \
		"nft ruleset is valid (socket rule skipped: no nft_socket in this kernel)"
fi

say "rpcd backend"
try '/usr/libexec/rpcd/luci.mirax list' "backend lists its methods"
try 'echo "{}" | /usr/libexec/rpcd/luci.mirax call status' "backend status call"
run 'echo "{}" | /usr/libexec/rpcd/luci.mirax call status | sed "s/^/  /"'
try 'echo "{}" | /usr/libexec/rpcd/luci.mirax call nodes' "backend nodes call"

printf '\n'
if [ "$fail" -eq 0 ]; then
	printf '\033[32mall checks passed\033[0m\n'
else
	printf '\033[31m%d check(s) failed\033[0m\n' "$fail"
fi
exit "$fail"
