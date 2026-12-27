# zapret2 inside mirax; sourced by container-test.sh. The strategy under test
# spells the Host header "hoSt", so the outside world can count which requests
# went through nfqws2 and which did not.

docker exec -i $R-wan nft -f - <<'X'
table inet seen {
	counter mangled {}
	counter plain {}
	chain in {
		type filter hook prerouting priority -300;
		ip saddr 10.99.0.254 tcp dport 80 @ih,128,32 0x686f5374 counter name mangled
		ip saddr 10.99.0.254 tcp dport 80 @ih,128,32 0x486f7374 counter name plain
	}
}
X
packets() { docker exec $R-wan nft list counter inet seen "$1" | sed -n 's/.*packets \([0-9]*\).*/\1/p'; }
# A device on the LAN opens a site; $2 is what should arrive: mangled, plain,
# or tunnel (nothing directly, but an answer all the same).
via() {
	local code m p got
	docker exec $R-wan nft reset counters >/dev/null
	code="$(lan "$1")"; m="$(packets mangled)"; p="$(packets plain)"
	if [ "$code" != 200 ]; then got="no answer ($code)"
	elif [ "$m" -gt 0 ] && [ "$p" = 0 ]; then got=mangled
	elif [ "$p" -gt 0 ] && [ "$m" = 0 ]; then got=plain
	elif [ "$m$p" = 00 ]; then got=tunnel
	else got="both"; fi
	[ "$got" = "$2" ] && ok "$3" || bad "$3" "$1: $got, expected $2"
}
page_is() { run "uci set mirax.zapret.release_url=http://10.99.0.101/gh$1; uci commit mirax" >/dev/null; }
# Hand files to mirax the way the panel does.
stage() { docker exec -i $R sh -c "mkdir -p /tmp/mirax/zapret.stage/$1; cat > /tmp/mirax/zapret.stage/$1/$2"; }

run 'uci set mirax.zapret=zapret
uci -q delete mirax.zapret.exclude; uci add_list mirax.zapret.exclude=192.168.0.0/16
uci -q delete mirax.zapret.check_site; uci add_list mirax.zapret.check_site=http://zapped.example/
uci add_list mirax.routing.domain=tunnel.example; uci commit mirax; mirax apply' >/dev/null

# With the VPN off the router has to be an ordinary one: NAT and a resolver.
run 'nft add table ip nat; nft add chain ip nat post "{ type nat hook postrouting priority srcnat; }"; nft add rule ip nat post oifname != br-lan masquerade
mkdir -p /tmp/resolv.conf.d; echo nameserver 10.99.0.101 > /tmp/resolv.conf.d/resolv.conf.auto; echo nameserver 127.0.0.1 > /etc/resolv.conf; /etc/init.d/dnsmasq restart' >/dev/null

ours() { echo 10.99.0.0/30 | stage lists nodes.txt;  stage strategies 90-main.conf <<'X'
# Тест
@tcp 80,443 out=20 in=10
--filter-tcp=80 --hostlist={lists}/sites.txt --hostlist={lists}/vpn.txt --payload=http_req --lua-desync=http_hostcase:spell=hoSt
--new --filter-tcp=443 --ipset={lists}/nodes.txt --lua-desync=drop
X
}

