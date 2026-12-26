// mirax: code shared by the config generators, the rpcd backend, the portal
// and the shell helpers. Share links, list entries and engine settings are
// interpreted here and nowhere else, so every reader agrees on what they mean.
'use strict';

import { readfile, stat } from 'fs';

export const NODES_FILE   = '/etc/mirax/nodes.txt';
export const CATALOG_FILE = '/usr/share/mirax/catalog.json';
export const GEOSITE_FILE = '/etc/mirax/assets/geosite.dat';

function hexval(c) {
	if (c >= 48 && c <= 57)  return c - 48;
	if (c >= 97 && c <= 102) return c - 87;
	if (c >= 65 && c <= 70)  return c - 55;
	return -1;
}

// `plus` turns "+" into a space: right for a query string or a form body,
// wrong for the name after the #, where a plus is just a plus.
export function urldecode(s, plus) {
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
		out += (plus && c == '+') ? ' ' : c;
	}
	return out;
};

export function parse_query(q, plus) {
	let params = {};
	for (let pair in split(q ?? '', '&')) {
		if (pair == '')
			continue;
		let eq = index(pair, '=');
		if (eq < 0)
			params[urldecode(pair, plus)] = '';
		else
			params[urldecode(substr(pair, 0, eq), plus)] = urldecode(substr(pair, eq + 1), plus);
	}
	return params;
};

