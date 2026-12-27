# Replacing Xray under a running VPN; sourced by container-test.sh. The
# versions are made by xray-releases.py, each with something else wrong.

xpage() { run "uci set mirax.main.xray_releases=http://10.99.0.101/xr$1; uci commit mirax" >/dev/null; }
# What has to hold after anything that went wrong: the version $1 in place and
# at work, one engine, nothing left over, both ways out open.
stays() {
	local out
	if out="$(run "[ \"\$(ver)\" = $1 ] || { ver; exit 1; }; [ ! -e /usr/bin/xray.old ] && [ ! -e /usr/bin/xray.new ] || { ls /usr/bin/xray*; exit 1; }
		sleep 3; [ \"\$(engines)\" = 1 ] || { ps w | grep xray; exit 1; }; . /usr/lib/mirax/network.sh; mirax_steering_complete")" \
		&& [ "$(lan site.example)$(lan 203.0.113.9)" = 200200 ]; then ok "$2"; else bad "$2" "$out"; fi
}
fails() { local out; if out="$(run "! mirax xray update ${3:-}")" && case "$out" in *"$1"*) true ;; *) false ;; esac; then ok "$2"; else bad "$2" "$out"; fi; }

run 'mkdir -p /usr/lib/xreal; cp /usr/bin/xray /usr/lib/xreal/xray
	echo "ver() { /usr/bin/xray version | sed -n \"1s/^Xray \\([0-9.]*\\).*/\\1/p\"; }" >> /tmp/lib.sh
	printf "Package: other\nVersion: 5\n\nPackage: openwrt-xray\nVersion: 1.2.3-1\nStatus: install user installed\n\nPackage: last\nVersion: 6\n" >> /usr/lib/opkg/status
	uci set mirax.main.xray_mirror=http://10.99.0.101/nothing; uci commit mirax' >/dev/null
was="$(run ver)"

xray_replace() {
say "xray: a new version"
xpage 1
try 'mirax xray look && [ "$(ver)" = '"$was"' ] && login && rpc $SID luci.mirax status "{}" | grep -q "\"latest\": *\"27.1.0\""' \
	"the nightly look tells the panel and installs nothing"
# Somebody on the LAN keeps opening sites, one of each kind, while it happens.
docker exec $R-cli sh -c 'rm -f /tmp/stop /tmp/lan; while [ ! -e /tmp/stop ]; do for h in site.example 203.0.113.9; do
	curl -s -m 5 -o /dev/null -w "%{http_code}\n" http://$h/ >> /tmp/lan; done; done' & asking=$!
try 'login; a=$(engine); job "{\"action\":\"xray_update\",\"args\":[]}" && [ "$(ver)" = 27.1.0 ] && [ "$(engine)" != "$a" ]' "is installed from the panel, past one without a package for this router"
docker exec $R-cli touch /tmp/stop; wait $asking
got="$(docker exec $R-cli sh -c 'echo $(grep -c 200 /tmp/lan) $(grep -vc 200 /tmp/lan)')"
[ "${got#* }" = 0 ] && [ "${got% *}" -gt 50 ] && ok "nobody on the LAN notices (${got% *} requests)" || bad "requests were lost" "good and bad: $got"
stays 27.1.0 "and it works"
try 'grep -A1 "Package: openwrt-xray" /usr/lib/opkg/status | grep -qx "Version: 27.1.0-1" && [ "$(grep -c "^Version: [56]$" /usr/lib/opkg/status)" = 2 ]' "opkg knows, and its other packages are left alone"
try 'login; rpc $SID luci.mirax status "{}" | tr -d " \n\t" | grep -q "\"xray\":{\"version\":\"27.1.0\",\"latest\":\"\",\"previous\":\"'"$was"'\"}"' "the panel shows it"
try 'a=$(engine); mirax xray update 2>&1 | grep -q "newest version" && [ "$(engine)" = "$a" ]' "asked again, nothing happens"

say "xray: a version that is no good"
xpage 2; fails "checksum" "a damaged download is not used"
xpage 8; fails "does not run on this router" "neither is one that does not run"
xpage 3; fails "does not take this config" "nor one that does not take the config"
xpage 4; fails "the present one does" "nor one that does not reach the node"
stays 27.1.0 "none of them touched what works"
try 'a=$(engine); uci set mirax.main.xray_releases=http://10.99.0.101/xr6; uci commit mirax; ! mirax xray update && [ "$(engine)" = "$a" ]' "one that does not start leaves the engine alone"
stays 27.1.0 "with the old file back"
xpage 5; fails "went back to Xray 27.1.0" "one that dies under traffic is taken back"
stays 27.1.0 "and the VPN works"
xpage 7; fails "names do not resolve" "one that breaks names is taken back"
stays 27.1.0 "and the VPN works again"
run 'uci set mirax.main.handover=0; uci commit mirax' >/dev/null
xpage 6; fails "went back to Xray 27.1.0" "the same without room for two engines"
stays 27.1.0 "ends well too"
run 'uci set mirax.main.handover=1; uci commit mirax' >/dev/null
try '! mirax xray install /usr/bin/xray && [ -x /usr/bin/xray ]' "the one in use is not eaten as its own update"
xpage 1
fails "too old" "a version from before REALITY is refused" 25.1.30
fails "not a version" "nonsense is refused" '"1;reboot"'
try '. /usr/lib/mirax/xray.sh; mirax_mem_available() { echo 30; }; out="$(xray_update 26.0.1 2>&1)"; [ $? = 1 ] && echo "$out" | grep -q "only 30MB" && [ "$(ver)" = 27.1.0 ]' "too little memory is said so"
try 'a=$(engine); . /usr/lib/mirax/xray.sh; mirax_slot_rss() { echo 75; }; n=/tmp/asked; rm -f $n; mirax_mem_available() { [ -e $n ] && echo 63 || echo 36; : > $n; }
	mirax_lock 5; _xray_room_in_memory && [ "$(engine)" != "$a" ]' "an engine that has grown is started over to make room"
stays 27.1.0 "and carries on"
try 'cp /usr/bin/xray /tmp/x; . /usr/lib/mirax/xray.sh; df() { echo "/dev/x 100 90 10 90% /"; }; xray_install /tmp/x; [ $? = 1 ]' "too little storage as well"
try 'mirax switch Dead; ! mirax xray update 26.0.1 > /tmp/out 2>&1; grep -q "cannot be judged" /tmp/out; r=$?; mirax switch "Node+One"; exit $r' "with the node down nothing is judged and nothing changed"
stays 27.1.0 "after all that it is as it was"

}

