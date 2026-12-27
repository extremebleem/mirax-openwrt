#!/usr/bin/ucode
// mirax: turn the zapret strategies and site lists into what actually runs -
// one nfqws2 command line per strategy, one nft table, cleaned lists.
//
//   gen-zapret.uc <source-dir> <engine-dir> <out-dir> [wan interface...]
//
// A strategy is a text file, strategies/<NN-name>.conf. Its order is the order
// of the names: a packet belongs to the first strategy that asks for it.
//
//   # a comment; the first one is the title shown in the panel
//   @tcp 80,443 out=20 in=10    first packets of a connection, per direction
//   @udp 443 out=5 in=3
//   @match udp length 82        anything nft can express, outgoing
//   @match4 ...                 the same, IPv4 only
//   @off                        keep the file, do not run it
//   --filter-tcp=443 ...        everything else goes to nfqws2 as it is
//
// {lists}, {fake} and {lua} stand for the directories of the same name.
'use strict';

import { access, glob, lsdir, readfile, writefile } from 'fs';
import { cursor } from 'uci';
import { active_entries, clean_domain, clean_subnet, geosite_code, geosite_lists } from 'mirax';

// Marks of zapret2 itself, so that its scripts and habits still apply.
const MARK         = '0x40000000';
const MARK_POSTNAT = '0x20000000';
const QUEUE        = 1700;

let src = ARGV[0], engine = ARGV[1], out = ARGV[2];
let wan = filter(slice(ARGV, 3), i => match(i, /^[A-Za-z0-9_.@-]+$/));

if (!out) {
	warn('usage: gen-zapret.uc <source-dir> <engine-dir> <out-dir> [wan...]\n');
	exit(1);
}

let uci = cursor();
uci.load('mirax');

function opt(name, fallback) {
	let v = uci.get('mirax', 'zapret', name);
	return (v == null || v == '') ? fallback : v;
}

function die(msg) {
	warn('mirax: ' + msg + '\n');
	exit(1);
}

function save(path, data) {
	// Half a file is what a full disk leaves.
	if (writefile(path, data) != length(data))
		die('cannot write ' + path);
}

let ipv6 = opt('ipv6', '0') == '1';

// ---- strategies --------------------------------------------------------------

function ports(s, where) {
	if (!match(s, /^[0-9]+(-[0-9]+)?(,[0-9]+(-[0-9]+)?)*$/))
		die(where + ': "' + s + '" is not a list of ports');
	for (let p in split(replace(s, /-/g, ','), ','))
		if (+p < 1 || +p > 65535)
			die(where + ': port ' + p + ' does not exist');
	return s;
}

function first_packets(dir, n) {
	return n == 'all' ? '' : sprintf(' ct %s packets 1-%d', dir, n);
}

