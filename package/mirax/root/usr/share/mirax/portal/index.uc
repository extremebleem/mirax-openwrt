#!/usr/bin/ucode
// mirax: the per-profile routing page served on the local domain.
//
// One CGI serves every profile: the Host header decides which one, so
// alice.mirax.cfg and bob.mirax.cfg each edit only their own lists without
// anyone opening the router admin panel.
'use strict';

import { open, stdin, popen } from 'fs';
import { cursor } from 'uci';
import { active_entries, clean_domain, clean_subnet, parse_query } from 'mirax';

const APPLY = '/usr/bin/mirax';

let uci = cursor();
uci.load('mirax');

function opt(section, name, fallback) {
	let v = uci.get('mirax', section, name);
	return (v == null || v == '') ? fallback : v;
}

const DOMAIN = lc(opt('main', 'portal_domain', 'mirax.cfg'));
const PORT   = opt('main', 'portal_port', '80');
const VPN_ON = opt('main', 'enabled', '0') == '1';

// ---- tiny HTTP helpers ------------------------------------------------------

function esc(s) {
	s = '' + (s ?? '');
	s = replace(s, /&/g, '&amp;');
	s = replace(s, /</g, '&lt;');
	s = replace(s, />/g, '&gt;');
	s = replace(s, /"/g, '&quot;');
	return s;
}

function send(status, body) {
	printf('Status: %s\r\n', status);
	printf('Content-Type: text/html; charset=utf-8\r\n');
	printf('X-Frame-Options: DENY\r\n');
	printf('Cache-Control: no-store\r\n\r\n%s', body);
	exit(0);
}

function redirect(to) {
	printf('Status: 303 See Other\r\nLocation: %s\r\n\r\n', to);
	exit(0);
}

// ---- profile resolution -----------------------------------------------------

function hostname() {
	return lc(replace(getenv('HTTP_HOST') ?? '', /:[0-9]*$/, ''));
}

function profile_from_host() {
	let host = hostname(), suffix = '.' + DOMAIN;
	if (length(host) > length(suffix) && substr(host, -length(suffix)) == suffix)
		return substr(host, 0, length(host) - length(suffix));

	return null;
}

// UCI has no dashes in section names and DNS no underscores, so my_pc is
// served as my-pc. Host names have no case, sections do.
function host_of(section) {
	return lc(replace(section, /_/g, '-'));
}

function profile_ids() {
	let ids = [];
	uci.foreach('mirax', 'profile', function(s) { push(ids, s['.name']); });
	return ids;
}

function url_of(section) {
	return 'http://' + host_of(section) + '.' + DOMAIN + (PORT == '80' ? '' : ':' + PORT) + '/';
}

function list_of(id, option) {
	let v = uci.get('mirax', id, option);
	if (v == null || v == '')
		return '';
	return join('\n', (type(v) == 'array') ? v : [ v ]);
}

function lines_of(text) {
	return filter(map(split(text ?? '', '\n'), l => trim(l)), l => l != '');
}

function save_list(id, option, text) {
	let lines = lines_of(text);
	if (length(lines))
		uci.set('mirax', id, option, lines);
	else
		uci.delete('mirax', id, option);
}

// ---- pages ------------------------------------------------------------------

const CSS = '
:root { color-scheme:light dark; --bg:#f5f6f8; --card:#fff; --text:#1d2126; --dim:#646c76;
        --line:#d5d9df; --accent:#1f7a4d; --ok:#e3f4ea; --bad:#fbe6e4; --bad-line:#d2463c }
@media (prefers-color-scheme:dark) { :root { --bg:#15171a; --card:#1e2125; --text:#e8eaed;
        --dim:#9aa2ac; --line:#363b42; --accent:#2a8f5c; --ok:#17352a; --bad:#41211f } }
* { box-sizing:border-box }
body { margin:0; padding:1.5rem 1rem; font:16px/1.5 system-ui,sans-serif; background:var(--bg); color:var(--text) }
main { max-width:40rem; margin:0 auto }
h1 { font-size:1.6rem; line-height:1.25; margin:0; overflow-wrap:anywhere }
.dim { color:var(--dim) } .small { font-size:.9rem }
header { margin-bottom:1.25rem } header p { margin:.25rem 0 0 }
label { display:block; font-weight:600; margin-top:1.25rem }
label + p { margin:.15rem 0 .5rem }
textarea { display:block; width:100%; min-height:12rem; padding:.7rem .8rem; border-radius:8px;
           border:1px solid var(--line); background:var(--card); color:inherit;
           font:15px/1.6 ui-monospace,Menlo,Consolas,monospace; resize:vertical }
textarea.short { min-height:5rem }
:focus-visible { outline:2px solid var(--accent); outline-offset:1px }
button { margin-top:1.25rem; padding:.75rem 1.5rem; border:0; border-radius:8px; background:var(--accent);
         color:#fff; font:600 1rem/1.3 system-ui,sans-serif; cursor:pointer }
button:disabled { opacity:.6; cursor:default }
@media (max-width:30rem) { button { width:100% } }
.note { padding:.7rem .9rem; border-radius:8px; margin-bottom:1.25rem; overflow-wrap:anywhere }
.ok { background:var(--ok) } .err { background:var(--bad); border-left:4px solid var(--bad-line) }
details { margin-top:1.25rem } summary { cursor:pointer; font-weight:600 }
ul.links { list-style:none; padding:0 } ul.links a { display:block; padding:.8rem 1rem; margin-bottom:.5rem;
  border:1px solid var(--line); border-radius:8px; background:var(--card); color:inherit; text-decoration:none }
ul.links a:hover { border-color:var(--accent) } ul.links b { display:block }
';

function page(title, inner) {
	return '<!DOCTYPE html><html lang="ru"><head><meta charset="utf-8">' +
	       '<meta name="viewport" content="width=device-width,initial-scale=1">' +
	       '<title>' + esc(title) + '</title><style>' + CSS + '</style></head>' +
	       '<body><main>' + inner + '</main></body></html>';
}

function index_page() {
	let items = join('', map(profile_ids(), id => sprintf(
		'<li><a href="%s"><b>%s</b><span class="dim small">%s</span></a></li>',
		esc(url_of(id)), esc(opt(id, 'name', id)), esc(host_of(id) + '.' + DOMAIN))));

	return '<header><h1>Личные списки сайтов</h1><p class="dim">' +
		(items == ''
			? 'Пока ни одного нет. Их создают в панели роутера: Mirax, раздел «Маршрутизация».</p></header>'
			: 'Выберите свой.</p></header><ul class="links">' + items + '</ul>');
}

function edit_page(id, note, form) {
	let domain = form ? form.domain : list_of(id, 'domain');
	let subnet = form ? form.subnet : list_of(id, 'subnet');
	let name = opt(id, 'name', id);

	return page(name + ', сайты через VPN',
		sprintf('<header><h1>%s</h1><p class="dim">Сайты, которые открываются через VPN. ' +
		        'Списки других людей это не меняет.</p></header>', esc(name)) +
		(note ?? '') +
		(VPN_ON ? '' : '<div class="note err">Сейчас VPN на роутере выключен. Список сохранится и заработает, когда его включат.</div>') +
		'<form method="post" onsubmit="this.querySelector(\'button\').disabled=true">' +
		'<label for="domain">Сайты</label>' +
		'<p class="dim small">По одному в строке, можно вставить ссылку целиком. ' +
		'Чтобы временно отключить сайт, поставьте перед ним #.</p>' +
		sprintf('<textarea id="domain" name="domain" spellcheck="false" autocapitalize="off" ' +
		        'autocomplete="off" placeholder="example.com">\n%s</textarea>', esc(domain)) +
		sprintf('<details%s><summary>IP-адреса и подсети</summary>', trim(subnet ?? '') != '' ? ' open' : '') +
		'<label for="subnet" class="small">Адреса через VPN</label>' +
		'<p class="dim small">Если у сервиса нет имени, например 203.0.113.0/24.</p>' +
		sprintf('<textarea id="subnet" name="subnet" class="short" spellcheck="false" ' +
		        'autocomplete="off" placeholder="203.0.113.0/24">\n%s</textarea></details>', esc(subnet)) +
		'<button type="submit">Сохранить</button></form>');
}

// ---- request ----------------------------------------------------------------

let wanted = profile_from_host();

if (wanted == null || wanted == 'www')
	send('200 OK', page('Mirax', index_page()));

let id = filter(profile_ids(), s => host_of(s) == wanted)[0];

if (!id)
	send('404 Not Found', page('Нет такой страницы',
		sprintf('<div class="note err">Списка «%s» нет.</div>', esc(wanted)) + index_page()));

if ((getenv('REQUEST_METHOD') ?? 'GET') != 'POST') {
	let saved = index(getenv('QUERY_STRING') ?? '', 'saved=1') >= 0;
	send('200 OK', edit_page(id, saved
		? '<div class="note ok">Сохранено. Заработает через несколько секунд.</div>'
		: null));
}

// --- save ---

// There is no password here, so at least make sure the form was ours: any
// site open in somebody's browser could otherwise post to this address.
// Browsers always say where a cross-site POST comes from.
let origin = getenv('HTTP_ORIGIN') || getenv('HTTP_REFERER');
if (origin) {
	let m = match(lc(origin), /^https?:\/\/([^\/:]+)/);
	if (!m || m[1] != hostname())
		send('403 Forbidden', edit_page(id,
			'<div class="note err">Запрос пришёл с чужого сайта, ничего не изменено.</div>'));
}

let len = +(getenv('CONTENT_LENGTH') ?? '0');
if (!(len > 0) || len > 256 * 1024)
	send('400 Bad Request', edit_page(id, '<div class="note err">Список слишком большой, не сохранён.</div>'));

let form = parse_query(stdin.read(len) ?? '', true);

// A form always sends both fields; without them this is not our form, and
// treating a missing field as an empty one would wipe the list.
if (form.domain == null || form.subnet == null)
	send('400 Bad Request', edit_page(id, '<div class="note err">Запрос пришёл не полностью, ничего не изменено.</div>'));

let wrong = [
	...filter(active_entries(lines_of(form.domain)), s => clean_domain(s) == null),
	...filter(active_entries(lines_of(form.subnet)), s => clean_subnet(s) == null)
];
if (length(wrong))
	send('422 Unprocessable Entity', edit_page(id,
		'<div class="note err">Не сохранено. Эти строки не похожи на адрес: <b>' +
		esc(join(', ', slice(wrong, 0, 5))) + '</b></div>', form));

// Somebody else may be saving their list this very moment. One at a time, and
// starting from what the file says now, not from what it said a second ago.
let lock = open('/var/lock/mirax-uci.lock', 'w');
lock?.lock('x');
uci.unload('mirax');
uci.load('mirax');

save_list(id, 'domain', form.domain);
save_list(id, 'subnet', form.subnet);
uci.commit('mirax');
lock?.close();

// Rebuilding the config takes a few seconds; do it without holding the page.
let proc = popen(sprintf('setsid %s apply </dev/null >/dev/null 2>&1 &', APPLY));
if (proc)
	proc.close();

redirect('/?saved=1');
