# The outside world for the test: a VLESS server, a web server and a DNS that
# answers every name with that web server. Runs in its own container.
ip addr flush dev eth0
for i in 1 2 3 100 101; do ip addr add 10.99.0.$i/16 dev eth0; done
ip route add default via 10.99.0.254
# Reached over the tunnel or not at all: the test tells the two apart by it.
ip addr add 203.0.113.9/32 dev lo

mkdir -p /tmp/web
echo hello > /tmp/web/index.html
echo > /tmp/web/generate_204

# Subscriptions, as providers send them: base64, here without padding.
sub() { printf '%s\n' "$@" > /tmp/plain; ucode -e 'import { readfile } from "fs"; print(replace(b64enc(readfile("/tmp/plain")), /=+$/, ""));'; }
A='vless://00000000-0000-4000-8000-000000000000@10.99.0.1:443?type=tcp&security=none#Node+One'
B='vless://00000000-0000-4000-8000-000000000001@10.99.0.2:443?type=tcp&security=none#%F0%9F%87%B8%F0%9F%87%AA%20Sweden'
C='vless://00000000-0000-4000-8000-00000000dead@10.99.0.3:444?type=tcp&security=none#Dead'
sub "$A" "$B" "$C" 'hy2://secret@example.org:12443?sni=example.org#Hysteria' > /tmp/web/good
sub 'vless://00000000-0000-4000-8000-000000000001@10.99.0.2:443?type=tcp&security=none#Other' > /tmp/web/other
sub 'vless://00000000-0000-4000-8000-000000000000@0.0.0.0:1?type=tcp#Limit%20of%20devices%20reached' > /tmp/web/refused

cat > /tmp/srv.json <<'X'
{ "log": { "loglevel": "warning", "access": "/tmp/access.log" },
  "inbounds": [ { "listen": "0.0.0.0", "port": 443, "protocol": "vless",
    "settings": { "decryption": "none", "clients": [
      { "id": "00000000-0000-4000-8000-000000000000" },
      { "id": "00000000-0000-4000-8000-000000000001" } ] } } ],
  "outbounds": [ { "protocol": "freedom",
    "settings": { "redirect": "10.99.0.101:80", "finalRules": [ { "action": "allow" } ] } } ] }
X
# local=: no address of the other family is an empty answer, not a refusal.
printf 'address=/#/10.99.0.101\nlocal=/#/\n' > /tmp/dns.conf
: > /tmp/access.log
xray run -c /tmp/srv.json >/tmp/srv.log 2>&1 </dev/null &
uhttpd -f -h /tmp/web -p 0.0.0.0:80 >/dev/null 2>&1 </dev/null &
dnsmasq -k -C /tmp/dns.conf --no-resolv --user=root >/dev/null 2>&1 </dev/null &
sleep 1