function parse_strategy(path, name) {
	let st = { name: name, args: [], post: [], pre: [], off: false };

	for (let line in split(readfile(path) ?? '', '\n')) {
		line = trim(line);
		if (line == '' || substr(line, 0, 1) == '#')
			continue;

		if (substr(line, 0, 1) != '@') {
			// No quoting, as in zapret2's own config.
			push(st.args, ...split(line, /[ \t]+/));
			continue;
		}

		let m = match(line, /^@([a-z0-9]+)[ \t]*(.*)$/);
		let word = m?.[1], rest = m?.[2] ?? '';

		if (word == 'off') {
			st.off = true;
		}
		else if (word == 'tcp' || word == 'udp') {
			let f = split(rest, /[ \t]+/);
			let list = ports(f[0], name);
			let n = { out: word == 'tcp' ? 20 : 5, 'in': word == 'tcp' ? 10 : 3 };
			for (let kv in slice(f, 1)) {
				let p = match(kv, /^(out|in)=([0-9]+|all)$/);
				if (!p)
					die(name + ': cannot read "' + kv + '" in ' + line);
				n[p[1]] = p[2] == 'all' ? 'all' : +p[2];
			}
			if (n.out)
				push(st.post, { expr: word + ' dport { ' + list + ' }' + first_packets('original', n.out) });
			if (n['in'])
				push(st.pre, { expr: word + ' sport { ' + list + ' }' + first_packets('reply', n['in']) });
		}
		else if ((word == 'match' || word == 'match4') && rest != '') {
			// One expression, not a way to write further rules.
			if (match(rest, /[;"\\#]/))
				die(name + ': a match may not contain ; " # or \\');
			// It only selects. What happens to the packet is added here, and a
			// verdict in front of that would cut the LAN off from something.
			let verb = match(' ' + rest + ' ', /[ \t{:](accept|drop|reject|queue|return|jump|goto|continue|set|notrack|snat|dnat|masquerade|redirect|tproxy|dup|fwd|add|update|delete|vmap|map|flow)[ \t}]/);
			if (verb)
				die(name + ': a match only selects packets, "' + verb[1] + '" does not belong there');
			push(st.post, { expr: rest, v4: word == 'match4' });
		}
		else {
			die(name + ': cannot read "' + line + '"');
		}
	}

	if (!st.off && !length(st.args))
		die(name + ': there is nothing for nfqws2 to do in it');
	if (!st.off && !length(st.post))
		die(name + ': it does not say which traffic it is for (@tcp, @udp or @match)');
	return st;
}

let strategies = [];
for (let path in sort(glob(src + '/strategies/*.conf') ?? [])) {
	let name = match(path, /([^\/]+)\.conf$/)[1];
	let st = parse_strategy(path, name);
	if (!st.off)
		push(strategies, st);
}
if (!length(strategies))
	die('there is no zapret strategy to run');

// ---- lists ---------------------------------------------------------------------

// Everybody's own sites and those of the ready-made lists.
function routed(option, community) {
	let out = active_entries(uci.get('mirax', 'routing', option));
	uci.foreach('mirax', 'profile', function(s) {
		if (s.enabled != '0')
			push(out, ...active_entries(s[option]));
	});
	let names = active_entries(uci.get('mirax', 'routing', community));
	let all = length(names) ? geosite_lists() : {};
	for (let name in names)
		push(out, ...(all[geosite_code(name, all)] ?? []));
	return out;
}

// Two lists are not files but come from the routing settings.
const ROUTED = {
	// Sites meant for the VPN. As long as it is up they never leave the router
	// directly and this list matches nothing; when it is down, zapret at least
	// tries. Costs nothing either way.
	vpn: () => opt('cover_vpn', '1') == '1' ? routed('domain', 'community') : [],
	// Sites sent past the VPN, to be opened by zapret.
	direct: () => routed('zapret_domain', 'community_zapret')
};

function clean_host(s) {
	// ^ in front: this very name, without its subdomains.
	let exact = substr(s, 0, 1) == '^';
	let d = clean_domain(exact ? substr(s, 1) : s);
	return d == null ? null : (exact ? '^' : '') + d;
}

function clean_net(s) {
	if (index(s, ':') >= 0)
		return match(s, /^[0-9a-fA-F:.]+(\/[0-9]{1,3})?$/) ? s : null;
	return clean_subnet(s);
}

let lists = {};     // name -> 'host' | 'net'

function use_list(name, kind, st) {
	if (lists[name] && lists[name] != kind)
		die(st + ': list "' + name + '" is used both for names and for addresses');
	if (lists[name])
		return;
	lists[name] = kind;

	let raw = readfile(src + '/lists/' + name + '.txt');
	// Windows' Notepad starts a file with an invisible mark.
	if (raw != null && ord(raw, 0) == 0xef && ord(raw, 1) == 0xbb && ord(raw, 2) == 0xbf)
		raw = substr(raw, 3);
	let items;
	if (ROUTED[name])
		items = ROUTED[name]();
	else if (raw == null)
		die(st + ': there is no list "' + name + '"');
	else
		items = active_entries(split(raw, '\n'));

	let seen = {}, good = [];
	for (let item in items) {
		// People head the sections of a list like this, too.
		if (substr(item, 0, 2) == '//')
			continue;
		let v = (kind == 'net') ? clean_net(item) : clean_host(item);
		if (v == null)
			warn('mirax: list ' + name + ': "' + item + '" makes no sense, skipped\n');
		else if (!seen[v]) {
			seen[v] = true;
			push(good, v);
		}
	}
	// nfqws2 takes "all lists are empty" for "no list": every connection in
	// the house would be tampered with. Name something that does not exist.
	if (!length(good))
		push(good, kind == 'net' ? '192.0.2.1/32' : 'nothing.invalid');

	save(out + '/lists/' + name + '.txt', join('\n', good) + '\n');
}

// ---- command lines ----------------------------------------------------------------

function engine_file(rel) {
	// nfqws2 finds the .gz next to the name by itself.
	return access(engine + '/' + rel) || access(engine + '/' + rel + '.gz');
}

for (let i = 0; i < length(strategies); i++) {
	let st = strategies[i], args = [], blobs = {}, wanted = {};
	st.queue = QUEUE + i;

	for (let arg in st.args) {
		let m = match(arg, /^--(hostlist|ipset)[a-z-]*=\{lists\}\/([A-Za-z0-9_-]+)\.txt$/);
		if (m)
			use_list(m[2], m[1] == 'ipset' ? 'net' : 'host', st.name);
		else if (index(arg, '{lists}') >= 0)
			die(st.name + ': cannot use a list like this: ' + arg);
		arg = replace(arg, '{lists}', out + '/lists');

		if ((m = match(arg, /\{fake\}\/([A-Za-z0-9_.-]+)/)) != null) {
			let own = readfile(src + '/fake/' + m[1]);
			// Private to root where it is stored, and nfqws2 is not root.
			if (own != null)
				save(out + '/fake/' + m[1], own);
			else if (!engine_file('fake/' + m[1]))
				die(st.name + ': there is no file fake/' + m[1]);
			arg = replace(arg, '{fake}', own != null ? out + '/fake' : engine + '/fake');
		}
		if ((m = match(arg, /\{lua\}\/([A-Za-z0-9_.-]+)/)) != null) {
			if (!engine_file('lua/' + m[1]))
				die(st.name + ': there is no file lua/' + m[1]);
			arg = replace(arg, '{lua}', engine + '/lua');
		}

		// Ours to set; twice would be an error or a surprise.
		if (match(arg, /^--(qnum|user|uid|fwmark|daemon|pidfile|dry-run|intercept|chdir|writeable)(=|$)/))
			die(st.name + ': leave ' + arg + ' out, mirax sets that itself');

		if ((m = match(arg, /^--blob=([^:]+):/)) != null)
			blobs[m[1]] = true;
		else if ((m = match(arg, /^--lua-desync=.*[:]blob=([A-Za-z_][A-Za-z0-9_]*)(:|$)/)) != null)
			wanted[m[1]] = true;
		push(args, arg);
	}

	// nfqws2 only notices when the first packet needs it.
	for (let b in keys(wanted))
		if (!blobs[b] && substr(b, 0, 13) != 'fake_default_')
			warn('mirax: ' + st.name + ': blob "' + b + '" is not defined there\n');

	let base = [ '--user=daemon', '--fwmark=' + MARK, '--qnum=' + st.queue ];
	for (let lib in [ 'zapret-lib', 'zapret-antidpi', 'zapret-auto' ])
		if (engine_file('lua/' + lib + '.lua'))
			push(base, '--lua-init=@' + engine + '/lua/' + lib + '.lua');

	save(out + '/args/' + st.name, join('\n', [ ...base, ...args ]) + '\n');
}

if (!lists.direct && length(ROUTED.direct()))
	warn('mirax: no strategy uses {lists}/direct.txt, so the sites sent past the VPN go out as they are\n');

// ---- nft ----------------------------------------------------------------------------

let private4 = [ '10.0.0.0/8', '127.0.0.0/8', '169.254.0.0/16', '172.16.0.0/12', '192.168.0.0/16' ];
let custom = active_entries(uci.get('mirax', 'zapret', 'exclude'));
if (length(custom))
	private4 = filter(map(custom, s => clean_subnet(s)), s => s != null);

let set_elements = l => length(l) ? sprintf('\t\telements = { %s }\n', join(', ', l)) : '';

let nft = 'table inet mirax_zapret\ndelete table inet mirax_zapret\n\ntable inet mirax_zapret {\n';
nft += '\tset wanif {\n\t\ttype ifname\n' + set_elements(map(wan, i => '"' + i + '"')) + '\t}\n';
nft += '\tset private4 {\n\t\ttype ipv4_addr\n\t\tflags interval\n\t\tauto-merge\n' + set_elements(private4) + '\t}\n';
nft += '\tset private6 {\n\t\ttype ipv6_addr\n\t\tflags interval\n\t\telements = { ::1, fc00::/7, fe80::/10 }\n\t}\n';

function rules(dir) {
	let text = '';
	for (let st in strategies)
		for (let r in st[dir])
			for (let fam in (ipv6 && !r.v4) ? [ 'ipv4', 'ipv6' ] : [ 'ipv4' ])
				// bypass: with nobody listening the packet simply goes on.
				text += sprintf('\t\tmeta nfproto %s %s%s queue flags bypass to %d\n', fam, r.expr,
					dir == 'post' ? ' meta mark set meta mark | ' + MARK_POSTNAT + ' ct mark set ct mark | ' + MARK : '',
					st.queue);
	return text;
}

nft += '\n\tchain post {\n' + rules('post') + '\t}\n';
nft += '\tchain pre {\n' + rules('pre') + '\t}\n';

// After NAT, so that what nfqws2 sends itself carries the address the
// provider sees. The mark is on its own packets and on the VPN's tunnel.
nft += '\n\tchain post_hook {\n\t\ttype filter hook postrouting priority 101; policy accept;\n' +
	'\t\tmeta mark & ' + MARK + ' != 0 return\n' +
	'\t\toifname @wanif ip daddr != @private4 jump post\n' +
	(ipv6 ? '\t\toifname @wanif ip6 daddr != @private6 jump post\n' : '') + '\t}\n';

// Only replies to connections that went through a queue on the way out.
nft += '\tchain pre_hook {\n\t\ttype filter hook prerouting priority -101; policy accept;\n' +
	'\t\tiifname @wanif ct mark & ' + MARK + ' != 0 jump pre\n\t}\n';

// Fakes with a short TTL die on the way and the routers say so; the client
// must not hear about packets it never sent.
nft += '\tchain icmp_hook {\n\t\ttype filter hook prerouting priority -99; policy accept;\n' +
	'\t\ticmp type time-exceeded ct state invalid drop\n' +
	'\t\ticmp type time-exceeded ct mark & ' + MARK + ' != 0 drop\n' +
	(ipv6 ? '\t\ticmpv6 type time-exceeded ct mark & ' + MARK + ' != 0 drop\n' : '') + '\t}\n';

// What nfqws2 makes up fits no connection; conntrack would drop or rewrite it.
nft += '\tchain own_packets {\n\t\ttype filter hook output priority -401; policy accept;\n' +
	'\t\tmeta mark & ' + MARK + ' == 0 return\n' +
	'\t\tmeta mark & ' + MARK_POSTNAT + ' != 0 notrack\n' +
	'\t\tip frag-off & 0x1fff != 0 notrack\n' +
	'\t\texthdr frag exists notrack\n' +
	'\t\ttcp flags ! syn,rst,ack notrack\n\t}\n}\n';

save(out + '/table.nft', nft);
