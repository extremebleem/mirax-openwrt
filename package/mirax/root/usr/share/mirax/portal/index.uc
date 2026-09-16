#!/usr/bin/ucode
// mirax: the per-profile routing page served on the local domain.
//
// One CGI serves every profile: the Host header decides which one, so
// alice.mirax.cfg and bob.mirax.cfg each edit only their own lists without
// anyone opening the router admin panel.
'use strict';

import { readfile, stdin, popen } from 'fs';
import { cursor } from 'uci';

const APPLY = '/usr/bin/mirax';

let uci = cursor();
uci.load('mirax');

function opt(section, name, fallback) {
	let v = uci.get('mirax', section, name);
	return (v == null || v == '') ? fallback : v;
}

const DOMAIN = opt('main', 'portal_domain', 'mirax.cfg');

// ---- tiny HTTP helpers ------------------------------------------------------

function esc(s) {
	s = '' + (s ?? '');
	s = replace(s, /&/g, '&amp;');
	s = replace(s, /</g, '&lt;');
	s = replace(s, />/g, '&gt;');
	s = replace(s, /"/g, '&quot;');
	return s;
}

function urldecode(s) {
	let out = '';
	for (let i = 0; i < length(s); i++) {
		let c = substr(s, i, 1);
		if (c == '+') { out += ' '; continue; }
		if (c == '%' && i + 2 < length(s)) {
			let v = 0, bad = 0;
			for (let k = 1; k <= 2; k++) {
				let d = ord(s, i + k);
				if (d >= 48 && d <= 57) v = v * 16 + d - 48;
				else if (d >= 97 && d <= 102) v = v * 16 + d - 87;
				else if (d >= 65 && d <= 70) v = v * 16 + d - 55;
				else bad = 1;
			}
			if (!bad) { out += chr(v); i += 2; continue; }
		}
		out += c;
	}
	return out;
}

function parse_form(body) {
	let form = {};
	for (let pair in split(body, '&')) {
		if (pair == '') continue;
		let eq = index(pair, '=');
		if (eq < 0) continue;
		form[urldecode(substr(pair, 0, eq))] = urldecode(substr(pair, eq + 1));
	}
	return form;
}

function send(status, body) {
	printf('Status: %s\r\n', status);
	printf('Content-Type: text/html; charset=utf-8\r\n');
	printf('Cache-Control: no-store\r\n\r\n%s', body);
	exit(0);
}

function redirect(to) {
	printf('Status: 303 See Other\r\nLocation: %s\r\n\r\n', to);
	exit(0);
}

// ---- profile resolution -----------------------------------------------------

function profile_from_host() {
	let host = getenv('HTTP_HOST') ?? '';
	host = lc(replace(host, /:.*$/, ''));

	let suffix = '.' + DOMAIN;
	if (length(host) > length(suffix) && substr(host, -length(suffix)) == suffix)
		return substr(host, 0, length(host) - length(suffix));

	return null;
}

function has(arr, needle) {
	for (let item in arr)
		if (item == needle)
			return true;
	return false;
}

function profile_ids() {
	let ids = [];
	uci.foreach('mirax', 'profile', function(s) { push(ids, s['.name']); });
	return ids;
}

function list_of(id, option) {
	let v = uci.get('mirax', id, option);
	if (v == null || v == '')
		return '';
	return join('\n', (type(v) == 'array') ? v : [ v ]);
}

function save_list(id, option, text) {
	let lines = [];
	for (let line in split(text ?? '', /\r?\n/)) {
		line = trim(line);
		if (line != '')
			push(lines, line);
	}

	if (length(lines))
		uci.set('mirax', id, option, lines);
	else
		uci.delete('mirax', id, option);
}

// ---- pages ------------------------------------------------------------------

const CSS = '
:root { color-scheme: dark light }
* { box-sizing: border-box }
body { margin:0; padding:1.5rem; font:15px/1.5 system-ui,sans-serif;
       background:#1b1d21; color:#e6e6e6 }
main { max-width:52rem; margin:0 auto }
h1 { font-size:1.4rem; margin:0 0 .2rem }
.sub { opacity:.65; margin:0 0 1.5rem }
label { display:block; font-weight:600; margin:1.2rem 0 .3rem }
.hint { font-weight:400; opacity:.6; font-size:.9em; margin:.2rem 0 .4rem }
textarea { width:100%; min-height:11rem; padding:.6rem; border-radius:6px;
           border:1px solid #3a3d44; background:#141619; color:#e6e6e6;
           font:13px/1.5 ui-monospace,monospace; resize:vertical }
button { padding:.55rem 1.1rem; border-radius:6px; border:1px solid #2f6f4f;
         background:#23543d; color:#e6ffe6; font-size:1rem; cursor:pointer }
button:hover { background:#2d6b4d }
.ok  { background:#1d4433; border:1px solid #2f6f4f; padding:.6rem .8rem;
       border-radius:6px; margin-bottom:1rem }
.err { background:#4a2222; border:1px solid #7a3636; padding:.6rem .8rem;
       border-radius:6px; margin-bottom:1rem }
ul { padding-left:1.2rem } a { color:#6fb3ff }
footer { margin-top:2rem; opacity:.5; font-size:.85em }
';

function page(title, inner) {
	return '<!DOCTYPE html><html lang="ru"><head><meta charset="utf-8">' +
	       '<meta name="viewport" content="width=device-width,initial-scale=1">' +
	       '<title>' + esc(title) + '</title><style>' + CSS + '</style></head>' +
	       '<body><main>' + inner + '</main></body></html>';
}

function index_page(note) {
	let items = '';
	for (let id in profile_ids())
		items += sprintf('<li><a href="http://%s.%s/">%s.%s</a> — %s</li>',
		                 esc(id), esc(DOMAIN), esc(id), esc(DOMAIN),
		                 esc(opt(id, 'name', id)));

	if (items == '')
		items = '<li>Профилей пока нет. Создайте их в LuCI: Сервисы → Mirax → Маршрутизация.</li>';

	return page('Mirax', (note ?? '') +
		'<h1>Mirax</h1><p class="sub">Личные списки маршрутизации</p>' +
		'<p>Откройте страницу своего профиля:</p><ul>' + items + '</ul>');
}

function edit_page(id, note) {
	return page(opt(id, 'name', id) + ' — Mirax',
		(note ?? '') +
		sprintf('<h1>%s</h1><p class="sub">%s.%s — свой список, чужие не затрагивает</p>',
		        esc(opt(id, 'name', id)), esc(id), esc(DOMAIN)) +
		'<form method="post">' +
		'<label for="domain">Домены через VPN</label>' +
		'<p class="hint">По одному в строке, вместе с поддоменами. ' +
		'Строка, начинающаяся с #, не применяется — так запись можно ' +
		'отключить, не удаляя.</p>' +
		sprintf('<textarea id="domain" name="domain" spellcheck="false" ' +
		        'placeholder="example.com">%s</textarea>',
		        esc(list_of(id, 'domain'))) +
		'<label for="subnet">Подсети через VPN</label>' +
		'<p class="hint">Диапазоны вида 203.0.113.0/24, если нужен адрес, а не домен.</p>' +
		sprintf('<textarea id="subnet" name="subnet" spellcheck="false" ' +
		        'placeholder="203.0.113.0/24">%s</textarea>',
		        esc(list_of(id, 'subnet'))) +
		'<p style="margin-top:1.2rem"><button type="submit">Сохранить и применить</button></p>' +
		'</form>' +
		'<footer>Изменения применяются сразу: Mirax пересобирает конфиг и ' +
		'перезапускает Xray. Соединения на несколько секунд прервутся.</footer>');
}

// ---- request ----------------------------------------------------------------

let id = profile_from_host();

if (id == null || id == 'www')
	send('200 OK', index_page());

if (!has(profile_ids(), id))
	send('404 Not Found', page('Нет такого профиля',
		sprintf('<div class="err">Профиля <b>%s</b> не существует.</div>', esc(id)) +
		index_page()));

if ((getenv('REQUEST_METHOD') ?? 'GET') != 'POST') {
	let saved = index(getenv('QUERY_STRING') ?? '', 'saved=1') >= 0;
	send('200 OK', edit_page(id, saved
		? '<div class="ok">Сохранено. Конфиг пересобирается.</div>'
		: null));
}

// --- save ---
let len = +(getenv('CONTENT_LENGTH') ?? '0');
if (len <= 0 || len > 256 * 1024)
	send('400 Bad Request', edit_page(id, '<div class="err">Пустой или слишком большой запрос.</div>'));

let body = stdin.read(len) ?? '';
let form = parse_form(body);

save_list(id, 'domain', form.domain);
save_list(id, 'subnet', form.subnet);
uci.commit('mirax');

// Rebuilding the config takes a few seconds; do it without holding the page.
let proc = popen(sprintf('(%s apply >/dev/null 2>&1 &) >/dev/null 2>&1', APPLY));
if (proc)
	proc.close();

redirect('/?saved=1');
