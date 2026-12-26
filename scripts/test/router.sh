# Turns a booted OpenWrt container into the router under test. $1 = MAC of the
# LAN side. netifd is out of the way: the interfaces belong to Docker.
L="$(grep -l "$1" /sys/class/net/eth*/address | cut -d/ -f5)"
[ "$L" = eth0 ] && W=eth1 || W=eth0

/etc/init.d/network stop; /etc/init.d/firewall stop
ip link set lo up; ip addr add 127.0.0.1/8 dev lo 2>/dev/null
ip link del br-lan 2>/dev/null
for i in $L $W; do ip addr flush dev $i; ip link set $i nomaster 2>/dev/null; done
# Named br-lan but not a bridge: br_netfilter in the WSL kernel breaks tproxy
# on bridged traffic.
ip link set $L down; ip link set $L name br-lan; ip link set br-lan up
ip addr add 192.168.1.1/24 dev br-lan
ip addr add 10.99.0.254/16 dev $W; ip link set $W up
ip route del default 2>/dev/null; ip route add default via 10.99.0.100
nft delete table inet fw4 2>/dev/null

# dnsmasq is jailed on OpenWrt and a jail needs more than this container has.
mv /sbin/ujail /sbin/ujail.off 2>/dev/null
# No nft_socket in the WSL kernel; the rule is checked as text instead.
cp /usr/lib/mirax/network.sh /tmp/network.sh.orig
sed -i '/socket transparent 1/d' /usr/lib/mirax/network.sh
echo '10.99.0.101 cp.cloudflare.com' >> /etc/hosts

uci -q batch <<X
set network.lan=interface
set network.lan.ipaddr=192.168.1.1
commit network
set dhcp.@dnsmasq[0].rebind_protection=0
commit dhcp
set mirax.main.dns_upstream=10.99.0.101
set mirax.main.dns_bootstrap=10.99.0.101
set mirax.main.portal_ip=192.168.1.2
set mirax.main.drain_seconds=2
delete mirax.routing.community
delete mirax.routing.exclude_subnet
add_list mirax.routing.exclude_subnet=192.168.0.0/16
add_list mirax.routing.subnet=203.0.113.0/24
commit mirax
X
/etc/init.d/dnsmasq restart
/etc/init.d/mirax enable; /etc/init.d/mirax start