// <scheme>://<id>@<host>:<port>[/]?<params>#<name>, host possibly a [v6].
// Values in the query keep their "+": keys and paths are base64 or literal
// text there, never form-encoded.
export function parse_uri(line) {
	let m = match(line, /^([a-z0-9]+):\/\/([^@\/?#]+)@(\[[0-9A-Fa-f:.]+\]|[^:\/?#\[]+):([0-9]+)\/?(\?[^#]*)?(#.*)?$/);
	if (!m)
		return null;

	let port = +m[4];
	if (port < 1 || port > 65535)
		return null;

	let tag = m[6] ? trim(urldecode(substr(m[6], 1))) : '';

	return {
		scheme: m[1],
		id:     urldecode(m[2]),
		server: (substr(m[3], 0, 1) == '[') ? substr(m[3], 1, length(m[3]) - 2) : m[3],
		port:   port,
		params: parse_query(m[5] ? substr(m[5], 1) : ''),
		// Tags end up in tab-separated tables and in UCI, one per line.
		tag:    replace(tag != '' ? tag : (m[3] + ':' + m[4]), /[\t\r\n]+/g, ' ')
	};
};

// Every line of the cached subscription. Lines nobody can parse come back
// with `error` set, so the UI can say so instead of silently dropping them.
// Names repeat in some subscriptions; the later ones get a number, because
// the name is what a node is selected by.
export function read_nodes(path) {
	let seen = {}, out = [];

	for (let line in split(readfile(path ?? NODES_FILE) ?? '', '\n')) {
		line = trim(line);
		if (line == '' || substr(line, 0, 1) == '#')
			continue;

		let n = parse_uri(line);
		if (!n) {
			push(out, { tag: substr(line, 0, 40), scheme: '?', server: '', port: 0,
			            params: {}, error: true });
			continue;
		}

		let base = n.tag;
		while (seen[n.tag])
			n.tag = sprintf('%s (%d)', base, ++seen[base]);
		seen[n.tag] = 1;
		push(out, n);
	}
	return out;
};

const TRANSPORTS = { tcp: true, raw: true, ws: true, grpc: true,
                     httpupgrade: true, xhttp: true, splithttp: true };

// Why a node cannot be used, or null when it can.
export function unsupported_reason(n) {
	if (n.error)
		return 'строка не разобрана';

	switch (n.scheme) {
	case 'vless':
		let net = n.params.type || 'tcp';
		return TRANSPORTS[net] ? null : 'транспорт ' + net + ' не поддерживается';
	case 'hy2':
	case 'hysteria':
	case 'hysteria2':
		return 'протокол hysteria2 не поддерживается';
	case 'vmess':
	case 'trojan':
	case 'ss':
		return 'протокол ' + n.scheme + ' пока не реализован';
	default:
		return 'неизвестный протокол ' + n.scheme;
	}
};

export function usable_nodes(path) {
	return filter(read_nodes(path), n => unsupported_reason(n) == null);
};

export function find_node(nodes, tag) {
	for (let n in nodes)
		if (n.tag == tag)
			return n;
	return null;
};

function stream_settings(n) {
	let p = n.params;
	let net = p.type || 'tcp';
	let ss = { network: net };

	if (p.security == 'reality') {
		ss.security = 'reality';
		ss.realitySettings = {
			serverName:  p.sni || '',
			publicKey:   p.pbk || '',
			shortId:     p.sid || '',
			fingerprint: p.fp  || 'chrome',
			spiderX:     p.spx || '/'
		};
	}
	else if (p.security == 'tls') {
		ss.security = 'tls';
		ss.tlsSettings = { serverName: p.sni || p.host || n.server };
		if (p.fp)
			ss.tlsSettings.fingerprint = p.fp;
		if (p.alpn)
			ss.tlsSettings.alpn = split(p.alpn, ',');
	}

	switch (net) {
	case 'ws':
		ss.wsSettings = { path: p.path || '/' };
		if (p.host)
			ss.wsSettings.host = p.host;
		break;
	case 'httpupgrade':
		ss.httpupgradeSettings = { path: p.path || '/', host: p.host || '' };
		break;
	case 'xhttp':
	case 'splithttp':
		ss.network = 'xhttp';
		ss.xhttpSettings = { path: p.path || '/', host: p.host || '', mode: p.mode || 'auto' };
		break;
	case 'grpc':
		ss.grpcSettings = { serviceName: p.serviceName || '',
		                    authority: p.authority || '',
		                    multiMode: p.mode == 'multi' };
		break;
	}

	return ss;
}

export function to_outbound(n, tag) {
	return {
		tag: tag,
		protocol: 'vless',
		settings: {
			vnext: [ {
				address: n.server,
				port: n.port,
				users: [ {
					id: n.id,
					encryption: n.params.encryption || 'none',
					flow: n.params.flow || '',
					level: 0
				} ]
			} ]
		},
		streamSettings: stream_settings(n)
	};
};

// ---- hand-edited lists -------------------------------------------------------

// UCI list or single value -> array of trimmed, uncommented entries.
export function active_entries(v) {
	if (v == null || v == '')
		return [];

	let out = [];
	for (let item in (type(v) == 'array') ? v : [ v ]) {
		item = trim('' + item);
		// A comment may also follow the entry on the same line.
		item = trim(replace(item, /(^|[ \t])#.*$/, ''));
		if (item != '')
			push(out, item);
	}
	return out;
};

// People paste addresses from the browser bar. Accept what they mean -
// "https://Example.com/page", "*.example.com" - and return the bare domain,
// or null when there is no domain in it.
export function clean_domain(s) {
	s = trim('' + s);
	s = replace(s, /^[A-Za-z][A-Za-z0-9+.-]*:\/\//, '');
	s = replace(s, /[\/?#].*$/, '');
	s = replace(s, /^[^@]*@/, '');
	s = replace(s, /:[0-9]+$/, '');
	s = replace(s, /^(\*?\.)+/, '');
	s = replace(s, /\.+$/, '');

	// ucode's lc() leaves non-ASCII alone, which is what we want: an
	// internationalised name has to be entered in its xn-- form.
	s = lc(s);
	if (length(s) > 253 || !match(s, /^[a-z0-9_]([a-z0-9_-]*[a-z0-9_])?(\.[a-z0-9_]([a-z0-9_-]*[a-z0-9_])?)*$/))
		return null;
	// An address belongs in the subnet list.
	if (match(s, /^[0-9.]+$/))
		return null;
	return s;
};

// "203.0.113.7" or "203.0.113.0/24"; only IPv4 goes through the tunnel.
export function clean_subnet(s) {
	s = trim('' + s);
	let m = match(s, /^([0-9]+)\.([0-9]+)\.([0-9]+)\.([0-9]+)(\/([0-9]+))?$/);
	if (!m)
		return null;
	for (let i = 1; i <= 4; i++)
		// No leading zeros: some read those as octal, Xray refuses them.
		if (!match(m[i], /^(0|[1-9][0-9]?[0-9]?)$/) || +m[i] > 255)
			return null;
	if (m[6] != null && (!match(m[6], /^(0|[1-9][0-9]?)$/) || +m[6] > 32))
		return null;
	return s;
};

export function file_size(path) {
	return stat(path)?.size ?? 0;
};
