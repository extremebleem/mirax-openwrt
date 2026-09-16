#!/usr/bin/ucode
// mirax: build an Xray config from the cached subscription + UCI.
//
// Xray rather than sing-box because this provider's REALITY servers only
// complete the handshake with Xray >= 26; every sing-box release tested,
// up to 1.14.1, fails with "reality verification failed".
'use strict';

import { readfile, writefile } from 'fs';
import { cursor } from 'uci';

const NODES_FILE   = '/etc/mirax/nodes.txt';
const CATALOG_FILE = '/usr/share/mirax/catalog.json';
const GEOSITE      = '/etc/mirax/assets/geosite.dat';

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

function list(section, name) {
	let v = uci.get('mirax', section, name);
	if (v == null || v == '')
		return [];

	let raw = (type(v) == 'array') ? v : [v];
	let out = [];

	// These lists are edited as free text, so they carry comments: a line
	// starting with # is how an entry is parked without deleting it.
	for (let item in raw) {
		item = trim('' + item);
		if (item == '' || substr(item, 0, 1) == '#')
			continue;
		push(out, item);
	}
	return out;
}

function hexval(c) {
	if (c >= 48 && c <= 57)  return c - 48;
	if (c >= 97 && c <= 102) return c - 87;
	if (c >= 65 && c <= 70)  return c - 55;
	return -1;
}

function urldecode(s) {
	let out = '';
	for (let i = 0; i < length(s); i++) {
		let c = substr(s, i, 1);
		if (c == '%' && i + 2 < length(s)) {
			let hi = hexval(ord(s, i + 1)), lo = hexval(ord(s, i + 2));
			if (hi >= 0 && lo >= 0) {
				out += chr(hi * 16 + lo);
				i += 2;
				continue;
			}
		}
		out += (c == '+') ? ' ' : c;
	}
	return out;
}

function parse_query(q) {
	let params = {};
	for (let pair in split(q, '&')) {
		if (pair == '')
			continue;
		let eq = index(pair, '=');
		if (eq < 0)
			params[urldecode(pair)] = '';
		else
			params[urldecode(substr(pair, 0, eq))] = urldecode(substr(pair, eq + 1));
	}
	return params;
}

