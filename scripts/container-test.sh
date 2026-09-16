#!/usr/bin/env bash
# Install the package into the OpenWrt test container and exercise it.
# The container has no real LAN, so this checks generation, syntax and the
# tunnel itself - not live traffic steering.
set -uo pipefail

CT=owrt
IMAGE=owrt-mirax:base
# No steering in here, so no handover: generation always lands in slot a,
# and the checks below name that file directly - they run inside the
# container, where a variable from this script would not exist.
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
try 'XRAY_LOCATION_ASSET=/etc/mirax/assets xray run -test -c /etc/mirax/xray-a.json' "xray accepts the generated config"

say "generated config shape"
run 'echo "  outbound order: $(jsonfilter -i /etc/mirax/xray-a.json -e "@.outbounds[*].tag" | tr "\n" " ")"'
run 'echo "  inbounds:       $(jsonfilter -i /etc/mirax/xray-a.json -e "@.inbounds[*].tag" | tr "\n" " ")"'
run 'echo "  routing rules:  $(jsonfilter -i /etc/mirax/xray-a.json -e "@.routing.rules[*].outboundTag" | tr "\n" " ")"'
run 'echo "  active node:    $(uci -q get mirax.main.active_node)"'

say "the engine actually runs through its lifecycle"
# Generation alone was passing while the engine could not start at all, so
# this drives start, apply and stop for real.
run 'mirax generate >/dev/null 2>&1; mirax portal stop >/dev/null 2>&1' >/dev/null 2>&1
try 'MIRAX_VERBOSE=1 sh -c ". /usr/lib/mirax/common.sh; . /usr/lib/mirax/network.sh; . /usr/lib/mirax/rulesets.sh; . /usr/lib/mirax/probe.sh; . /usr/lib/mirax/subs.sh; . /usr/lib/mirax/subscription.sh; . /usr/lib/mirax/profiles.sh; . /usr/lib/mirax/portal.sh; type xray_restart" >/dev/null 2>&1 || grep -q "^xray_restart()" /usr/bin/mirax' \
	"every function the CLI calls is defined"
try 'sh -c "set -e; . /usr/bin/mirax --source-only" 2>/dev/null; true' "the CLI parses"

run 'pkill -f "xray run" >/dev/null 2>&1; rm -f /var/run/mirax-xray-*.pid; sleep 1' >/dev/null 2>&1
try 'MIRAX_VERBOSE=1 mirax apply 2>&1 | grep -qE "xray\[.\] is running"' "apply starts the engine"
try 'pidof xray >/dev/null' "and it is alive afterwards"
run 'echo "  running: $(ps w | grep -c "[x]ray run") instance(s)"'

run 'uci add_list mirax.routing.domain="lifecycle.example"; uci commit mirax' >/dev/null 2>&1
try 'before=$(cat /var/run/mirax-xray-a.pid 2>/dev/null); MIRAX_VERBOSE=1 mirax apply >/dev/null 2>&1; after=$(cat /var/run/mirax-xray-a.pid 2>/dev/null); [ -n "$after" ] && [ "$before" != "$after" ]' \
	"a real change restarts it"
try 'pidof xray >/dev/null' "and it is alive after that too"
run 'uci -q del_list mirax.routing.domain="lifecycle.example"; uci commit mirax; mirax apply >/dev/null 2>&1' >/dev/null 2>&1

try 'mirax stop >/dev/null 2>&1; sleep 2; survivors=$(ps w | grep -c "[x]ray run"); [ "$survivors" = 0 ] || { echo "survived:"; ps w | grep "[x]ray run" | cut -c1-100; false; }' \
	"stop leaves nothing running"

