#!/usr/bin/ucode
// mirax: the per-profile routing page served on the local domain.
//
// One CGI serves every profile: the Host header decides which one, so
// alice.mirax.cfg and bob.mirax.cfg each edit only their own lists without
// anyone opening the router admin panel.
'use strict';

import { open, readfile, stdin, popen } from 'fs';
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
const ZAPRET_ON = opt('zapret', 'enabled', '0') == '1';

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

// Both go into the page itself, so a browser never mixes a new page with an
// old script.
const HERE = '/usr/share/mirax/portal/';

function page(title, inner, wide) {
	return '<!DOCTYPE html><html lang="ru"><head><meta charset="utf-8">' +
	       '<meta name="viewport" content="width=device-width,initial-scale=1">' +
	       '<title>' + esc(title) + '</title><style>' + (readfile(HERE + 'page.css') ?? '') + '</style></head>' +
	       '<body><main' + (wide ? '' : ' class="narrow"') + '>' + inner + '</main></body></html>';
}

function index_page() {
	let items = join('', map(profile_ids(), id => sprintf(
		'<li><a href="%s"><b>%s</b><span class="dim small">%s</span></a></li>',
		esc(url_of(id)), esc(opt(id, 'name', id)), esc(host_of(id) + '.' + DOMAIN))));

	return '<h1>Личные списки сайтов</h1><p class="dim">' +
		(items == ''
			? 'Пока ни одного нет. Их создают в панели роутера: Mirax, раздел «Маршрутизация».</p>'
			: 'Выберите свой.</p><ul class="links">' + items + '</ul>');
}

function field(name, title, about, text) {
	return sprintf('<div><label for="%s">%s</label><p class="dim small">%s</p>' +
		'<textarea id="%s" name="%s" spellcheck="false" autocapitalize="off" autocomplete="off">\n%s</textarea></div>',
		name, title, about, name, name, esc(text));
}

function state(name, on) {
	return '<span class="state' + (on ? '' : ' off') + '">' + name + (on ? ' включён' : ' выключен') + '</span>';
}

// What arrives is a plain form with the lists as text, which works without
// scripts. page.js puts them on the page as one list and writes them back into
// the form to save.
function edit_page(id, note, form) {
	let domain = form ? form.domain : list_of(id, 'domain');
	let zapret = form?.zapret ?? list_of(id, 'zapret_domain');
	let subnet = form ? form.subnet : list_of(id, 'subnet');
	let name = opt(id, 'name', id);

	return page(name + ', мои сайты',
		'<script>document.documentElement.className="js"</script>' +
		sprintf('<header><h1>%s</h1>', esc(name)) + state('Zapret', ZAPRET_ON) + state('VPN', VPN_ON) + '</header>' +
		(ZAPRET_ON ? '' : '<div class="note err">Пока Zapret на роутере выключен, его сайты идут через VPN.</div>') +
		(VPN_ON ? '' : '<div class="note err">VPN на роутере выключен. Его сайты заработают, когда его включат.</div>') +
		'<div id="note" role="status"' + (note ? '>' + note : ' hidden>') + '</div>' +

		'<div id="shell" hidden><div id="app"><form id="adder" class="add">' +
		'<input id="find" type="text" inputmode="url" placeholder="Найти или добавить сайт" aria-label="Найти или добавить сайт" ' +
		'aria-describedby="hint" autocapitalize="off" autocomplete="off" spellcheck="false">' +
		'<div class="seg" role="group" aria-label="Как открывать новый сайт"><button type="button" class="zap" value="zapret">Zapret</button>' +
		'<button type="button" class="vpn" value="vpn">VPN</button></div>' +
		'<button id="go" class="go">Добавить</button></form><p id="hint" class="hint dim small" aria-live="polite"></p></div>' +
		'<div id="tabs" class="tabs" role="group" aria-label="Что показать"><button type="button" id="text" class="text"></button></div>' +
		'<div id="groups" class="groups"></div></div>' +

		'<form id="lists" method="post"><p class="dim small">По одному сайту в строке. Строка с # впереди выключена, ' +
		'а если в ней не адрес, она станет заголовком группы.</p><div class="lists">' +
		field('zapret', 'Через Zapret', 'Провайдер замедляет или блокирует сайт. Работает без VPN.', zapret) +
		field('domain', 'Через VPN', 'Сайт сам не пускает из России или не открылся через Zapret.', domain) +
		field('subnet', 'IP-адреса через VPN', 'Если у сервиса нет имени, например 203.0.113.0/24.', subnet) +
		'</div><button class="go plain">Сохранить</button></form>' +

		'<div id="save" class="save" hidden><span id="count" aria-live="polite"></span>' +
		'<button type="button" id="undo" class="undo">Отменить</button><button type="button" id="ok" class="go">Сохранить</button></div>' +
		'<script>' + (readfile(HERE + 'page.js') ?? '') + '</script>', true);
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

// A form always sends its fields; without them this is not our form, and
// treating a missing field as an empty one would wipe the list. A page opened
// before an update has no field for zapret: that list then stays as it is.
if (form.domain == null || form.subnet == null)
	send('400 Bad Request', edit_page(id, '<div class="note err">Запрос пришёл не полностью, ничего не изменено.</div>'));

let wrong = [
	...filter(active_entries(lines_of(form.domain)), s => clean_domain(s) == null),
	...filter(active_entries(lines_of(form.zapret)), s => clean_domain(s) == null),
	...filter(active_entries(lines_of(form.subnet)), s => clean_subnet(s) == null)
];
if (length(wrong))
	send('422 Unprocessable Entity', edit_page(id,
		'<div class="note err">Не сохранено. Эти строки не похожи на адрес: <b>' +
		esc(join(', ', slice(wrong, 0, 5))) + '</b></div>', form));

// In both lists zapret would win and the other entry would do nothing.
let vpn = {};
for (let s in active_entries(lines_of(form.domain)))
	vpn[clean_domain(s)] = true;
let twice = filter(map(active_entries(lines_of(form.zapret)), clean_domain), s => vpn[s]);
if (length(twice))
	send('422 Unprocessable Entity', edit_page(id,
		'<div class="note err">Не сохранено. Эти сайты есть в обоих списках, оставьте каждый в одном: <b>' +
		esc(join(', ', slice(twice, 0, 5))) + '</b></div>', form));

// Somebody else may be saving their list this very moment. One at a time, and
// starting from what the file says now, not from what it said a second ago.
let lock = open('/var/lock/mirax-uci.lock', 'w');
lock?.lock('x');
uci.unload('mirax');
uci.load('mirax');

save_list(id, 'domain', form.domain);
if (form.zapret != null)
	save_list(id, 'zapret_domain', form.zapret);
save_list(id, 'subnet', form.subnet);
uci.commit('mirax');
lock?.close();

// Rebuilding the config takes a few seconds; do it without holding the page.
let proc = popen(sprintf('setsid %s apply </dev/null >/dev/null 2>&1 &', APPLY));
if (proc)
	proc.close();

redirect('/?saved=1');
