#!/usr/bin/env bash
# End-to-end test: the package on a real OpenWrt userland (procd, ubus, rpcd,
# LuCI, dnsmasq), a LAN client whose traffic is actually steered, and a VLESS
# server for it to go through. Needs Docker, no provider and no internet.
#
#   ./scripts/container-test.sh          run everything, about three minutes
#                                        zapret goes on four routers beside it,
#                                        replacing Xray on two more
#   ONLY=traffic|versions|safety|moving|replace|return ./scripts/container-test.sh
#                                        one of those six alone; ONLY=vpn: none
#   KEEP=1 ./scripts/container-test.sh   leave the containers up afterwards
#                                        (./scripts/ct 'mirax status')
set -uo pipefail
cd "$(dirname "$0")/.."

BASE=owrt-mirax:base
R=mirax-test${ONLY:+-$ONLY}
WORK="$(mktemp -d)"
fail=0

cleanup() {
	rm -rf "$WORK"
	[ -n "${KEEP:-}" ] && return
	docker rm -f $R $R-cli $R-wan >/dev/null 2>&1
	docker network rm $R-lan $R-wan >/dev/null 2>&1
}
trap cleanup EXIT

say()  { printf '\n\033[1m== %s\033[0m\n' "$*"; }
ok()   { printf '  \033[32mok\033[0m   %s\n' "$1"; }
bad()  { printf '  \033[31mFAIL\033[0m %s\n' "$1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | tail -8 | sed 's/^/       /'; fail=$((fail + 1)); }

run()  { timeout 60 docker exec -i $R sh -c ". /tmp/lib.sh; $1" 2>&1; }
try()  { local out; if out="$(run "$1")"; then ok "$2"; else bad "$2" "$out"; fi; }
# What a device on the LAN gets for an address: the HTTP code, 000 for nothing.
lan()  { timeout 8 docker exec $R-cli curl -s -m 5 -o /dev/null -w '%{http_code}' "http://$1/"; }
sees() { local got; got="$(lan "$1")"; [ "$got" = "$2" ] && ok "$3" || bad "$3" "got $got, expected $2"; }
served() { docker exec $R-wan grep -c accepted /tmp/access.log; }

# ---- setting up ----------------------------------------------------------------

if ! docker info >/dev/null 2>&1; then
	echo "==> starting dockerd"
	setsid dockerd --iptables=false --ip6tables=false >/var/log/dockerd.log 2>&1 </dev/null &
	for _ in $(seq 1 30); do docker info >/dev/null 2>&1 && break; sleep 1; done
fi
docker info >/dev/null 2>&1 || { echo "dockerd will not start; see /var/log/dockerd.log" >&2; exit 1; }
docker image inspect $BASE >/dev/null 2>&1 || {
	echo "no image $BASE: openwrt/rootfs:x86-64-24.10.6 with luci, curl, jsonfilter, ucode-mod-uci, kmod-nft-tproxy" >&2
	exit 1
}

# Xray >= 26, from wherever there is one.
if [ -x "${XRAY:-}" ]; then
	cp "$XRAY" "$WORK/xray"
elif ! docker run --rm --entrypoint sh $BASE -c 'xray version | grep -q "Xray 2[6-9]"' 2>/dev/null \
     && ! docker cp owrt:/usr/bin/xray "$WORK/xray" >/dev/null 2>&1; then
	echo "==> downloading xray"
	curl -fsSL -o "$WORK/x.zip" https://github.com/XTLS/Xray-core/releases/latest/download/Xray-linux-64.zip \
		&& python3 -I -c 'import sys,zipfile; zipfile.ZipFile(sys.argv[1]).extract("xray", sys.argv[2])' "$WORK/x.zip" "$WORK" \
		&& chmod +x "$WORK/xray" || { echo "no xray to test with; pass XRAY=/path/to/xray" >&2; exit 1; }
fi

# zapret2, a real release: the test makes its own release pages out of it.
Z2=v1.0.9
Z2FILE="${XDG_CACHE_HOME:-$HOME/.cache}/mirax-test/zapret2-$Z2-openwrt-embedded.tar.gz"
Z2SUM=7a4e11eba9ba0927581db591b5055e56bbca8376f43e7bd2b6a9fa696b753be0
[ -s "$Z2FILE" ] || {
	echo "==> downloading zapret2"
	mkdir -p "$(dirname "$Z2FILE")"
	curl -fsSL -o "$Z2FILE" "https://github.com/bol-van/zapret2/releases/download/$Z2/${Z2FILE##*/}" || { rm -f "$Z2FILE"; echo "no zapret2 to test with" >&2; exit 1; }
}
case "$(sha256sum "$Z2FILE")" in $Z2SUM*) ;; *) echo "$Z2FILE is not what it should be" >&2; exit 1 ;; esac