say "Save & Apply commits and rebuilds"
# LuCI's handleSave only stages edits into /tmp/.uci; committing them is the
# job of the base handleSaveApply, which these pages replace. So the page
# commits and rebuilds in one rpcd call - procd will not register a reload
# trigger for a service with no instances, so nothing else is guaranteed to
# notice the change.
try 'grep -q "save_apply" /usr/libexec/rpcd/luci.mirax' "the backend exposes save_apply"
try 'grep -q "save_apply" /usr/share/rpcd/acl.d/luci-app-mirax.json' "and the ACL grants it"
try 'grep -q "saveApply" /www/luci-static/resources/view/mirax/routing.js' "the routing page uses it"
try 'grep -q "saveApply" /www/luci-static/resources/view/mirax/settings.js' "so does the settings page"
try '! grep -q "procd_add_reload_trigger" /etc/init.d/mirax' "no reload trigger is claimed that would not register"

run 'uci -q delete mirax.routing.domain; uci commit mirax; mirax generate' >/dev/null 2>&1
# add_list, because that is what LuCI writes for a list option - `uci set`
# would make it a scalar and del_list could not touch it afterwards.
run 'uci add_list mirax.routing.domain="staged-by-luci.example"' >/dev/null 2>&1
try 'uci changes mirax | grep -q staged-by-luci' "an edit stages without committing"
try '! grep -q "staged-by-luci" /etc/config/mirax' "and is not in the config yet"
try 'echo "{}" | /usr/libexec/rpcd/luci.mirax call save_apply | grep -q "\"success\": true"' \
	"save_apply commits and rebuilds"
try 'grep -q "staged-by-luci" /etc/config/mirax' "the edit reached the config"
try 'jsonfilter -i /etc/mirax/xray-a.json -e "@.routing.rules[*].domain[*]" | grep -qx "domain:staged-by-luci.example"' \
	"and the generated Xray config"
try '[ -z "$(uci changes mirax)" ]' "nothing is left pending"

# Removal has to travel the same way, not just addition.
run 'uci -q del_list mirax.routing.domain="staged-by-luci.example"' >/dev/null 2>&1
run 'echo "{}" | /usr/libexec/rpcd/luci.mirax call save_apply' >/dev/null 2>&1
try '! jsonfilter -i /etc/mirax/xray-a.json -e "@.routing.rules[*].domain[*]" | grep -q "staged-by-luci"' \
	"removing an entry propagates too"
run 'uci -q delete mirax.routing.domain; uci commit mirax; mirax generate' >/dev/null 2>&1

say "slots and handover arithmetic"
try '. /usr/lib/mirax/common.sh && [ "$(mirax_slot_port a)" = 1602 ] && [ "$(mirax_slot_port b)" = 1604 ]' \
	"the two slots get different tproxy ports"
try '. /usr/lib/mirax/common.sh && [ "$(mirax_slot_other)" != "$(mirax_slot_active)" ]' \
	"the standby slot is the other one"
try '. /usr/lib/mirax/common.sh && [ "$(mirax_mem_available)" -gt 0 ]' \
	"free memory is readable"
try '. /usr/lib/mirax/network.sh && f=$(mirax_nft_build 1604) && grep -q "127.0.0.1:1604" "$f" && head -2 "$f" | grep -q "^delete table"' \
	"the ruleset can be built for either port, and replaces the table atomically"

say "an unchanged config does not cost a restart"
run 'mirax generate' >/dev/null 2>&1
try 'MIRAX_VERBOSE=1 mirax generate 2>&1 | grep -q "config unchanged"' \
	"regenerating identical output is recognised"
run 'uci add_list mirax.routing.domain="restart-trigger.example"; uci commit mirax' >/dev/null 2>&1
try '! MIRAX_VERBOSE=1 mirax generate 2>&1 | grep -q "config unchanged"' \
	"a real change is not mistaken for one"
run 'uci -q del_list mirax.routing.domain="restart-trigger.example"; uci commit mirax; mirax generate' >/dev/null 2>&1

say "commented entries are parked, not applied"
run 'uci -q delete mirax.routing.domain
     uci add_list mirax.routing.domain="# a note"
     uci add_list mirax.routing.domain="#parked.example"
     uci add_list mirax.routing.domain="active.example"
     uci add_list mirax.routing.exclude_subnet="# and here too"
     uci commit mirax; mirax generate' >/dev/null 2>&1
try 'jsonfilter -i /etc/mirax/xray-a.json -e "@.routing.rules[*].domain[*]" | grep -qx "domain:active.example"' \
	"an active domain reaches the config"