// vless://<uuid>@<host>:<port>?<params>#<name>
function parse_uri(line) {
	let m = match(line, /^([a-z0-9]+):\/\/([^@]+)@([^:\/?#]+):([0-9]+)(\?[^#]*)?(#.*)?$/);
	if (!m)
		return null;

	return {
		scheme: m[1],
		id:     urldecode(m[2]),
		server: m[3],
		port:   +m[4],
		params: parse_query(m[5] ? substr(m[5], 1) : ''),
		tag:    m[6] ? urldecode(substr(m[6], 1)) : (m[3] + ':' + m[4])
	};
}

// Routing entries contributed by the per-person profiles. Each profile is
// edited separately - from LuCI or from its own page on the local domain -
// so that two people can manage their own domains without stepping on each
// other's list.
function profile_entries(option) {
	let out = [];

	uci.foreach('mirax', 'profile', function(s) {
		if (s.enabled == '0')
			return;

		let v = s[option];
		if (v == null || v == '')
			return;

		for (let item in (type(v) == 'array') ? v : [ v ]) {
			item = trim('' + item);
			if (item == '' || substr(item, 0, 1) == '#')
				continue;
			push(out, item);
		}
	});

	return out;
}

// Shared list plus every profile's, de-duplicated.
function merged(section, option) {
	let seen = {}, out = [];

	for (let item in list(section, option))
		if (!seen[item]) { seen[item] = true; push(out, item); }

	for (let item in profile_entries(option))
		if (!seen[item]) { seen[item] = true; push(out, item); }

	return out;
}

function read_nodes() {
	let raw = readfile(NODES_FILE);
	if (!raw)
		return [];

	let out = [];
	for (let line in split(raw, '\n')) {
		line = trim(line);
		if (line == '' || substr(line, 0, 1) == '#')
			continue;
		let n = parse_uri(line);
		if (n)
			push(out, n);
	}
	return out;
}

// Only VLESS is supported: Xray has no hysteria2, and that is the one
// protocol in this subscription it cannot carry.
function stream_settings(n) {
	let p = n.params;
	let net = p.type ? p.type : 'tcp';

	let ss = { network: net };

	if (p.security == 'reality') {
		ss.security = 'reality';
		ss.realitySettings = {
			serverName:  p.sni ? p.sni : '',
			publicKey:   p.pbk ? p.pbk : '',
			shortId:     p.sid ? p.sid : '',
			fingerprint: p.fp  ? p.fp  : 'chrome',
			spiderX:     p.spx ? p.spx : '/'
		};
	}
	else if (p.security == 'tls') {
		ss.security = 'tls';
		ss.tlsSettings = {
			serverName: p.sni ? p.sni : n.server,
			allowInsecure: false
		};
		if (p.fp)
			ss.tlsSettings.fingerprint = p.fp;
		if (p.alpn)
			ss.tlsSettings.alpn = split(p.alpn, ',');
	}

	if (net == 'tcp')
		ss.tcpSettings = { header: { type: 'none' } };
	else if (net == 'ws')
		ss.wsSettings = { path: p.path ? p.path : '/',
		                  headers: p.host ? { Host: p.host } : {} };
	else if (net == 'grpc')
		ss.grpcSettings = { serviceName: p.serviceName ? p.serviceName : '' };

	return ss;
}

function p_or(v, d) {
	return (v == null || v == '') ? d : v;
}

function to_outbound(n, tag) {
	return {
		tag: tag,
		protocol: 'vless',
		settings: {
			vnext: [ {
				address: n.server,
				port: n.port,
				users: [ {
					id: n.id,
					encryption: p_or(n.params.encryption, 'none'),
					flow: p_or(n.params.flow, ''),
					level: 0
				} ]
			} ]
		},
		streamSettings: stream_settings(n)
	};
}

// ---- nodes ----------------------------------------------------------------
let all = read_nodes();
let nodes = [];
for (let n in all)
	if (n.scheme == 'vless')
		push(nodes, n);

if (!length(nodes)) {
	warn('mirax: no usable VLESS nodes in ' + NODES_FILE + '\n');
	exit(1);
}

let wanted = opt('main', 'active_node', '');
let active = nodes[0];
for (let n in nodes)
	if (n.tag == wanted)
		active = n;

// ---- routing --------------------------------------------------------------
let catalog = { sets: [] };
let craw = readfile(CATALOG_FILE);
if (craw) { try { catalog = json(craw); } catch (e) {} }

let known = {};
for (let s in catalog.sets)
	known[s.name] = true;

let geosites = [];
if (readfile(GEOSITE)) {
	for (let name in list('routing', 'community')) {
		if (!known[name]) {
			warn('mirax: unknown list "' + name + '", skipped\n');
			continue;
		}
		push(geosites, 'geosite:' + name);
	}
} else {
	warn('mirax: ' + GEOSITE + ' is missing, community lists are not applied\n');
}

let domains = [];
for (let d in merged('routing', 'domain'))
	push(domains, 'domain:' + d);

let rules = [];

if (opt('main', 'dns_hijack', '1') == '1')
	push(rules, { type: 'field', inboundTag: [ 'dns-in' ], outboundTag: TAG_DNS });

let excludes = list('routing', 'exclude_subnet');
if (length(excludes))
	push(rules, { type: 'field', ip: excludes, outboundTag: TAG_DIRECT });

if (length(geosites))
	push(rules, { type: 'field', domain: geosites, outboundTag: TAG_PROXY });

if (length(domains))
	push(rules, { type: 'field', domain: domains, outboundTag: TAG_PROXY });

let subnets = merged('routing', 'subnet');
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
	{ tag: TAG_DIRECT, protocol: 'freedom', settings: { domainStrategy: 'UseIP' } },
	to_outbound(active, TAG_PROXY),
	{ tag: TAG_BLOCK, protocol: 'blackhole', settings: { response: { type: 'none' } } },
	{ tag: TAG_DNS, protocol: 'dns' }
];

let config = {
	log: { loglevel: opt('main', 'log_level', 'warning') },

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
