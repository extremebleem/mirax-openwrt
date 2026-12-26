#!/usr/bin/ucode
// mirax: build a throwaway Xray config that exposes nodes through one local
// SOCKS port. Used to pull geosite.dat through the VPN and to measure node
// latency; it deliberately ignores the user's routing, DNS and list settings.
//
//   gen-bootstrap.uc <out-path> <socks-port> [node-tag | --all]
//
// The SOCKS user name picks the node, so a single process can serve them all.
// Prints "<user>\t<tag>" for every node it carries.
'use strict';

import { writefile } from 'fs';
import { cursor } from 'uci';
import { usable_nodes, find_node, to_outbound, tunnel_mark } from 'mirax';

let out_path   = ARGV[0];
let socks_port = +(ARGV[1] || 1603);
let want       = ARGV[2] || '';

if (!out_path) {
	warn('usage: gen-bootstrap.uc <out-path> <socks-port> [node-tag | --all]\n');
	exit(1);
}

let uci = cursor();
uci.load('mirax');

let nodes = usable_nodes();
if (!length(nodes)) {
	warn('mirax: no usable nodes in the cached subscription\n');
	exit(1);
}

if (want != '--all') {
	let node;
	if (want != '') {
		node = find_node(nodes, want);
		// Measuring some other node instead would be a lie.
		if (!node) {
			warn('mirax: no such node: ' + want + '\n');
			exit(1);
		}
	} else {
		node = find_node(nodes, uci.get('mirax', 'main', 'active_node')) ?? nodes[0];
	}
	nodes = [ node ];
}

let accounts = [], rules = [], outbounds = [];
for (let i = 0; i < length(nodes); i++) {
	let user = 'n' + i;
	push(accounts,  { user: user, pass: 'mirax' });
	push(rules,     { type: 'field', user: [ user ], outboundTag: user });
	push(outbounds, tunnel_mark(to_outbound(nodes[i], user), uci));
}

let config = {
	log: { loglevel: 'warning', access: 'none' },
	inbounds: [ {
		tag: 'bootstrap-in',
		listen: '127.0.0.1',
		port: socks_port,
		protocol: 'socks',
		settings: { auth: 'password', accounts: accounts, udp: false }
	} ],
	outbounds: outbounds,
	routing: { rules: rules }
};

if (!writefile(out_path, sprintf('%.J', config) + '\n')) {
	warn('mirax: cannot write ' + out_path + '\n');
	exit(1);
}

for (let i = 0; i < length(nodes); i++)
	printf('n%d\t%s\n', i, nodes[i].tag);