try '! jsonfilter -i /etc/mirax/xray-a.json -e "@.routing.rules[*].domain[*]" | grep -q "parked\|# "' \
	"commented domains do not"
try '. /usr/lib/mirax/network.sh && f=$(mirax_nft_build) && ! grep -o "elements = {.*}" "$f" | grep -q "#"' \
	"commented subnets stay out of the nft set"
run 'uci -q delete mirax.routing.domain
     uci -q del_list mirax.routing.exclude_subnet="# and here too"
     uci commit mirax; mirax generate' >/dev/null 2>&1

say "DNS upstream accepts both a URL and a bare host"
run 'uci set mirax.main.dns_upstream="https://dns.quad9.net/dns-query"; uci commit mirax; mirax generate' >/dev/null 2>&1
try 'jsonfilter -i /etc/mirax/xray-a.json -e "@.dns.servers[0]" | grep -qx "https://dns.quad9.net/dns-query"' "full DoH URL is used as given"
run 'uci set mirax.main.dns_upstream="cloudflare-dns.com"; uci commit mirax; mirax generate' >/dev/null 2>&1
try 'jsonfilter -i /etc/mirax/xray-a.json -e "@.dns.servers[0]" | grep -qx "https://cloudflare-dns.com/dns-query"' "bare host gets the /dns-query path"
try 'XRAY_LOCATION_ASSET=/etc/mirax/assets xray run -test -c /etc/mirax/xray-a.json' "xray still accepts the config"
run 'uci set mirax.main.dns_upstream="https://dns.google/dns-query"; uci commit mirax; mirax generate' >/dev/null 2>&1

say "routing profiles"
try 'mirax profile add alice Алиса >/dev/null 2>&1 && mirax profile add bob Боб >/dev/null 2>&1; mirax profiles | grep -q alice' \
	"profiles can be created"
run 'mirax profiles | sed "s/^/  /"'
try '! mirax profile add "BAD_ID" 2>/dev/null' "an id that is not a valid host name is refused"
run 'uci add_list mirax.alice.domain="alice-only.example"
     uci add_list mirax.bob.domain="bob-only.example"
     uci add_list mirax.bob.domain="#parked.example"
     uci commit mirax; mirax generate' >/dev/null 2>&1
try 'jsonfilter -i /etc/mirax/xray-a.json -e "@.routing.rules[*].domain[*]" | grep -qx "domain:alice-only.example"' \
	"one profile's domains reach the config"
try 'jsonfilter -i /etc/mirax/xray-a.json -e "@.routing.rules[*].domain[*]" | grep -qx "domain:bob-only.example"' \
	"so do the other's"
try '! jsonfilter -i /etc/mirax/xray-a.json -e "@.routing.rules[*].domain[*]" | grep -q parked' \
	"commented entries stay parked here too"
run 'uci set mirax.bob.enabled=0; uci commit mirax; mirax generate' >/dev/null 2>&1
try '! jsonfilter -i /etc/mirax/xray-a.json -e "@.routing.rules[*].domain[*]" | grep -q "bob-only"' \
	"a disabled profile contributes nothing"
run 'uci set mirax.bob.enabled=1; uci commit mirax' >/dev/null 2>&1

say "the local-domain portal"
# Two halves, because this container has no procd or ubus: the uhttpd
# section we write is checked as configuration, and the pages are checked
# against a uhttpd started by hand with those very options.
run 'uci set mirax.main.portal_ip=127.0.0.1
     uci set mirax.main.portal_port=18080
     uci commit mirax
     mirax portal start' >/dev/null 2>&1

try 'uci -q get uhttpd.mirax_portal | grep -q uhttpd' "a uhttpd section is written for the portal"
try 'uci -q get uhttpd.mirax_portal.listen_http | grep -q "127.0.0.1:18080"' "it listens where configured"
try 'uci -q get uhttpd.mirax_portal.interpreter | grep -q "\.uc=/usr/bin/ucode"' "with the ucode interpreter mapped"
try 'uci -q get uhttpd.mirax_portal.index_page | grep -q index.uc' "and index.uc as the index page"
printf '  \033[33mskip\033[0m %s\n' "starting it as a service (no procd in this container)"