echo "==> starting the router, a LAN client and the outside world"
docker rm -f $R $R-cli $R-wan >/dev/null 2>&1
docker network create --internal $R-lan >/dev/null 2>&1
docker network create --internal $R-wan >/dev/null 2>&1
docker create --name $R --network $R-lan --cap-add NET_ADMIN --sysctl net.ipv4.ip_forward=1 $BASE /sbin/init >/dev/null
docker network connect $R-wan $R
docker cp -q package/mirax/root/. $R:/
docker run -d --name $R-cli --network $R-lan --cap-add NET_ADMIN $BASE tail -f /dev/null >/dev/null
docker run -d --name $R-wan --network $R-wan --cap-add NET_ADMIN $BASE tail -f /dev/null >/dev/null
[ -f "$WORK/xray" ] && for c in $R $R-wan; do docker cp -q "$WORK/xray" $c:/usr/bin/xray; done

cat > "$WORK/lib.sh" <<'X'
export MIRAX_VERBOSE=1
G=/usr/share/mirax/gen-config.uc
rpc() { curl -s -m 30 http://192.168.1.1/ubus -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"call\",\"params\":[\"$1\",\"$2\",\"$3\",$4]}"; }
login() { SID="$(rpc 00000000000000000000000000000000 session login '{"username":"root","password":""}' | jsonfilter -e '@.result[1].ubus_rpc_session')"; }
# Run an action the way the panel does and wait for its outcome.
job() {
	rpc "$SID" luci.mirax run "$1" | grep -q '"success":true' || return 2
	local i=0 out
	while [ $i -lt 40 ]; do
		out="$(rpc "$SID" luci.mirax job '{}')"
		case "$out" in *'"running":true'*) ;; *'"success":true'*) return 0 ;; *) echo "$out"; return 1 ;; esac
		sleep 1; i=$((i + 1))
	done
	return 3
}
page() { local h="$1"; shift; curl -s -m 8 -o /tmp/page -w '%{http_code}' -H "Host: $h.mirax.cfg" "$@" http://192.168.1.2/; }
engine() { cat "/var/run/mirax-xray-$(cat /var/run/mirax/slot 2>/dev/null || echo a).pid"; }
config() { echo "/etc/mirax/xray-$(cat /var/run/mirax/slot 2>/dev/null || echo a).json"; }
watchdog() { ps w | awk '/\/usr\/bin\/mirax [w]atch/ { print $1 }'; }
engines() { ps w | grep -c '[x]ray run -c /etc/mirax/'; }
X
docker cp -q "$WORK/lib.sh" $R:/tmp/lib.sh
docker cp -q scripts/test/router.sh $R:/tmp/router.sh
docker cp -q scripts/test/wan.sh $R-wan:/tmp/wan.sh
docker start $R >/dev/null
docker exec $R-wan sh /tmp/wan.sh
# A real, if small, geosite.dat (two lists, a domain each) and a fake one.
python3 -I - "$WORK/geosite.dat" <<'X'
import sys
f = lambda n, b: bytes([n << 3 | 2, len(b)]) + b
one = lambda name, site: f(1, f(1, name) + f(2, bytes([8, 2]) + f(2, site)))
open(sys.argv[1], "wb").write(one(b"TELEGRAM", b"listed.example") + one(b"GOOGLE-AI", b"ai.example"))
X
docker exec $R-wan mkdir -p /tmp/web/lists /tmp/web/junk
docker cp -q "$WORK/geosite.dat" $R-wan:/tmp/web/lists/geosite.dat
docker exec $R-wan sh -c 'echo "<html>blocked</html>" > /tmp/web/junk/geosite.dat; echo "vless://x" > /tmp/web/broken; echo "vless://00000000-0000-4000-8000-000000000000@10.99.0.1:443?security=reality&pbk=nonsense#Refused" > /tmp/web/rejected'
mkdir -p "$WORK/web" "$WORK/old/opt/zapret2"
python3 -I scripts/test/zapret-releases.py "$Z2FILE" "$WORK/web" "$WORK/old/opt/zapret2"
python3 -I scripts/test/xray-releases.py "$WORK/web"
docker cp -q "$WORK/web/." $R-wan:/tmp/web/
docker exec $R-cli sh -c 'ip addr flush dev eth0; ip addr add 192.168.1.50/24 dev eth0
	ip route add default via 192.168.1.1; echo nameserver 192.168.1.1 > /etc/resolv.conf'
for _ in $(seq 1 20); do docker exec $R ubus list luci.mirax >/dev/null 2>&1 && break; sleep 1; done
sleep 1
docker exec $R sh /tmp/router.sh "$(docker inspect -f "{{(index .NetworkSettings.Networks \"$R-lan\").MacAddress}}" $R)" >/dev/null 2>&1

finish() {
	printf '\n'
	if [ "$fail" -eq 0 ]; then
		printf '\033[32mall checks passed\033[0m\n'
	else
		printf '\033[31m%d check(s) failed\033[0m\n' "$fail"
	fi
	exit "$fail"
}

# These parts do not depend on the rest or on each other: each gets
# a router of its own whose VPN is simply up, and they run at the same time.
case "${ONLY:-}" in
	traffic|versions|safety|moving|replace|return)
		run 'mirax sub import Main http://10.99.0.101/good; uci add_list mirax.routing.community=telegram; uci commit mirax; mkdir -p /etc/mirax/assets; curl -s -o /etc/mirax/assets/geosite.dat http://10.99.0.101/lists/geosite.dat; mirax enable' >/dev/null
		case "$ONLY" in
			replace|return) . scripts/test/xray-checks.sh; "xray_$ONLY" ;;
			*)              . scripts/test/zapret-checks.sh; "zapret_$ONLY" ;;
		esac
		finish ;;
	'')
		for part in traffic versions safety moving replace return; do
			ONLY=$part bash scripts/container-test.sh > "$WORK/$part.log" 2>&1 &
			parts="${parts:-} $part:$!"
		done ;;
