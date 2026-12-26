# Installs the separate zapret2 package the way it is found on a router: the
# author's own scripts, a strategy in the config, extra rules in custom.d.
Z=/opt/zapret2
cat > $Z/config <<'X'
WS_USER=daemon
POSTNAT=1
FWTYPE=nftables
SET_MAXELEM=522288
IP2NET_OPT4="--prefix-length=22-30 --v4-threshold=3/4"
IP2NET_OPT6="--prefix-length=56-64 --v6-threshold=5"
AUTOHOSTLIST_RETRANS_THRESHOLD=3
DESYNC_MARK=0x40000000
DESYNC_MARK_POSTNAT=0x20000000
NFQWS2_ENABLE=1
NFQWS2_PORTS_TCP=80,443
NFQWS2_PORTS_UDP=443
NFQWS2_TCP_PKT_OUT=$((25+$AUTOHOSTLIST_RETRANS_THRESHOLD))
NFQWS2_TCP_PKT_IN=5
NFQWS2_UDP_PKT_OUT=9
NFQWS2_UDP_PKT_IN=0
MODE_FILTER=none
FLOWOFFLOAD=donttouch
INIT_APPLY_FW=1
DISABLE_IPV6=1
NFQWS2_OPT="--blob=quic:@/opt/zapret2/files/fake/quic_initial_vk_com.bin --name=video --filter-udp=443 --filter-l7=quic --hostlist=/opt/zapret2/ipset/zapret_hosts_video.txt.gz --ipset=/opt/zapret2/ipset/zapret_ipset_ipset_voice.txt --payload=quic_initial --lua-desync=fake:blob=quic:repeats=6 --new --name=global --filter-tcp=80,443  --hostlist=/opt/zapret2/ipset/zapret_hosts_hosts_mine.txt   --payload=http_req --lua-desync=http_hostcase:spell=hoSt"
X
printf 'old.example\nUPPER.example\nhttps://pasted.example/page\n# parked.example\n//section\n' > $Z/ipset/zapret_hosts_hosts_mine.txt
echo video.example | gzip > $Z/ipset/zapret_hosts_video.txt.gz
echo 198.51.100.0/24 > $Z/ipset/zapret_ipset_ipset_voice.txt
echo 192.168.0.0/16 > $Z/ipset/zapret-ip-exclude.txt
mkdir -p $Z/init.d/openwrt/custom.d
sed "s/quic_3.bin/quic_initial_vk_com.bin/" $Z/init.d/custom.d.examples.linux/50-stun4all > $Z/init.d/openwrt/custom.d/50-stun4all.sh
cat > $Z/init.d/openwrt/custom.d/51-voice.sh <<'X'
VOICE_OPT="${VOICE_OPT:---payload=discord_ip_discovery,stun --blob=quic_3:@/opt/zapret2/files/fake/quic_initial_vk_com.bin --lua-desync=fake:blob=quic_3:repeats=6}"
alloc_dnum DNUM_VOICE
alloc_qnum QNUM_VOICE
zapret_custom_daemons()
{
	local opt="--qnum=$QNUM_VOICE $VOICE_OPT"
	do_nfqws $1 $DNUM_VOICE "$opt"
}
zapret_custom_firewall_nft()
{
	nft_fw_nfqws_post "udp dport { 19294-19344, 50000-50100 }" '' $QNUM_VOICE
}
X
ln -sf $Z/init.d/openwrt/zapret2 /etc/init.d/zapret2
# The "internet" of the test has private addresses, which zapret leaves alone.
sed -i 's/ ip $2 != @nozapret / /' $Z/common/nft.sh
# No netifd in the container to ask for the WAN.
cat >> $Z/init.d/openwrt/functions <<'X'
nft_fill_ifsets_overload() { nft add element inet zapret2 wanif "{ $(ip route show default | sed -n "s/.* dev \\([^ ]*\\).*/\\1/p" | head -n 1 | tr -d "\\n") }"; }
X
/etc/init.d/zapret2 enable
/etc/init.d/zapret2 start
