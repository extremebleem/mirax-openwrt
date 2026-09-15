#!/usr/bin/ucode
// mirax: build a throwaway Xray config that exposes one node as a local
// SOCKS port. Used to pull geosite.dat through the VPN and to measure node
// latency; it deliberately ignores the user's routing, DNS and list settings.
//
//   gen-bootstrap.uc <out-path> <socks-port> [node-tag]
'use strict';

import { readfile, writefile } from 'fs';
import { cursor } from 'uci';

const NODES_FILE = '/etc/mirax/nodes.txt';

let out_path   = ARGV[0];
let socks_port = +(ARGV[1] || 1603);
let want_tag   = ARGV[2];

if (!out_path) {
	warn('usage: gen-bootstrap.uc <out-path> <socks-port> [node-tag]\n');
	exit(1);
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
			if (hi >= 0 && lo >= 0) { out += chr(hi * 16 + lo); i += 2; continue; }
		}
		out += (c == '+') ? ' ' : c;
	}
	return out;
}

function parse_query(q) {
	let params = {};
	for (let pair in split(q, '&')) {
		if (pair == '') continue;
		let eq = index(pair, '=');
		if (eq < 0) params[urldecode(pair)] = '';
		else params[urldecode(substr(pair, 0, eq))] = urldecode(substr(pair, eq + 1));
	}
	return params;
}

function parse_uri(line) {
	let m = match(line, /^([a-z0-9]+):\/\/([^@]+)@([^:\/?#]+):([0-9]+)(\?[^#]*)?(#.*)?$/);
	if (!m) return null;
	return {
		scheme: m[1], id: urldecode(m[2]), server: m[3], port: +m[4],
		params: parse_query(m[5] ? substr(m[5], 1) : ''),
		tag: m[6] ? urldecode(substr(m[6], 1)) : (m[3] + ':' + m[4])
	};
}

let raw = readfile(NODES_FILE);
if (!raw) {
	warn('mirax: no cached subscription\n');
	exit(1);
}

let nodes = [];
for (let line in split(raw, '\n')) {
	line = trim(line);
	if (line == '') continue;
	let n = parse_uri(line);
	if (n && n.scheme == 'vless')
		push(nodes, n);
}

if (!length(nodes)) {
	warn('mirax: no usable VLESS nodes\n');
	exit(1);
}

let uci = cursor();
uci.load('mirax');

if (!want_tag || want_tag == '')
	want_tag = uci.get('mirax', 'main', 'active_node');

let node = nodes[0];
for (let n in nodes)
	if (n.tag == want_tag)
		node = n;

let p = node.params;
let ss = { network: p.type ? p.type : 'tcp' };

if (p.security == 'reality') {
	ss.security = 'reality';
	ss.realitySettings = {
		serverName:  p.sni ? p.sni : '',
		publicKey:   p.pbk ? p.pbk : '',
		shortId:     p.sid ? p.sid : '',
		fingerprint: p.fp  ? p.fp  : 'chrome',
		spiderX:     p.spx ? p.spx : '/'
	};
} else if (p.security == 'tls') {
	ss.security = 'tls';
	ss.tlsSettings = { serverName: p.sni ? p.sni : node.server };
}

if (ss.network == 'tcp')
	ss.tcpSettings = { header: { type: 'none' } };

let config = {
	log: { loglevel: 'warning' },
	inbounds: [ {
		tag: 'bootstrap-in',
		listen: '127.0.0.1',
		port: socks_port,
		protocol: 'socks',
		settings: { auth: 'noauth', udp: true }
	} ],
	outbounds: [ {
		tag: 'proxy',
		protocol: 'vless',
		settings: { vnext: [ {
			address: node.server, port: node.port,
			users: [ { id: node.id,
			           encryption: p.encryption ? p.encryption : 'none',
			           flow: p.flow ? p.flow : '',
			           level: 0 } ]
		} ] },
		streamSettings: ss
	} ]
};

if (!writefile(out_path, sprintf('%.J', config) + '\n')) {
	warn('mirax: cannot write ' + out_path + '\n');
	exit(1);
}

printf('%s\n', node.tag);