esac

# ---- the code by itself ----------------------------------------------------------

say "sources"
try 'for f in /usr/bin/mirax /usr/lib/mirax/*.sh /etc/init.d/mirax /etc/init.d/mirax-zapret /etc/hotplug.d/iface/9*; do sh -n $f || exit 1; done' "shell scripts parse"
try 'for f in /usr/share/mirax/*.uc /usr/share/mirax/portal/index.uc /usr/libexec/rpcd/luci.mirax; do ucode -c -o /dev/null $f || exit 1; done' "ucode compiles"
try 'f=/tmp/network.sh.orig; grep -q "l4proto tcp socket transparent 1 meta mark" $f && grep -q "l4proto tcp socket transparent 1 return" $f && ! grep -q "udp } socket transparent" $f' \
	"the socket shortcut matches TCP only"

say "share links and list entries"
cat > "$WORK/unit.uc" <<'X'
import * as m from 'mirax';
let bad = 0;
function is(got, want, what) { if (sprintf('%J', got) != sprintf('%J', want)) { printf('%s: got %J, want %J\n', what, got, want); bad++; } }
let n = m.parse_uri('vless://id@h.example:443/?type=ws&path=%2Fa+b&host=x.example#A+B%20c');
is(n.tag, 'A+B c', 'plus in a name'); is(n.params.path, '/a+b', 'plus in a path');
is(m.to_outbound(n, 'x').streamSettings.wsSettings, { path: '/a+b', host: 'x.example' }, 'ws');
n = m.parse_uri('vless://id@[2001:db8::1]:443?type=xhttp&path=/p&mode=stream-up#v6');
is(n.server, '2001:db8::1', 'v6 host');
is(m.to_outbound(n, 'x').streamSettings.xhttpSettings, { path: '/p', host: '', mode: 'stream-up' }, 'xhttp');
is(m.parse_uri('vless://id@h:99999#x'), null, 'port range');
for (let p in [ [ 'https://Example.com/a?b', 'example.com' ], [ '*.a.b', 'a.b' ], [ 'a.b:8080', 'a.b' ],
                [ 'foo bar', null ], [ '1.2.3.4', null ], [ '-a.b', null ] ])
	is(m.clean_domain(p[0]), p[1], p[0]);
