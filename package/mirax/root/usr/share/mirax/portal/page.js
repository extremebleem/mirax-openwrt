// The personal page: the three lists of the form as one, with a search. What is
// kept and sent are still the lines of the form, comments included: a comment
// that is a site is a site switched off, any other is the title of a group.
(function() {
'use strict';

var form = document.getElementById('lists'), app = document.getElementById('app');
var FIELDS = { zapret: form.elements.zapret, vpn: form.elements.domain, ip: form.elements.subnet };
var NAMES = { zapret: 'Zapret', vpn: 'VPN', ip: 'VPN' };
var IPS = '\u0000ip';
var $ = function(id) { return document.getElementById(id); };
var find = $('find'), hint = $('hint'), groups = $('groups'), bar = $('save'), tabs = $('tabs');

// ---- reading and writing the lists ----------------------------------------------

// Reads a name the way the router does (clean_domain in mirax.uc).
function domain(s) {
	s = s.trim().replace(/^[a-z][a-z0-9+.-]*:\/\//i, '').replace(/[\/?#].*$/, '').replace(/^[^@]*@/, '')
		.replace(/:\d+$/, '').replace(/^(\*?\.)+/, '').replace(/\.+$/, '').toLowerCase();
	if (/[^ -~]/.test(s)) {
		try { s = new URL('http://' + s).hostname; } catch (e) { return null; }
	}
	return (!s || /^[\d.]+$/.test(s) ||
		!/^[a-z0-9_]([a-z0-9_-]*[a-z0-9_])?(\.[a-z0-9_]([a-z0-9_-]*[a-z0-9_])?)*$/.test(s)) ? null : s;
}

function subnet(s) {
	var m = s.trim().match(/^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})(?:\/(\d{1,2}))?$/);
	return m && m.slice(1, 5).every(function(n) { return +n < 256 && String(+n) == n; }) &&
		(m[5] == null || (+m[5] < 33 && String(+m[5]) == m[5])) ? s.trim() : null;
}

function parse(texts) {
	var items = [], titles = [];
	Object.keys(FIELDS).forEach(function(route) {
		var group = route == 'ip' ? IPS : '';
		texts[route].split(/\r?\n/).forEach(function(line) {
			line = line.trim();
			if (!line) return;
			var bare = line.replace(/^#+\s*/, ''), on = bare == line;
			var m = bare.match(/^(\S+)(\s+#.*)?$/), known = m && (route == 'ip' ? subnet(m[1]) : domain(m[1]));
			if (!on && !(known && known.indexOf('.') > 0)) {
				group = bare;
				if (titles.indexOf(group) < 0) titles.push(group);
				return;
			}
			items.push({ route: route, on: on, group: group, name: known || bare, text: bare });
		});
	});
	return { items: items, titles: titles };
}

function write(data) {
	var out = {};
	Object.keys(FIELDS).forEach(function(route) {
		var lines = [];
		[ '', IPS ].concat(data.titles).forEach(function(title) {
			var all = data.items.filter(function(i) { return i.group == title; });
			var mine = all.filter(function(i) { return i.route == route && !i.gone; });
			// A remark with nothing under it is somebody's remark, keep it.
			if (title && title != IPS && (mine.length || (!all.length && route == 'zapret')))
				lines.push('# ' + title);
			mine.forEach(function(i) { lines.push((i.on ? '' : '#') + i.text); });
		});
		out[route] = lines.join('\n');
	});
	return out;
}

function texts() {
	var out = {};
	Object.keys(FIELDS).forEach(function(r) { out[r] = FIELDS[r].value.replace(/\r/g, '').trim(); });
	return out;
}

var saved = texts(), data = parse(saved), show = 'all', route = 'zapret', asText = false, look = null, busy = false;

function key(i) { return (i.route == 'ip' ? 'ip ' : '') + i.name; }
function was() {
	var map = {};
	parse(saved).items.forEach(function(i) { map[key(i)] = i.route + i.on; });
	return map;
}
var before = was(), same = JSON.stringify(write(parse(saved)));

function changes() {
	var now = texts();
	if (asText)
		return Object.keys(saved).some(function(r) { return saved[r] != now[r]; }) ? -1 : 0;
	var here = {}, n = 0;
	data.items.forEach(function(i) {
		if (i.gone) return;
		here[key(i)] = true;
		if (before[key(i)] != i.route + i.on) n++;
	});
	return n + Object.keys(before).filter(function(k) { return !here[k]; }).length ||
		// Only titles or remarks: nothing to count, but something to save.
		(JSON.stringify(write(data)) == same ? 0 : -1);
}

// ---- drawing -----------------------------------------------------------------------

function el(tag, attrs, kids) {
	var e = document.createElement(tag);
	Object.keys(attrs || {}).forEach(function(k) {
		if (typeof attrs[k] == 'function') e.addEventListener(k, attrs[k]);
		else if (attrs[k] != null && attrs[k] !== false) e.setAttribute(k, attrs[k] === true ? '' : attrs[k]);
	});
	[].concat(kids == null ? [] : kids).forEach(function(k) { e.append(k); });
	return e;
}

var SWAP = '<svg width="11" height="11" viewBox="0 0 12 12" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M1 4h9M7.5 1.5 10 4M11 8H2M4.5 10.5 2 8"/></svg>';

function pill(kind, label, click) {
	var b = el('button', { type: 'button', 'class': 'pill ' + kind, 'aria-label': label, title: click ? label : 'Адреса идут только через VPN', disabled: !click, click: click },
		kind == 'both' ? 'Разное' : NAMES[kind]);
	if (click) b.insertAdjacentHTML('beforeend', SWAP);
	return b;
}
// Long names wrap after a dot rather than in the middle of a word.
function breakable(s) {
	return s.split(/(?<=\.)/).reduce(function(out, part) { return out.concat(out.length ? el('wbr') : [], part); }, []);
}
function other(r) { return r == 'zapret' ? 'vpn' : 'zapret'; }

// Redraw, and put the focus back where it was.
function redo(change) {
	var at = document.activeElement && document.activeElement.closest('[data-key]');
	var where = at && { key: at.dataset.key, cls: document.activeElement.className.split(' ')[0], tag: document.activeElement.tagName };
	change();
	draw();
	if (!where) return;
	var again = groups.querySelector('[data-key="' + CSS.escape(where.key) + '"]');
	var focus = again && (again.querySelector(where.cls ? '.' + where.cls : where.tag) || again.querySelector('button'));
	if (focus) focus.focus();
}

function row(i) {
	var cls = 'row' + (i.on ? '' : ' off') + (i.gone ? ' gone' : '') + (i.gone || before[key(i)] == i.route + i.on ? '' : ' new') +
		(i.route == 'zapret' ? '' : ' v') + (look == key(i) ? ' look' : '');
	return el('li', { 'class': cls, 'data-key': key(i) }, [
		el('label', {}, [
			el('input', { type: 'checkbox', checked: i.on, disabled: i.gone, title: 'Включён', change: function() { redo(function() { i.on = !i.on; }); } }),
			el('span', {}, breakable(i.text))
		])
	].concat(i.gone
		? el('button', { type: 'button', 'class': 'back', click: function() { redo(function() { i.gone = false; }); } }, 'Вернуть')
		: [
			pill(i.route == 'ip' ? 'vpn' : i.route, i.name + ' идёт через ' + NAMES[i.route] + ', переключить на ' + NAMES[other(i.route)],
				i.route == 'ip' ? null : function() { redo(function() { i.route = other(i.route); }); }),
			el('button', { type: 'button', 'class': 'del', 'aria-label': 'Удалить ' + i.name, title: 'Удалить', click: function() {
				redo(function() {
					if (before[key(i)]) i.gone = true;
					else data.items.splice(data.items.indexOf(i), 1);
				});
			} }, '\u00d7')
		]));
}

function card(title, all, visible) {
	var name = title == IPS ? 'IP-адреса' : title || (data.titles.length ? 'Без группы' : ''), head = '';
	if (name) {
		var live = all.filter(function(i) { return !i.gone && i.route != 'ip'; });
		var kind = !live.length ? null : live.every(function(i) { return i.route == live[0].route; }) ? live[0].route : 'both';
		var to = kind == 'zapret' ? 'vpn' : 'zapret';
		head = el('h2', { 'data-key': '\u0001' + title }, [ el('span', {}, name), title && kind && live.length > 1
			? pill(kind, 'Всю группу через ' + NAMES[to], function() { redo(function() { live.forEach(function(i) { i.route = to; }); }); })
			: el('span', { 'class': 'dim' }, String(all.length)) ]);
	}
	return el('section', { 'class': 'group' + (title ? '' : ' wide') }, [ head, el('ul', {}, visible.map(row)) ]);
}

var TABS = [
	[ 'all', 'Все', function() { return true; } ],
	[ 'zapret', 'Zapret', function(i) { return i.route == 'zapret'; } ],
	[ 'vpn', 'VPN', function(i) { return i.route != 'zapret'; } ],
	[ 'off', 'Выключены', function(i) { return !i.on; } ]
];

function draw() {
	// Several sites at once are there to be added, not looked for.
	var q = typed().length > 1 ? '' : find.value.trim().toLowerCase(), bare = domain(q) || q, n = changes();
	app.hidden = groups.hidden = asText;
	$('text').textContent = asText ? 'Списком' : 'Текстом';
	form.hidden = !asText;
	Array.prototype.forEach.call(tabs.querySelectorAll('[data-tab]'), function(b) { b.hidden = asText; });

	if (!asText) {
		TABS.forEach(function(t) {
			var b = tabs.querySelector('[data-tab=' + t[0] + ']'), c = data.items.filter(function(i) { return !i.gone && t[2](i); }).length;
			b.setAttribute('aria-pressed', show == t[0]);
			b.lastChild.textContent = c;
			b.hidden = t[0] == 'off' && !c && show != 'off';
		});
		var fits = TABS.filter(function(t) { return t[0] == show; })[0][2];
		var hit = function(i) { return fits(i) && (!q || i.name.indexOf(bare) >= 0 || i.group.toLowerCase().indexOf(q) >= 0 || bare.slice(-i.name.length - 1) == '.' + i.name); };
		var cards = [];
		[ '' ].concat(data.titles, IPS).forEach(function(title) {
			var all = data.items.filter(function(i) { return i.group == title; }), some = all.filter(hit);
			if (some.length) cards.push(card(title, all, some));
		});
		groups.replaceChildren.apply(groups, cards.length ? cards : [ el('p', { 'class': 'empty' },
			q ? 'В списке такого нет.' : show == 'all' ? 'Пока пусто. Вставьте адрес сайта в строку выше.' : 'Здесь пусто.') ]);
		tell();
	}

	bar.hidden = !n;
	if (n) $('count').textContent = n < 0 ? 'Есть изменения' : 'Изменений: ' + n;
}

// ---- adding -------------------------------------------------------------------------

function typed() { return find.value.split(/[\s,;]+/).filter(Boolean); }
function has(name, ip) { return data.items.filter(function(i) { return i.name == name && (i.route == 'ip') == ip && !i.gone; })[0]; }

// What the button would do, in words, under the line.
function tell(said) {
	var all = typed(), ok = all.filter(function(s) { return subnet(s) || (domain(s) || '').indexOf('.') > 0; });
	var there = ok.length == 1 && all.length == 1 ? has(subnet(ok[0]) || domain(ok[0]), !!subnet(ok[0])) : null;
	$('go').disabled = !ok.length || !!there;
	Array.prototype.forEach.call(document.querySelectorAll('.seg button'), function(b) { b.setAttribute('aria-pressed', b.value == route); });
	hint.textContent = said ? said
		: there ? 'Уже есть, идёт через ' + NAMES[there.route] + (there.on ? '.' : ', но выключен.')
		: ok.length && ok.every(subnet) ? 'Адреса идут через VPN.'
		: route == 'zapret' ? 'Zapret: провайдер замедляет или блокирует сайт. Работает без VPN, начните с него.'
		: 'VPN: сайт сам не пускает из России или не открылся через Zapret.';
}

function add() {
	var bad = [], n = 0;
	typed().forEach(function(s) {
		var ip = subnet(s), name = ip || domain(s);
		if (!ip && (name || '').indexOf('.') < 0) return bad.push(s);
		if (has(name, !!ip)) return;
		data.items = data.items.filter(function(i) { return !(i.gone && i.name == name && (i.route == 'ip') == !!ip); });
		data.items.unshift({ route: ip ? 'ip' : route, on: true, group: ip ? IPS : '', name: name, text: name });
		look = (ip ? 'ip ' : '') + name;
		n++;
	});
	find.value = '';
	show = 'all';
	draw();
	tell((n ? 'Добавлено: ' + n + '. Не забудьте сохранить.' : '') + (bad.length ? ' Не похоже на адрес: ' + bad.join(', ') : ''));
	var fresh = groups.querySelector('.look');
	if (fresh && n) fresh.scrollIntoView({ block: 'nearest' });
	look = null;
	find.focus();
}

// ---- saving ---------------------------------------------------------------------------

function note(kind, text) {
	var box = $('note');
	box.className = 'note ' + kind;
	box.textContent = text;
	box.hidden = !text;
	if (kind == 'err') box.scrollIntoView({ block: 'nearest' });
}

function fill(t) { Object.keys(FIELDS).forEach(function(r) { FIELDS[r].value = t[r]; }); }

function save() {
	if (busy) return;
	if (!asText) fill(write(data));
	busy = $('ok').disabled = $('undo').disabled = true;
	var sent = texts();
	fetch('/', { method: 'POST', body: new URLSearchParams(new FormData(form)) }).then(function(r) {
		return r.text().then(function(html) {
			if (r.ok) {
				saved = sent;
				before = was();
				data = parse(saved);
				same = JSON.stringify(write(data));
				return note('ok', 'Сохранено. Заработает через несколько секунд.');
			}
			var why = new DOMParser().parseFromString(html, 'text/html').querySelector('.note.err');
			note('err', why ? why.textContent : 'Не сохранено: роутер ответил ' + r.status + '.');
		});
	}, function() {
		note('err', 'Не сохранено: роутер не отвечает. Проверьте, что вы в домашней сети, и попробуйте ещё раз.');
	}).then(function() {
		busy = $('ok').disabled = $('undo').disabled = false;
		draw();
	});
}

// ---- events -----------------------------------------------------------------------------

find.addEventListener('input', draw);
// Several lines pasted into one line would run together.
find.addEventListener('paste', function(ev) {
	var t = (ev.clipboardData || { getData: function() { return ''; } }).getData('text');
	if (!/\n/.test(t.trim())) return;
	ev.preventDefault();
	find.value = t.split(/\r?\n/).map(function(l) { return l.replace(/(^|\s)(#|\/\/).*$/, '').trim(); }).filter(Boolean).join(' ');
	draw();
});
$('adder').addEventListener('submit', function(ev) { ev.preventDefault(); if (!$('go').disabled) add(); });
Array.prototype.forEach.call(document.querySelectorAll('.seg button'), function(b) {
	b.addEventListener('click', function() { route = b.value; tell(); });
});
TABS.forEach(function(t) {
	tabs.insertBefore(el('button', { type: 'button', 'data-tab': t[0], click: function() { show = t[0]; draw(); } }, [ t[1], el('b') ]), $('text'));
});
$('text').addEventListener('click', function() {
	if (asText) data = parse(texts());
	else if (changes()) fill(write(data));
	asText = !asText;
	draw();
});
form.addEventListener('input', draw);
form.addEventListener('submit', function(ev) { ev.preventDefault(); save(); });
$('ok').addEventListener('click', save);
$('undo').addEventListener('click', function() { fill(saved); data = parse(saved); note('ok', ''); draw(); });
window.addEventListener('beforeunload', function(ev) { if (changes()) ev.preventDefault(); });

$('shell').hidden = false;
draw();
})();