zapret_traffic() {
say "zapret: installing"
page_is 7
try '! mirax zapret enable && [ "$(uci -q get mirax.zapret.enabled)" != 1 ]' "a blocked release page leaves it off"
page_is 4
try '! mirax zapret enable && ! ls -d /usr/lib/mirax-zapret/v* ' "a damaged download is not installed"
page_is 1
try 'mirax zapret enable; r=$?; mirax status | grep zapret; [ $r = 0 ] && [ "$(readlink /usr/lib/mirax-zapret/current)" = v2.0.0 ]' "it is downloaded and starts with the stock strategies"
try '. /usr/lib/mirax/zapret.sh; w="$(zapret_wan)"; echo "[$w]"; case "$w" in "eth0 "|"eth1 ") ;; *) false ;; esac' "it finds the way out by itself"
try '. /usr/lib/mirax/zapret.sh; for p in $(zapret_pids); do grep -q "^Uid:.1.1" /proc/$p/status || exit 1; done' "without root rights"
try '. /usr/lib/mirax/zapret.sh; grep -qx tunnel.example $ZAPRET_RUN/lists/vpn.txt && grep -qx listed.example $ZAPRET_RUN/lists/vpn.txt; r=$?; uci show mirax.routing.community; exit $r' "it knows the VPN sites, those of the ready-made lists too"

say "zapret: which traffic"
ours
printf 'https://Zapped.example/page\n# off.example\nnot a site\n' | stage lists sites.txt
try 'mirax zapret save' "a strategy of one's own is accepted"
via zapped.example mangled "a listed site goes through it"
via other.example plain "any other is left alone"
via off.example plain "one that is commented out as well"
via tunnel.example tunnel "a site of the VPN stays in the tunnel, untouched"
run 'mirax disable' >/dev/null
via tunnel.example mangled "with the VPN off zapret takes care of it"
via zapped.example mangled "and of its own sites as before"
via other.example plain "still nothing else"
run 'mirax enable' >/dev/null
via tunnel.example tunnel "the VPN takes over again"
try '. /usr/lib/mirax/zapret.sh; a="$(zapret_pids)"; mirax switch "Node+One" && mirax apply && [ "$a" = "$(zapret_pids)" ]' "changes to the VPN do not restart it"
printf '# nothing\n' | stage lists sites.txt
run 'uci del_list mirax.routing.domain=tunnel.example; uci commit mirax; mirax zapret save' >/dev/null
via other.example plain "empty lists do not mean every site"
printf 'zapped.example\n' | stage lists sites.txt
try '. /usr/lib/mirax/zapret.sh; a="$(zapret_pids)"; mirax zapret save && [ "$a" = "$(zapret_pids)" ]' "a changed list needs no restart"
sleep 1
via zapped.example mangled "and works right away"
run 'uci add_list mirax.routing.domain=tunnel.example; uci commit mirax; mirax apply' >/dev/null

say "zapret: past the VPN"
stage strategies 90-main.conf <<'X'
@tcp 80,443 out=20 in=10
--filter-tcp=80 --hostlist={lists}/sites.txt --hostlist={lists}/vpn.txt --hostlist={lists}/direct.txt --payload=http_req --lua-desync=http_hostcase:spell=hoSt
--new --filter-tcp=443 --ipset={lists}/nodes.txt --lua-desync=drop
X
run 'mirax zapret save; mirax profile add zed >/dev/null; uci add_list mirax.zed.zapret_domain=tunnel.example; uci commit mirax; mirax apply' >/dev/null
via tunnel.example mangled "somebody's zapret site leaves the tunnel, although it is on the VPN list"
via listed.example tunnel "a ready-made list stays in it"
try "ubus call luci.mirax where '{\"site\":\"tunnel.example\"}' | grep -q '\"to\": \"zapret\"'" "the panel names the rule that sends it there"
run 'L="$(uci -q get mirax.routing.community)"; uci set mirax.lab=profile; uci set mirax.lab.enabled=0; uci set mirax.lab.keep="$L"; uci -q delete mirax.routing.community; for l in $L; do uci add_list mirax.routing.community_zapret=$l; done; uci commit mirax; mirax apply' >/dev/null
via listed.example mangled "a ready-made list can go through zapret"
voice='jsonfilter -i $(config) -e "@.routing.rules[@.port].outboundTag"'
try "[ -z \"\$($voice)\" ]" "calls in Discord stay in the tunnel"
run 'uci add_list mirax.routing.community_zapret=discord; uci commit mirax; mirax apply' >/dev/null
try "[ \"\$($voice)\" = direct ]" "until Discord goes through zapret"
run 'uci del_list mirax.routing.community_zapret=discord; uci commit mirax' >/dev/null
run 'uci add_list mirax.routing.domain=listed.example; uci commit mirax; mirax apply' >/dev/null
via listed.example tunnel "and one site of it through the VPN all the same"
run 'mirax zapret disable' >/dev/null
via tunnel.example tunnel "with zapret off its sites are in the tunnel"
run 'mirax zapret enable' >/dev/null
via tunnel.example mangled "and out of it again when zapret is back"
try '[ "$(curl -s -m 8 -o /tmp/page -w "%{http_code}" -H "Host: zed.mirax.cfg" http://192.168.1.2/)" = 200 ] && grep -q "tunnel.example" /tmp/page' "the personal page shows them"
try '[ "$(curl -s -m 8 -o /tmp/page -w "%{http_code}" -H "Host: zed.mirax.cfg" -d "domain=x.example&zapret=x.example&subnet=" http://192.168.1.2/)" = 422 ]' "a site in both lists is sent back"
try '[ "$(curl -s -m 8 -o /dev/null -w "%{http_code}" -H "Host: zed.mirax.cfg" -d "domain=&subnet=" http://192.168.1.2/)" = 303 ] && uci get mirax.zed.zapret_domain | grep -q tunnel' "a page from before the update leaves them alone"
try '[ "$(curl -s -m 8 -o /dev/null -w "%{http_code}" -H "Host: zed.mirax.cfg" -d "domain=&zapret=other.example&subnet=" http://192.168.1.2/)" = 303 ]' "and the page changes them"
sleep 8
via other.example mangled "right away"
via tunnel.example tunnel "in both directions"
run 'uci -q delete mirax.routing.community_zapret; for l in $(uci -q get mirax.lab.keep); do uci add_list mirax.routing.community=$l; done; uci delete mirax.lab; uci del_list mirax.routing.domain=listed.example; uci commit mirax; mirax profile del zed; mirax apply' >/dev/null
ours; run 'mirax zapret save' >/dev/null

say "zapret: mistakes"
echo '@tcp 80
--filter-tcp=80 --lua-desync=no_such_thing' | stage strategies 90-main.conf
try '! mirax zapret save' "an unknown function is refused"
echo '@tcp 80
--no-such-option' | stage strategies 90-main.conf
try '! mirax zapret save' "so is an unknown option"
echo '@match tcp dport 80 accept; drop
--filter-tcp=80' | stage strategies 90-main.conf
try '! mirax zapret save' "and a rule that is more than a match"
echo '@tcp 80
--filter-tcp=80 --hostlist={lists}/missing.txt --lua-desync=drop' | stage strategies 90-main.conf
try '! mirax zapret save && grep -q hoSt /etc/mirax/zapret/strategies/90-main.conf' "and a missing list; what is stored stays"
via zapped.example mangled "what was running still is"

say "zapret: accidents"
try '. /usr/lib/mirax/zapret.sh; kill -9 $(zapret_pids); sleep 8; zapret_running' "killed processes come back"
via zapped.example mangled "and work"
run '. /usr/lib/mirax/zapret.sh; nft delete table inet mirax_zapret' >/dev/null
for i in $(seq 1 45); do run 'nft list table inet mirax_zapret' >/dev/null && break; sleep 2; done
via zapped.example mangled "lost rules come back"
try 'nft flush set inet mirax_zapret wanif; ACTION=ifup INTERFACE=wan sh /etc/hotplug.d/iface/96-mirax-zapret; nft list set inet mirax_zapret wanif | grep -q eth' "a reconnected WAN is picked up"
try '/etc/init.d/mirax-zapret stop; sleep 1; ! nft list table inet mirax_zapret && /etc/init.d/mirax-zapret start && sleep 4 && . /usr/lib/mirax/zapret.sh && zapret_running' "stopping the service removes all of it, starting brings it back"
try 'rm -rf /var/run/mirax-zapret; /etc/init.d/mirax-zapret restart; sleep 4; . /usr/lib/mirax/zapret.sh; zapret_running' "it starts from nothing, as after a reboot"

}