for (let p in [ [ '1.2.3.4', '1.2.3.4' ], [ '1.2.3.0/24', '1.2.3.0/24' ], [ '1.2.3.0/33', null ], [ '300.1.1.1', null ], [ 'fd00::/8', null ] ])
	is(m.clean_subnet(p[0]), p[1], p[0]);
is(m.active_entries([ '# x', 'a.b # note', '#c.d', ' e.f ' ]), [ 'a.b', 'e.f' ], 'comments');
exit(bad);
X
docker cp -q "$WORK/unit.uc" $R:/tmp/unit.uc
try 'ucode /tmp/unit.uc' "parsed the way people and providers write them"

# ---- the way a person uses it ----------------------------------------------------

say "first start from the panel"
try 'login; job "{\"action\":\"sub_import\",\"args\":[\"Main\",\"http://10.99.0.101/good\"]}"' "a subscription imports (base64 without padding)"
try '[ "$(uci get mirax.main)" = main ] && [ "$(uci get mirax.main_2)" = subscription ]' "one called Main does not take over the settings"
try 'login; ! job "{\"action\":\"sub_import\",\"args\":[\"Bad\",\"http://10.99.0.101/refused\"]}" && ! uci -q get mirax.bad && grep -q "Limit of devices" /tmp/mirax/job.log' \
	"a provider's refusal is reported and leaves nothing behind"
try 'login; job "{\"action\":\"enable\",\"args\":[]}"' "the power button turns it on"
try '. /usr/lib/mirax/network.sh; mirax_steering_complete' "rules, route and DNS are all in place"
before="$(served)"
sees site.example 200 "a site outside the lists opens"
sees 203.0.113.9  200 "a listed address opens"
[ "$(served)" -eq $((before + 1)) ] && ok "and only the listed one went through the tunnel" || bad "wrong traffic in the tunnel" "$before -> $(served)"
try 'tr "\0" "\n" < /proc/$(engine)/environ | grep -q "^GOMEMLIMIT="' "the engine runs with a memory limit"
try '! grep -q accepted /tmp/mirax/xray-*.log' "and does not log every connection"

say "saving a form"
try 'login; rpc $SID uci set "{\"config\":\"mirax\",\"section\":\"routing\",\"values\":{\"domain\":[\"https://Saved.example/x\",\"junk entry\"],\"subnet\":[\"203.0.113.0/24\",\"abc\"]}}" >/dev/null
	rpc $SID uci commit "{\"config\":\"mirax\"}" >/dev/null; job "{\"action\":\"apply\",\"args\":[]}" &&
	grep -q Saved.example /etc/config/mirax && grep -q "domain:saved.example" $(config)' "an edit made in the panel reaches the running config"
try '! grep -qE "junk|abc" $(config)' "a typo is skipped instead of breaking everything"
grep -q "callCommit('mirax')" package/mirax/root/www/luci-static/resources/mirax/actions.js && ok "the page commits in its own session" || bad "the page does not commit"
try 'a=$(engine); mirax apply; [ "$a" = "$(engine)" ]' "an apply that changes nothing leaves the engine alone"
try 'a=$(engine); echo new-list > /etc/mirax/assets/geosite.dat; mirax apply >/dev/null; rm /etc/mirax/assets/geosite.dat; [ "$a" != "$(engine)" ]' "new lists do restart it"
try 'login; id=main_2; uci set mirax.$id.url=http://10.99.0.101/broken; uci commit mirax; ! mirax update; [ "$(mirax nodes | wc -l)" = 3 ]; r=$?; uci set mirax.$id.url=http://10.99.0.101/good; uci commit mirax; exit $r' \
	"a broken answer from the provider does not replace the nodes"

say "ready-made lists"
run 'uci add_list mirax.routing.community=telegram; uci commit mirax; sed -i "s|\"base_url\": *\"[^\"]*\"|\"base_url\": \"http://10.99.0.101/junk\"|" /usr/share/mirax/catalog.json' >/dev/null
try 'mirax rulesets; [ ! -s /etc/mirax/assets/geosite.dat ] && mirax apply' "a block page instead of the lists is not stored"
run 'sed -i "s|/junk|/lists|" /usr/share/mirax/catalog.json' >/dev/null
try 'mirax rulesets && [ -s /etc/mirax/assets/geosite.dat ] && grep -q geosite:telegram $(config)' "the lists are downloaded and used"
before="$(served)"; sees listed.example 200 "a site from a list opens"
[ "$(served)" -gt "$before" ] && ok "through the tunnel" || bad "but not through the tunnel"

