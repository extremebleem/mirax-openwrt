#!/usr/bin/ucode
// mirax: build an Xray config from the cached subscription + UCI.
//
// Xray rather than sing-box because this provider's REALITY servers only
// complete the handshake with Xray >= 26; every sing-box release tested,
// up to 1.14.1, fails with "reality verification failed".
'use strict';

import { readfile, writefile } from 'fs';
import { cursor } from 'uci';
import {
	CATALOG_FILE, GEOSITE_FILE, NODES_FILE,
	active_entries, clean_domain, clean_subnet, file_size,
	find_node, geosite_code, geosite_lists, to_outbound, tunnel_mark, usable_nodes
} from 'mirax';

const TAG_PROXY  = 'proxy';
const TAG_DIRECT = 'direct';
const TAG_BLOCK  = 'block';
const TAG_DNS    = 'dns-out';

let out_path = length(ARGV) ? ARGV[0] : '/tmp/mirax/config.json';

// The tproxy port may be overridden so a second engine can be raised beside
// the running one during a handover.
let port_override = (length(ARGV) > 1 && ARGV[1] != '') ? +ARGV[1] : null;

let uci = cursor();
uci.load('mirax');

function opt(section, name, fallback) {
	let v = uci.get('mirax', section, name);
	return (v == null || v == '') ? fallback : v;
}

// Entries are typed by people, on two different pages. One that makes no
// sense is left out with a note in the log: Xray refuses a config with a
// malformed address in it, so passing it on would take the VPN down for
// everybody because of one person's typo.
function cleaned(items, clean, what) {
	let out = [];
	for (let item in items) {
		let v = clean(item);
		if (v == null)
			warn('mirax: "' + item + '" is not a valid ' + what + ', skipped\n');
		else
			push(out, v);
	}
	return out;
}

// Routing entries contributed by the per-person profiles. Each profile is
// edited separately - from LuCI or from its own page on the local domain -
// so that two people can manage their own domains without stepping on each
// other's list.
function merged(option, clean, what) {
	let items = active_entries(uci.get('mirax', 'routing', option));

	uci.foreach('mirax', 'profile', function(s) {
		if (s.enabled != '0')
			push(items, ...active_entries(s[option]));
	});

	return uniq(cleaned(items, clean, what));
}

// ---- nodes ----------------------------------------------------------------
let nodes = usable_nodes();
if (!length(nodes)) {
	warn('mirax: no usable nodes in ' + NODES_FILE + '\n');
	exit(1);
}

let active = find_node(nodes, opt('main', 'active_node', '')) ?? nodes[0];

// ---- routing --------------------------------------------------------------
let catalog = { sets: [] };
let craw = readfile(CATALOG_FILE);
if (craw) { try { catalog = json(craw); } catch (e) {} }

let known = {};
for (let s in catalog.sets)
	known[s.name] = true;

function geosites(option) {
	let out = [], names = active_entries(uci.get('mirax', 'routing', option));
	if (!length(names))
		return out;
	if (!file_size(GEOSITE_FILE)) {
		warn('mirax: ' + GEOSITE_FILE + ' is missing, community lists are not applied\n');
		return out;
	}
	let there = geosite_lists(true);
	for (let name in names) {
		if (!known[name]) {
			warn('mirax: unknown list "' + name + '", skipped\n');
			continue;
		}
		let code = geosite_code(name, there);
		if (code == null) {
			warn('mirax: list "' + name + '" is not in geosite.dat, skipped\n');
			continue;
		}
		push(out, 'geosite:' + code);
	}
	return out;
}

let domains = map(merged('domain', clean_domain, 'domain'), d => 'domain:' + d);

// Sites that go past the VPN because zapret opens them. With zapret off
// nothing would, so then they are sites for the VPN like the others.
let zapret_on = opt('zapret', 'enabled', '0') == '1';
let past = map(merged('zapret_domain', clean_domain, 'domain'), d => 'domain:' + d);
let past_lists = geosites('community_zapret');

// Calls in Discord have no name to go by, only addresses that change all the
// time and that others share. What tells them apart is the ports.
const VOICE_PORTS = '19294-19344,50000-50100';
let voice_past = zapret_on && 'discord' in active_entries(uci.get('mirax', 'routing', 'community_zapret'));

let rules = [];

if (opt('main', 'dns_hijack', '1') == '1')
	push(rules, { type: 'field', inboundTag: [ 'dns-in' ], outboundTag: TAG_DNS });

let excludes = cleaned(active_entries(uci.get('mirax', 'routing', 'exclude_subnet')),
                       clean_subnet, 'subnet');
if (length(excludes))
	push(rules, { type: 'field', ip: excludes, outboundTag: TAG_DIRECT });