zapret_versions() {
page_is 1
ours; echo zapped.example | stage lists sites.txt
run 'mirax zapret enable; mirax zapret save' >/dev/null
say "zapret: versions"
via zapped.example mangled "the first version works"
page_is 2
try 'mirax zapret update && [ "$(readlink /usr/lib/mirax-zapret/current)" = v2.1.0 ]' "an update is installed"
via zapped.example mangled "and works"
try 'mirax zapret update 2>&1 | grep -q newest' "there is nothing newer now"
page_is 3
try '! mirax zapret update && [ "$(readlink /usr/lib/mirax-zapret/current)" = v2.1.0 ] && . /usr/lib/mirax/zapret.sh && zapret_stable' "a version that dies is taken back"
page_is 6
try '! mirax zapret update && [ "$(readlink /usr/lib/mirax-zapret/current)" = v2.1.0 ]' "one that does not know the strategy is not even started"
page_is 5
try '! mirax zapret update && [ "$(readlink /usr/lib/mirax-zapret/current)" = v2.1.0 ]' "one that runs but opens fewer sites is taken back"
via zapped.example mangled "after all that it works as before"
try 'mirax zapret rollback && [ "$(readlink /usr/lib/mirax-zapret/current)" = v2.0.0 ] && [ "$(ls -d /usr/lib/mirax-zapret/v* | wc -l)" -le 2 ]' "the previous version is one command away"
page_is 2
try 'iptables() { :; }; nft add table inet block; nft add chain inet block o "{ type filter hook output priority 0; }"; nft add rule inet block o ip daddr 10.99.0.101 tcp dport 80 meta mark 0 reject; rm -rf /usr/lib/mirax-zapret/v2.1.0; mirax zapret update; r=$?; nft delete table inet block; ps w | grep -q "[b]ootstrap.json" && r=9; [ "$r" = 0 ]' \
	"a blocked source is reached through the VPN"
run 'mirax zapret disable' >/dev/null
via zapped.example plain "switched off, it does nothing"
try '. /usr/lib/mirax/zapret.sh; [ -z "$(zapret_pids)" ] && ! zapret_steering && zapret_check_up && [ -z "$(zapret_pids)" ]' "and stays off"

}