say "nodes"
try 'mirax ping-all; mirax pings | grep -A1 "Node+One" | grep -q "ms\": [0-9]" && mirax pings | grep -A1 Dead | grep -q null' "all nodes are measured through one tunnel"
try 'mirax switch "Node+One" && grep -q "10.99.0.1\"" $(config)' "a node with a plus in its name can be chosen"
try '! mirax switch nope && [ "$(uci get mirax.main.active_node)" = "Node+One" ]' "an unknown one is refused"
sees 203.0.113.9 200 "traffic flows after the switch"

# ---- the way it breaks -----------------------------------------------------------

say "the engine dies"
# Past the drain of the last switch, or the old engine would answer for it.
# The watchdog holds still for a moment, or it may be quicker than we can look.
run 'sleep 4; kill -STOP $(watchdog); kill -9 $(engine)' >/dev/null
out="$(lan site.example)"
run 'kill -CONT $(watchdog)' >/dev/null
[ "$out" = 000 ] && ok "everything stops, names included (this is the outage)" || bad "the outage did not happen, the rest proves nothing"
for i in 1 2 3 4 5 6 7 8 9 10 11 12; do [ "$(lan site.example)" = 200 ] && break; sleep 1; done
sees site.example 200 "the LAN is back without anybody's help"
sees 203.0.113.9  200 "and so is the tunnel"
try 'mirax status | grep -q "restarts: *1 since"' "the restart is counted"

try 'mv /usr/bin/xray /usr/bin/xray.off; kill -9 $(engine); sleep 12; ! nft list table inet mirax' "with no way to start it the LAN goes direct"
try 'mv /usr/bin/xray.off /usr/bin/xray; mirax apply; sleep 4; kill -9 $(engine); sleep 9; [ "$(engines)" = 1 ]' "and earlier failures do not delay the next rescue"
try '/etc/init.d/mirax stop; mirax start; /etc/init.d/mirax running' "starting by hand brings the watchdog along"

say "a config that does not start"
try 'uci set mirax.main.dns_listen=192.0.2.77; uci commit mirax; ! mirax apply' "is reported as a failure (handover)"
sees site.example 200 "with the previous one still serving"
try 'uci set mirax.main.handover=0; uci commit mirax; ! mirax apply' "is reported as a failure (in place)"
sees site.example 200 "with the previous one back"
run 'uci set mirax.main.dns_listen=127.0.0.42; uci set mirax.main.handover=1; uci commit mirax; mirax apply' >/dev/null

say "a reboot with such a config"
try '/etc/init.d/mirax stop; uci set mirax.main.dns_listen=192.0.2.77; uci commit mirax; rm -rf /var/run/mirax; /etc/init.d/mirax start; sleep 8; [ "$(engines)" = 1 ] && nft list table inet mirax' \
	"still comes up, on the previous config"
sees site.example 200 "and names resolve"
try 'uci set mirax.main.tproxy_port=1700; uci commit mirax; ! mirax apply' "another port on top of it is refused as well"
sleep 6
sees site.example 200 "without losing what works"
sees 203.0.113.9  200 "the tunnel included"
try 'uci set mirax.main.dns_listen=127.0.0.42; uci commit mirax; mirax apply && nft list table inet mirax | grep -q ":170[02] "' "with the mistake gone, the new port is used"
sees 203.0.113.9 200 "and carries traffic"
run 'uci set mirax.main.tproxy_port=1602; uci commit mirax; mirax apply' >/dev/null

say "an engine that keeps dying"
run 'rm -f /var/run/mirax/restarts; mv /usr/bin/xray /usr/bin/xray.real
cat > /usr/bin/xray <<"X"
#!/bin/sh
[ "$2" = -c ] || exec /usr/bin/xray.real "$@"
/usr/bin/xray.real "$@" & p=$!
sleep 5; kill -9 $p; exit 1
X
chmod +x /usr/bin/xray; kill -9 $(engine)' >/dev/null
for i in $(seq 1 50); do run 'nft list table inet mirax' >/dev/null || break; sleep 2; done
try '! nft list table inet mirax && logread | grep -q "times in five minutes"' "is given a rest, with the LAN going direct"
try 'mv /usr/bin/xray.real /usr/bin/xray; rm -f /var/run/mirax/restarts; mirax apply' "and is back once it is repaired"