xray_return() {
say "xray: back, and from elsewhere"
xpage 1
run 'mirax xray update' >/dev/null
xpage 9; fails "cannot find an Xray" "a block page is not a release"
run 'uci set mirax.main.xray_mirror=http://10.99.0.101/xrlab; uci commit mirax' >/dev/null
try 'mirax xray update && [ "$(ver)" = 27.1.1 ]' "the mirror helps out"
stays 27.1.1 "and it works"
xpage 10
try '! mirax xray update && [ "$(cat /tmp/mirax/xray.latest)" = 27.2.0 ] && [ "$(ver)" = 27.1.1 ]' "a mirror that lags does not make a failed download a success"
xpage 1
try 'login; job "{\"action\":\"xray_rollback\",\"args\":[]}" && [ "$(ver)" = 27.1.0 ] && [ "$(cat /etc/mirax/xray.previous)" = 27.1.1 ]' "the previous version is one button away"
stays 27.1.0 "and it works"
try 'cp /usr/lib/xreal/xray /tmp/bare; mirax xray install /tmp/bare && [ "$(ver)" = '"$was"' ] && [ ! -e /tmp/bare ]' "a bare program can be installed"
stays "$was" "and it works"

say "xray: interrupted"
try 'mirax xray update & p=$!; for i in $(seq 1 40); do [ -e /usr/bin/xray.old ] && break; sleep 1; done
	kill -9 $p; [ -e /usr/bin/xray.old ] && [ "$(ver)" = 27.1.0 ]' "an update is killed half way"
for i in $(seq 1 45); do run '[ ! -e /usr/bin/xray.old ]' >/dev/null && break; sleep 2; done
stays "$was" "the watchdog puts the old version back"
run 'ln /usr/bin/xray /usr/bin/xray.old' >/dev/null
try '. /usr/lib/mirax/xray.sh; xray_recover; [ ! -e /usr/bin/xray.old ] && [ -x /usr/bin/xray ]' "cut short before the new file came in"
# As if killed after the new one took over; the next attempt does not get far.
run 'cp /usr/bin/xray /usr/bin/xray.old' >/dev/null
try 'a=$(engine); ! mirax xray update 27.99.0 && [ "$(engine)" != "$a" ] && [ ! -e /usr/bin/xray.old ]' "a failed attempt after a killed one still changes the engine back"
try '/etc/init.d/mirax stop; ln /usr/bin/xray /usr/bin/xray.old; printf "#!/bin/sh\nexit 1\n" > /tmp/b; chmod +x /tmp/b; mv /tmp/b /usr/bin/xray; echo half > /usr/bin/xray.new
	rm -rf /var/run/mirax; /etc/init.d/mirax start; sleep 10' "the power goes during a trial"
stays "$was" "it comes up on the old version"
try 'mirax xray update & sleep 4; mirax stop; wait $!; sleep 6; [ "$(engines)" = 0 ] && ! nft list table inet mirax && [ ! -e /usr/bin/xray.old ]' "stop wins over an update in progress"

say "xray: with the VPN off"
xpage 1
try 'mirax disable; rm -f /usr/bin/xray /etc/mirax/xray.previous; login; rpc $SID luci.mirax status "{}" | grep -q "\"installed\": *false" && job "{\"action\":\"xray_update\",\"args\":[]}" && [ "$(ver)" = 27.1.0 ] && [ "$(engines)" = 0 ]' \
	"a router without Xray gets one from the panel"
try 'mirax enable' "and the VPN turns on"
stays 27.1.0 "and works"
xpage 7
try 'rm -f /usr/bin/xray; mirax stop; mirax start; ! mirax xray update; [ ! -e /usr/bin/xray ] && [ "$(engines)" = 0 ] && ! nft list table inet mirax' "a first Xray that breaks names is not kept"
run 'nft add table ip nat; nft add chain ip nat post "{ type nat hook postrouting priority srcnat; }"; nft add rule ip nat post oifname != br-lan masquerade
uci -q delete dhcp.@dnsmasq[0].server; uci add_list dhcp.@dnsmasq[0].server=10.99.0.101; uci commit dhcp; /etc/init.d/dnsmasq restart; sleep 1' >/dev/null
[ "$(lan site.example)" = 200 ] && ok "and the LAN goes direct" || bad "the LAN has no way out"
}