# Things going wrong half way.
zapret_safety() {
page_is 1
ours; echo zapped.example | stage lists sites.txt
run 'mirax zapret enable; mirax zapret save' >/dev/null
sites() { run 'cat /etc/mirax/zapret/lists/sites.txt' | tr '\n' ' '; }
keeps() { local got; got="$(sites)"; [ "$got" = "zapped.example " ] && ok "$1" || bad "$1" "sites.txt: $got"; }

say "zapret: interrupted"
echo other.example | stage lists sites.txt
try 'mkdir -p /tmp/shim; printf "#!/bin/sh\n[ \"\$1\" = -r ] || exec /bin/cp \"\$@\"\n/bin/cp \"\$@\"; echo no space >&2; exit 1\n" > /tmp/shim/cp; chmod +x /tmp/shim/cp; ! PATH=/tmp/shim:$PATH mirax zapret save; r=$?; rm -rf /tmp/shim; exit $r' "a save that does not fit is refused"
keeps "and the lists are whole"
echo other.example | stage lists sites.txt
run 'mkdir -p /tmp/shim; printf "#!/bin/sh\n[ \"\$1\" = /etc/mirax/zapret.new ] && { kill -9 \$PPID; exit 1; }\nexec /bin/mv \"\$@\"\n" > /tmp/shim/mv; chmod +x /tmp/shim/mv; PATH=/tmp/shim:$PATH mirax zapret save; rm -rf /tmp/shim' >/dev/null
try '[ ! -d /etc/mirax/zapret ] && /etc/init.d/mirax-zapret stop; rm -rf /var/run/mirax-zapret; /etc/init.d/mirax-zapret start; sleep 4; . /usr/lib/mirax/zapret.sh; zapret_running' "a power cut in the middle of a save: it starts again"
keeps "with the lists that were there"
via zapped.example mangled "and works"

page_is 5
try 'mirax zapret update >/dev/null 2>&1 & p=$!; i=0; while [ ! -f /usr/lib/mirax-zapret/trying ] && [ $i -lt 200 ]; do sleep 0.1; i=$((i+1)); done; sleep 1; kill -9 $p; [ "$(readlink /usr/lib/mirax-zapret/current)" = v2.4.0 ]' "an update is cut off while the new version is on trial"
# What was killed may leave a child holding the lock for a few seconds.
try '. /usr/lib/mirax/zapret.sh; for i in 1 2 3 4 5 6; do ( zapret_check_up ); [ -f $ZAPRET_LIB/trying ] || break; sleep 3; done; [ "$(zapret_version current)" = v2.0.0 ] && zapret_running && [ ! -f $ZAPRET_LIB/trying ]' "the watchdog goes back to the one that worked"
via zapped.example mangled "and it works"

say "zapret: odd input"
try 'printf "@match udp dport 53 drop #\n--payload=stun --lua-desync=drop\n" > /tmp/s; mkdir -p /tmp/mirax/zapret.stage/strategies; mv /tmp/s /tmp/mirax/zapret.stage/strategies/50-x.conf; ! mirax zapret save' "a match cannot decide what happens to a packet"
try 'mkdir -p /tmp/mirax/zapret.stage/strategies; cd /tmp/mirax/zapret.stage; echo "--nonsense" > strategies/50-x.conf; printf "auto_update 1\ncover_vpn 0\n" > options; ! mirax zapret save && [ "$(uci get mirax.zapret.auto_update)" != 1 ] && [ "$(uci get mirax.zapret.cover_vpn)" != 0 ]' "a refused save changes no settings either"
try 's=$(cut -d. -f1 /proc/uptime); /etc/init.d/mirax-zapret reload & mirax zapret apply; r=$?; wait; sleep 3; t=$(( $(cut -d. -f1 /proc/uptime) - s )); echo "$t s"; . /usr/lib/mirax/zapret.sh; [ $r = 0 ] && [ $t -lt 25 ] && zapret_stable' "reload and apply at once do not wait for each other"
printf '\357\273\277zapped.example\r\nсайт.рф\r\n' | stage lists sites.txt
run 'mirax zapret save' >/dev/null
try 'grep -qx zapped.example /var/run/mirax-zapret/lists/sites.txt && grep -qx xn--80aswg.xn--p1ai /var/run/mirax-zapret/lists/sites.txt' "a list from Notepad and names in Cyrillic are read"
stage lists except.txt <<'X'
bank.zapped.example
X
stage strategies 90-main.conf <<'X'
@tcp 80 out=20 in=10
--filter-tcp=80 --hostlist={lists}/sites.txt --hostlist-exclude={lists}/except.txt --payload=http_req --lua-desync=http_hostcase:spell=hoSt
X
run 'mirax zapret save' >/dev/null
via bank.zapped.example plain "an exception is left alone"
try 'login; rpc "$SID" luci.mirax where "{\"site\":\"bank.zapped.example\"}" | grep -q "\"zapret\": *null" && rpc "$SID" luci.mirax where "{\"site\":\"www.zapped.example\"}" | grep -q "\"list\": *\"sites\""' "and the panel says so"
try 'awk "BEGIN { for (i = 0; i < 90000; i++) print \"site\" i \".some-long-name.example\" }" > /etc/mirax/zapret/lists/huge.txt; login; rpc "$SID" luci.mirax zapret_files "{}" | grep -q "\"huge\""; r=$?; rm /etc/mirax/zapret/lists/huge.txt; [ $r = 0 ] && ubus list | grep -q "^session"' "a huge list does not take LuCI down"
}