say "several things at once"
try 'mirax switch "Node+One" & sleep 1; mirax switch "🇸🇪 Sweden"; wait $!; sleep 4; [ "$(engines)" = 1 ] && grep -q "10.99.0.2\"" $(config)' "two switches in a row end with one engine on the last choice"
try 'mirax apply & sleep 1; mirax stop; wait $!; sleep 6; [ "$(engines)" = 0 ] && ! nft list table inet mirax' "stop wins over an apply in progress"
try 'mirax apply; sleep 6; [ "$(engines)" = 0 ]' "and a later save does not turn it back on"
try 'mirax start && [ "$(engines)" = 1 ]' "until it is started again"
# Both queue behind something slow; the last one has to win whoever gets in first.
race() { run "for t in 1 2 3; do flock /var/lock/mirax.lock sleep 3 & sleep 0; (sleep 1; mirax $1) & (sleep 2; mirax $2) & sleep 1; wait \$!; sleep 6; $3 || exit 1; done"; }
if race enable disable '[ "$(engines)" = 0 ] && ! nft list table inet mirax' >/dev/null; then ok "enable, then disable: off"; else bad "enable, then disable: not off"; fi
if race disable enable '[ "$(engines)" = 1 ] && nft list table inet mirax' >/dev/null; then ok "disable, then enable: on"; else bad "disable, then enable: not on"; fi
if race start stop '[ "$(engines)" = 0 ] && ! nft list table inet mirax' >/dev/null; then ok "start, then stop: stopped"; else bad "start, then stop: not stopped"; fi
run 'mirax start' >/dev/null

say "housekeeping"
try '. /usr/lib/mirax/rulesets.sh; mirax_bootstrap_start; p=$(cat $BOOTSTRAP_PIDFILE); exec 8>&-; mirax_bootstrap_reap; sleep 1; ! grep -q bootstrap /proc/$p/cmdline' "an abandoned test tunnel is removed"
run 'rm -f /etc/mirax/assets/geosite.dat /tmp/mirax/geosite.dat /tmp/mirax/geosite.tried' >/dev/null
for i in $(seq 1 40); do run '[ -s /etc/mirax/assets/geosite.dat ]' >/dev/null && break; sleep 2; done
try '[ -s /etc/mirax/assets/geosite.dat ]' "missing lists are fetched without being asked"
sleep 4

say "the ready-made lists"
run 'cp /etc/config/mirax /tmp/lists.keep; uci add_list mirax.routing.community=telegram; uci add_list mirax.routing.community=google_ai; uci add_list mirax.routing.community=roblox; uci commit mirax' >/dev/null
try 'mirax apply && grep -q "geosite:google-ai" $(config) && grep -q "geosite:telegram" $(config)' "a list whose name is spelled differently in the file works"
try '! grep -q roblox $(config) && logread | grep -q "\"roblox\" is not in geosite.dat"' "one the file does not have is skipped, not fatal"
try 'login; rpc "$SID" luci.mirax lists "{}" | grep -q "\"google_ai\": *\[ *\"ai.example\""' "the panel can show what is inside"
where() { run "login; rpc \"\$SID\" luci.mirax where '{\"site\":\"$1\"}'"; }
expect() { local out; out="$(where "$1")"; case "$out" in *$2*) ok "$3" ;; *) bad "$3" "$out" ;; esac; }
expect https://www.ai.example/x '"kind":"list","name":"google_ai","entry":"ai.example"' "and tells which list a site is in"
expect 203.0.113.7 '"to":"vpn","kind":"subnet"' "an address is found by its subnet"
expect 192.168.5.5 '"to":"direct","kind":"exclude"' "exceptions come first"
expect nowhere.example '"hits":[]' "a site nothing mentions goes directly"
try 'login; rpc "$SID" luci.mirax where "{\"site\":\"x\u0027;touch /tmp/pwned;\u0027\"}" | grep -q "\"error\"" && [ ! -e /tmp/pwned ]' "nonsense is turned away and not run"
run 'cp /tmp/lists.keep /etc/config/mirax; mirax apply' >/dev/null

say "the network restarts"
run 'ip rule del pref 1602; ip addr del 192.168.1.2/24 dev br-lan; ACTION=ifup INTERFACE=lan sh /etc/hotplug.d/iface/95-mirax; sleep 5' >/dev/null
try '. /usr/lib/mirax/network.sh; mirax_steering_complete' "the route comes back"
try 'ip addr show br-lan | grep -q 192.168.1.2/' "and the address of the personal pages"