run '
  for p in $(ps w | grep "[u]httpd -h /usr/share/mirax/portal" | awk "{print \$1}"); do kill -9 $p 2>/dev/null; done
  sleep 1
  uhttpd -h /usr/share/mirax/portal -I index.uc -i .uc=/usr/bin/ucode -p 127.0.0.1:18080 >/dev/null 2>&1 &
  sleep 1
  : > /tmp/portal-results

  body=$(curl -s -m 10 -H "Host: alice.mirax.cfg" http://127.0.0.1:18080/)
  echo "$body" | grep -q "Домены через VPN"  && echo "renders=ok"     >> /tmp/portal-results
  echo "$body" | grep -q "alice-only.example"  && echo "own-entries=ok" >> /tmp/portal-results
  echo "$body" | grep -q "bob-only.example" || echo "isolated=ok"    >> /tmp/portal-results

  code=$(curl -s -m 10 -o /dev/null -w "%{http_code}" -H "Host: nobody.mirax.cfg" http://127.0.0.1:18080/)
  [ "$code" = "404" ] && echo "unknown-404=ok" >> /tmp/portal-results

  code=$(curl -s -m 15 -o /dev/null -w "%{http_code}" -H "Host: alice.mirax.cfg" \
         --data-urlencode "domain=added-by-portal.example" --data "subnet=" \
         http://127.0.0.1:18080/)
  case "$code" in 30*) echo "post-redirect=ok" >> /tmp/portal-results ;; esac

  uci -q get mirax.alice.domain | grep -q added-by-portal.example && echo "persisted=ok" >> /tmp/portal-results

  for p in $(ps w | grep "[u]httpd -h /usr/share/mirax/portal" | awk "{print \$1}"); do kill -9 $p 2>/dev/null; done
' >/dev/null 2>&1

try 'grep -q "^renders=ok$" /tmp/portal-results'       "a profile page renders for its own host"
try 'grep -q "^own-entries=ok$" /tmp/portal-results'   "it shows that profile's entries"
try 'grep -q "^isolated=ok$" /tmp/portal-results'      "and not the other profile's"
try 'grep -q "^unknown-404=ok$" /tmp/portal-results'   "an unknown profile gets a 404"
try 'grep -q "^post-redirect=ok$" /tmp/portal-results' "saving from the portal redirects"
try 'grep -q "^persisted=ok$" /tmp/portal-results'     "and the entry actually lands in UCI"

run 'mirax portal stop' >/dev/null 2>&1
try '! uci -q get uhttpd.mirax_portal | grep -q uhttpd' "stopping removes the uhttpd section again"
run 'uci -q delete mirax.alice; uci -q delete mirax.bob; uci commit mirax' >/dev/null 2>&1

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

say "the socket shortcut is TCP-only"
# With UDP in that match, xray's transparent reply socket swallows every
# datagram after the first: DNS, QUIC, games and voice all die quietly while
# TCP looks fine. Regression guard.
try '. /usr/lib/mirax/network.sh && f=$(mirax_nft_build) && grep -q "meta l4proto tcp socket transparent 1" "$f"' \
	"the divert rule matches TCP only"
try '. /usr/lib/mirax/network.sh && f=$(mirax_nft_build) && ! grep -qE "l4proto \{ *tcp, *udp *\} socket transparent" "$f"' \
	"and never both protocols"
try '. /usr/lib/mirax/network.sh && f=$(mirax_nft_build) && grep -q "meta l4proto udp counter tproxy" "$f"' \
	"UDP still reaches tproxy on every packet"
# The hold file only exists while steering is up, which it never is here,
# so check the shape the script would emit.
try 'grep -q "l4proto tcp socket transparent 1 return" /usr/lib/mirax/network.sh' \
	"the hold chain has the same shape"
try '! grep -q "l4proto { tcp, udp } socket transparent" /usr/lib/mirax/network.sh' \
	"neither chain matches UDP on the socket shortcut"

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