zapret_moving() {
say "zapret: moving in from the separate package"
docker cp -q "$WORK/old/." $R:/
docker cp -q scripts/test/zapret-old.sh $R:/tmp/zapret-old.sh
run 'uci del_list mirax.zapret.check_site=http://zapped.example/; uci add_list mirax.zapret.check_site=http://old.example/; uci commit mirax; sh /tmp/zapret-old.sh' >/dev/null
sleep 2
via old.example mangled "the separate package is at work"
try '! mirax zapret enable && . /usr/lib/mirax/zapret.sh && [ -z "$(zapret_pids)" ]' "both at once is refused"
try 'mirax zapret import' "its settings are taken over"
try '. /usr/lib/mirax/zapret.sh; zapret_running && ! zapret_old_active && [ "$(zapret_version current)" = v1.0.9 ]' "it is stopped, the same version runs here"
via old.example mangled "its sites work as before"
via upper.example mangled "whatever way they were typed"
via pasted.example mangled "or pasted"
via parked.example plain "except those switched off"
try 'cd /etc/mirax/zapret; ls strategies; grep -h "" strategies/*; [ "$(ls strategies | tr "\n" " ")" = "79-voice.conf 80-stun4all.conf 90-main.conf " ] && grep -q "^@match4 udp dport { 19294-19344, 50000-50100 }" strategies/79-voice.conf && grep -q "^@tcp 80,443 out=28 in=5" strategies/90-main.conf && grep -qx video.example lists/video.txt && grep -qx 198.51.100.0/24 lists/ip_voice.txt' "extra rules, ports, lists and packed lists are all there"
try 'mirax zapret giveback; sleep 2; . /usr/lib/mirax/zapret.sh; [ -z "$(zapret_pids)" ] && zapret_old_active' "and can be given back"
via old.example mangled "then the separate package works again"
try 'cp /opt/zapret2/config /tmp/c; echo "NFQWS2_OPT=\"\$NFQWS2_OPT --lua-init=@/opt/zapret2/mine/x.lua\"" >> /opt/zapret2/config; ! mirax zapret import; r=$?; . /usr/lib/mirax/zapret.sh; mv /tmp/c /opt/zapret2/config; [ $r = 0 ] && zapret_old_active && ! nft list table inet mirax_zapret' "something it does not understand leaves everything alone"

# The other way to say which sites: outside of the strategy.
run 'cd /opt/zapret2; sed -i "s/^MODE_FILTER=.*/MODE_FILTER=autohostlist/; s/^NFQWS2_OPT=.*/NFQWS2_OPT=\"--filter-tcp=80 --filter-l7=http <HOSTLIST> --payload=http_req --lua-desync=http_hostcase:spell=hoSt\"/" config; echo old.example > ipset/zapret-hosts-user.txt; echo bank.old.example > ipset/zapret-hosts-user-exclude.txt' >/dev/null
try '! mirax zapret import; r=$?; . /usr/lib/mirax/zapret.sh; [ $r = 0 ] && zapret_old_active' "a way of choosing sites it cannot take over is refused"
try 'sed -i "s/^MODE_FILTER=.*/MODE_FILTER=hostlist/" /opt/zapret2/config; mirax zapret import' "lists named in the config are taken over"
via old.example mangled "the listed site works"
via bank.old.example plain "its exception is kept"
via other.example plain "and it did not become every site"
[ -n "${KEEP:-}" ] || run '/etc/init.d/zapret2 stop; /etc/init.d/zapret2 disable; rm -rf /opt/zapret2 /etc/init.d/zapret2; mirax zapret disable' >/dev/null
}