try '/etc/init.d/mirax stop; rm -f /var/run/mirax/stopped; ACTION=ifup INTERFACE=lan sh /etc/hotplug.d/iface/95-mirax; sleep 4; r=$(engines); /etc/init.d/mirax start; sleep 6; [ "$r" = 0 ] && [ "$(engines)" = 1 ]' \
	"but does not start a stopped service"

say "personal pages"
try 'mirax profile add my-pc "Аня" && [ "$(page my-pc)" = 200 ] && grep -q "<h1>Аня" /tmp/page' "a name with a dash gets its page"
try '[ "$(page my-pc -H "Origin: http://my-pc.mirax.cfg" --data-urlencode "domain=mine.example" -d subnet=)" = 303 ]; sleep 6; grep -q "domain:mine.example" $(config)' "saving it reaches the config"
try '[ "$(page my-pc -d "domain=not a site&subnet=")" = 422 ]' "nonsense is sent back"
try '[ "$(page my-pc -H "Origin: http://evil.example" -d "domain=evil.example&subnet=")" = 403 ]' "another site cannot post here"
try '[ "$(page my-pc -d x=1)" = 400 ] && uci get mirax.my_pc.domain | grep -q mine.example' "an incomplete request does not wipe the list"
try '[ "$(page my-pc -d "domain=mine.example&subnet=203.000.113.0/24")" = 422 ]' "an address Xray would choke on is sent back too"
try 'mirax profile add bob >/dev/null; for i in 1 2 3 4 5 6; do page my-pc -d "domain=a$i.example&subnet=" >/dev/null & p=$!; page bob -d "domain=b$i.example&subnet=" >/dev/null; wait $p; [ "$(uci get mirax.my_pc.domain) $(uci get mirax.bob.domain)" = "a$i.example b$i.example" ] || exit 1; done' \
	"two people saving at once both keep their changes"
try 'for i in 1 2 3 4 5 6; do page bob -d "domain=c$i.example&subnet=" >/dev/null & p=$!; mirax sub add "Extra$i" http://x.example/ >/dev/null; wait $p; [ "$(uci get mirax.bob.domain)" = c$i.example ] && [ "$(uci get mirax.extra$i)" = subscription ] || exit 1; mirax sub del extra$i; done' \
	"and neither does a change in the panel get lost"
try '[ "$(page nobody)" = 404 ]' "an unknown name gets a 404"
timeout 8 docker exec $R-cli curl -s -m 5 http://my-pc.mirax.cfg/ | grep Аня >/dev/null && ok "the name resolves on the LAN" || bad "the name does not resolve on the LAN"

say "subscriptions"
try 'mirax sub add Rejected http://10.99.0.101/rejected >/dev/null; n="$(uci get mirax.main.active_node)"; ! mirax sub use rejected && [ "$(uci get mirax.main.active_sub)" = main_2 ] && [ "$(uci get mirax.main.active_node)" = "$n" ] && [ "$(mirax nodes | wc -l)" = 3 ] && mirax apply; r=$?; mirax sub del rejected; exit $r' \
	"one whose nodes Xray refuses does not replace the one in use"

say "off"
try 'login; job "{\"action\":\"sub_import\",\"args\":[\"Other\",\"http://10.99.0.101/other\"]}" && mirax sub use other && mirax sub del other && sleep 4 && [ "$(mirax subs | grep -c "^\*")" = 1 ] && [ "$(engines)" = 1 ]' \
	"deleting the subscription in use moves on to the next"
try 'login; job "{\"action\":\"disable\",\"args\":[]}"; sleep 4; [ "$(engines)" = 0 ] && ! nft list table inet mirax && [ "$(uci get mirax.main.enabled)" = 0 ]' "the power button turns it off for good"
try '/etc/init.d/mirax stop; uci get uhttpd.main.listen_http | grep -q "0.0.0.0:80" && ! ip addr show br-lan | grep -q 192.168.1.2/' "stopping the service gives LuCI its listener back"

for part in ${parts:-}; do
	wait "${part#*:}" || fail=$((fail + 1))
	sed '/^==>/d; /checks\{0,1\}\((s)\)\{0,1\} \(passed\|failed\)/d' "$WORK/${part%%:*}.log"
done
finish