if (voice_past)
	push(rules, { type: 'field', network: 'udp', port: VOICE_PORTS, outboundTag: TAG_DIRECT });

// The first match wins. What somebody typed goes before the ready-made lists,
// so that one site can be taken out of a list either way.
for (let r in [
	[ past,                  zapret_on ? TAG_DIRECT : TAG_PROXY ],
	[ domains,               TAG_PROXY ],
	[ geosites('community'), TAG_PROXY ],
	[ past_lists,            zapret_on ? TAG_DIRECT : TAG_PROXY ]
])
	if (length(r[0]))
		push(rules, { type: 'field', domain: r[0], outboundTag: r[1] });

let subnets = merged('subnet', clean_subnet, 'subnet');
if (length(subnets))
	push(rules, { type: 'field', ip: subnets, outboundTag: TAG_PROXY });

// ---- DNS ------------------------------------------------------------------
// The upstream may be given either as a full DoH URL or as a bare address,
// in which case the conventional /dns-query path is assumed.
let upstream = opt('main', 'dns_upstream', 'https://dns.google/dns-query');
let doh_url = (substr(upstream, 0, 5) == 'https' || substr(upstream, 0, 4) == 'http')
	? upstream
	: 'https://' + upstream + '/dns-query';

// Pin the well-known DoH hostnames so resolving the resolver cannot be
// poisoned - and so it works before the bootstrap server answers.
let doh_hosts = {
	'dns.google':           [ '8.8.8.8', '8.8.4.4' ],
	'cloudflare-dns.com':   [ '1.1.1.1', '1.0.0.1' ],
	'one.one.one.one':      [ '1.1.1.1' ],
	'dns.quad9.net':        [ '9.9.9.9', '149.112.112.112' ],
	'dns.adguard-dns.com':  [ '94.140.14.14', '94.140.15.15' ],
	'dns.controld.com':     [ '76.76.2.11', '76.76.10.11' ],
	'common.dot.dns.yandex.net': [ '77.88.8.8', '77.88.8.1' ],
	'doh.opendns.com':      [ '208.67.222.222', '208.67.220.220' ],
	'dns.nextdns.io':       [ '45.90.28.0', '45.90.30.0' ]
};

// ---- assemble -------------------------------------------------------------
let inbounds = [ {
	tag: 'tproxy-in',
	listen: '127.0.0.1',
	port: port_override ?? +opt('main', 'tproxy_port', '1602'),
	protocol: 'dokodemo-door',
	settings: { network: 'tcp,udp', followRedirect: true },
	streamSettings: { sockopt: { tproxy: 'tproxy' } },
	sniffing: { enabled: true, destOverride: [ 'http', 'tls', 'quic' ], routeOnly: false }
} ];

if (opt('main', 'dns_hijack', '1') == '1')
	push(inbounds, {
		tag: 'dns-in',
		listen: opt('main', 'dns_listen', '127.0.0.42'),
		port: 53,
		protocol: 'dokodemo-door',
		// dokodemo-door needs a plain address; the actual resolution is
		// done by the dns outbound against the servers configured above.
		settings: { address: opt('main', 'dns_bootstrap', '9.9.9.9'),
		            port: 53, network: 'tcp,udp' }
	});

// Order matters: Xray sends traffic that matched no rule to the FIRST
// outbound, and unmatched traffic must stay direct.
let outbounds = [
	{ tag: TAG_DIRECT, protocol: 'freedom',
	  streamSettings: { sockopt: { domainStrategy: 'UseIP' } } },
	tunnel_mark(to_outbound(active, TAG_PROXY), uci),
	{ tag: TAG_BLOCK, protocol: 'blackhole', settings: { response: { type: 'none' } } },
	{ tag: TAG_DNS, protocol: 'dns' }
];

let config = {
	// The access log is separate from loglevel and on by default: a line per
	// connection, on a router straight into RAM, and a browsing history of
	// the whole household on top. Only when asked for.
	log: {
		loglevel: opt('main', 'log_level', 'warning'),
		access: opt('main', 'access_log', '0') == '1' ? '' : 'none'
	},

	// This geosite.dat carries only the community lists, so no geosite:
	// reference may appear here - not even "private".
	dns: {
		queryStrategy: 'UseIPv4',
		hosts: doh_hosts,
		servers: [ doh_url, opt('main', 'dns_bootstrap', '9.9.9.9') ]
	},

	inbounds: inbounds,
	outbounds: outbounds,

	routing: { domainStrategy: 'IPIfNonMatch', rules: rules }
};

if (!writefile(out_path, sprintf('%.J', config) + '\n')) {
	warn('mirax: cannot write ' + out_path + '\n');
	exit(1);
}

printf('%s\n', active.tag);
