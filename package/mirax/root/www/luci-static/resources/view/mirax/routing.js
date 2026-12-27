'use strict';
'require view';
'require form';
'require uci';
'require ui';
'require dom';
'require mirax.actions as mirax';

// The same rules the router applies (mirax.uc), so that a typo is pointed out
// here instead of being skipped silently there.
function badDomain(s) {
	return mirax.domain(s) == null;
}

function badSubnet(s) {
	var m = s.match(/^(0|[1-9]\d{0,2})\.(0|[1-9]\d{0,2})\.(0|[1-9]\d{0,2})\.(0|[1-9]\d{0,2})(?:\/(0|[1-9]\d?))?$/);
	return !m || m.slice(1, 5).some(function(n) { return +n > 255; }) || +(m[5] || 0) > 32;
}

function entries(value) {
	return (value || '').split(/\r?\n/)
		.map(function(s) { return s.replace(/(^|\s)#.*$/, '').trim(); })
		.filter(function(s) { return s; });
}

// A UCI list edited as free text: one entry per line, blank lines and
// anything after # ignored. Keeping the comments in the stored list is what
// lets an entry be parked with a # instead of deleted.
function textList(section, name, title, description, placeholder, bad, what) {
	var o = section.option(form.TextValue, name, title, description);

	o.rows = 8;
	o.monospace = true;
	o.placeholder = placeholder;

	o.cfgvalue = function(section_id) {
		var v = uci.get('mirax', section_id, name);
		if (v == null)
			return '';
		return (Array.isArray(v) ? v : [ v ]).join('\n');
	};

	o.validate = function(section_id, value) {
		var wrong = entries(value).filter(bad);
		return wrong.length ? what + ': ' + wrong.slice(0, 3).join(', ') : true;
	};

	o.write = function(section_id, value) {
		var lines = (value || '').split(/\r?\n/)
			.map(function(s) { return s.trim(); })
			.filter(function(s) { return s.length > 0; });

		if (lines.length)
			uci.set('mirax', section_id, name, lines);
		else
			uci.unset('mirax', section_id, name);
	};

	o.remove = function(section_id) {
		uci.unset('mirax', section_id, name);
	};

	return o;
}

// ---- what is in the lists, and what is there twice ------------------------------

function host(s) {
	return mirax.domain(s) || s.trim().toLowerCase();
}

// The entry of a list that covers a domain: itself or one of its parents.
function coveredBy(domain, set) {
	if (set['^' + domain])
		return domain;
	for (var d = domain; ; d = d.slice(d.indexOf('.') + 1)) {
		if (set[d]) return d;
		if (d.indexOf('.') < 0) return null;
	}
}

function range(net) {
	var m = net.match(/^(\d+)\.(\d+)\.(\d+)\.(\d+)(?:\/(\d+))?$/);
	if (!m) return null;
	var ip = ((+m[1] * 256 + +m[2]) * 256 + +m[3]) * 256 + +m[4], size = Math.pow(2, 32 - (m[5] == null ? 32 : +m[5]));
	return [ ip - ip % size, size ];
}

function plural(n, one, few, many) {
	var d = n % 10, h = n % 100;
	return n + ' ' + ((d == 1 && h != 11) ? one : (d >= 2 && d <= 4 && (h < 12 || h > 14)) ? few : many);
}

var Lists = {
	labels: {}, order: [], sets: {}, data: {},

	init: function(catalog, res) {
		var self = this;
		(catalog.sets || []).forEach(function(s) {
			self.labels[s.name] = s.label;
			self.order.push(s.name);
			self.data[s.name] = ((res || {}).lists || {})[s.name] || [];
			self.sets[s.name] = {};
			self.data[s.name].forEach(function(d) { self.sets[s.name][d] = true; });
		});
	},

	boxes: function(name) {
		return Array.prototype.slice.call(document.querySelectorAll('[data-name=' + (name || 'community') + '] input[type=checkbox]'));
	},

	// As ticked on the page right now, saved or not.
	ticked: function() {
		return this.boxes().filter(function(b) { return b.checked; }).map(function(b) { return b.value; });
	},

	// Which of these lists have the domain already.
	having: function(domain, names) {
		var self = this;
		return names.filter(function(n) { return coveredBy(domain, self.sets[n] || {}); });
	},

	names: function(names) {
		var self = this;
		return names.map(function(n) { return self.labels[n]; }).join(', ');
	},

	// How much of a list the other ticked ones have anyway.
	shared: function(name) {
		var self = this, others = this.ticked().filter(function(n) { return n != name; });
		return this.data[name].filter(function(d) { return self.having(d.replace(/^\^/, ''), others).length; }).length;
	},

	show: function(name) {
		var self = this, others = this.ticked().filter(function(n) { return n != name; });
		var own = {};
		entries((document.getElementById('widget.cbid.mirax.routing.domain') || {}).value).forEach(function(l) { own[host(l)] = true; });

		var rows = this.data[name].slice().sort().map(function(d) {
			var bare = d.replace(/^\^/, ''), notes = [];
			var also = self.having(bare, others);
			if (also.length) notes.push(_('ещё в: ') + self.names(also));
			if (coveredBy(bare, own)) notes.push(_('есть в своих правилах'));
			return { text: d.charAt(0) == '^' ? bare + _(' (без поддоменов)') : bare, note: notes.join('; ') };
		});
		var twice = rows.filter(function(r) { return r.note; }).length;
		var box = E('div', { 'class': 'mx-domains' });
		var only = E('input', { 'type': 'checkbox', 'id': 'mx-only' });
		var find = E('input', { 'type': 'search', 'class': 'cbi-input-text', 'placeholder': _('Найти сайт'), 'aria-label': _('Найти сайт'), 'style': 'width:100%' });

		function fill() {
			var q = host(find.value.trim()) || find.value.trim().toLowerCase();
			var some = rows.filter(function(r) { return (!only.checked || !r.note) && (!q || r.text.indexOf(q) >= 0 || (' .' + q).slice(-r.text.length - 1) == '.' + r.text); });
			dom.content(box, some.length ? some.map(function(r) {
				return E('div', {}, [ r.text, r.note ? E('span', { 'class': 'mx-dim mx-why' }, r.note) : '' ]);
			}) : E('div', { 'class': 'mx-dim' }, _('Ничего не найдено')));
		}
		find.addEventListener('input', fill);
		only.addEventListener('change', fill);
		fill();

		ui.showModal(this.labels[name], [
			E('div', { 'class': 'mirax' }, [
				E('p', {}, !rows.length ? _('Списки ещё не загружены на роутер.')
					: plural(rows.length, _('сайт'), _('сайта'), _('сайтов')) + _(', вместе с поддоменами. ') +
					  (twice ? _('Уже есть в других отмеченных списках или своих правилах: ') + twice + '.' : _('В других отмеченных списках и своих правилах их нет.'))),
				find,
				twice ? E('label', { 'class': 'mx-check' }, [ only, ' ', _('Только то, что добавляет именно этот список') ]) : '',
				box
			]),
			E('div', { 'class': 'right' }, E('button', { 'type': 'button', 'class': 'cbi-button', 'click': ui.hideModal }, _('Закрыть')))
		]);
		find.focus();
	},

	// A button with the number of sites next to every checkbox.
	decorate: function() {
		var self = this;
		this.boxes().forEach(function(b) {
			var n = (self.data[b.value] || []).length;
			b.parentNode.appendChild(E('button', {
				'type': 'button', 'class': 'mx-count', 'title': _('Показать сайты списка'),
				'aria-label': _('Показать сайты: ') + self.labels[b.value],
				'click': function(ev) { ev.preventDefault(); ev.stopPropagation(); self.show(b.value); }
			}, n ? String(n) : '?'));
			b.addEventListener('change', function() { self.refresh(); });
		});
		this.boxes('community_zapret').forEach(function(b) {
			b.parentNode.appendChild(E('button', {
				'type': 'button', 'class': 'mx-count', 'title': _('Показать сайты списка'),
				'aria-label': _('Показать сайты: ') + self.labels[b.value],
				'click': function(ev) { ev.preventDefault(); ev.stopPropagation(); self.show(b.value); }
			}, String((self.data[b.value] || []).length || '?')));
		});
	},

	refresh: function() {
		var self = this;
		this.boxes().forEach(function(b) {
			var n = self.data[b.value].length, twice = b.checked ? self.shared(b.value) : 0;
			var btn = b.parentNode.querySelector('.mx-count');
			btn.classList.toggle('mx-warn', n > 0 && twice == n);
			btn.title = twice == n && n ? _('Ничего не добавляет: всё это есть в других отмеченных списках')
				: twice ? twice + _(' из них есть в других отмеченных списках') : _('Показать сайты списка');
		});
		(this.watchers || []).forEach(function(w) { w(); });
	}
};

// Under a list of one's own: which entries do nothing, because something else
// covers them already. They can be parked with a # - not deleted, so that
// unticking a list later does not lose them.
function repeats(section_id, name, person) {
	var area = document.getElementById('widget.cbid.mirax.' + section_id + '.' + name);
	if (!area)
		return;
	var box = E('div', { 'class': 'mx-note', 'style': 'display:none' });
	area.parentNode.appendChild(box);

	function find() {
		var seen = {}, out = [], ticked = Lists.ticked(), shared = {};
		var lines = area.value.split(/\r?\n/);
		if (person)
			entries((document.getElementById('widget.cbid.mirax.routing.' + name) || {}).value).forEach(function(l) { shared[name == 'domain' ? host(l) : l] = true; });

		var items = lines.map(function(l, i) { return { i: i, v: entries(l)[0] }; }).filter(function(x) { return x.v; });
		if (name == 'domain') {
			items.forEach(function(x) { x.v = host(x.v); });
			var all = {};
			items.forEach(function(x) { all[x.v] = true; });
			items.forEach(function(x) {
				var lists = Lists.having(x.v, ticked), parent = x.v.indexOf('.') > 0 ? coveredBy(x.v.slice(x.v.indexOf('.') + 1), all) : null;
				var why = lists.length ? Lists.names(lists) : coveredBy(x.v, shared) ? _('свои правила')
					: seen[x.v] ? _('повтор строки') : parent ? _('входит в ') + parent : null;
				seen[x.v] = true;
				if (why) out.push({ i: x.i, v: x.v, why: why });
			});
		}
		else {
			var nets = items.concat(Object.keys(shared).map(function(v) { return { i: -1, v: v }; }))
				.map(function(x) { x.r = range(x.v); return x; }).filter(function(x) { return x.r; });
			nets.forEach(function(x) {
				if (x.i < 0) return;
				var o = nets.filter(function(y) {
					return y !== x && y.r[0] <= x.r[0] && y.r[0] + y.r[1] >= x.r[0] + x.r[1] &&
						(y.r[1] > x.r[1] || y.i < x.i);
				})[0];
				if (o) out.push({ i: x.i, v: x.v, why: _('входит в ') + o.v });
			});
		}
		return out;
	}

	function draw() {
		var dup = find();
		box.style.display = dup.length ? '' : 'none';
		if (!dup.length) return;
		dom.content(box, E('details', {}, [
			E('summary', {}, _('Лишние записи: ') + dup.length),
			E('ul', {}, dup.map(function(d) { return E('li', {}, [ E('b', {}, d.v), E('span', { 'class': 'mx-why' }, d.why) ]); })),
			E('button', { 'type': 'button', 'class': 'cbi-button', 'click': function() {
				var lines = area.value.split(/\r?\n/);
				find().forEach(function(d) { lines[d.i] = '#' + lines[d.i]; });
				area.value = lines.join('\n');
				area.dispatchEvent(new Event('change', { bubbles: true }));
				area.dispatchEvent(new Event('blur'));
				Lists.refresh();
			} }, _('Отключить их знаком #'))
		]));
	}
	area.addEventListener('input', draw);
	(Lists.watchers = Lists.watchers || []).push(draw);
}

// ---- where does a site go? -------------------------------------------------------

function whereCard() {
	var input = E('input', { 'type': 'text', 'class': 'cbi-input-text', 'placeholder': 'example.com', 'aria-label': _('Сайт'), 'autocapitalize': 'off', 'spellcheck': 'false', 'style': 'width:100%;max-width:30rem' });
	var out = E('div', { 'class': 'mx-answer', 'role': 'status', 'aria-live': 'polite' });

	function reason(h) {
		return h.kind == 'list' ? _('список «%s»').format(Lists.labels[h.name]) : h.kind == 'own' ? _('свои домены')
			: h.kind == 'subnet' ? _('свои подсети') : h.kind == 'exclude' ? _('«Всегда напрямую»') : _('личный список «%s»').format(h.name);
	}

	function ask() {
		var site = input.value.trim();
		if (!site) return input.focus();
		dom.content(out, E('p', { 'class': 'spinning' }, _('Смотрю…')));
		return mirax.call.where(site).then(function(r) {
			if (!r || r.error)
				return dom.content(out, E('p', { 'class': 'mx-bad' }, (r && r.error) || _('Роутер не ответил')));
			var first = r.hits[0], vpn = first && first.to == 'vpn', lines = [];
			var title = first && first.to == 'zapret' ? _('через Zapret, мимо VPN') : vpn ? (r.vpn_on ? _('через VPN') : _('пошёл бы через VPN, но он выключен'))
				: r.zapret && r.zapret.list != 'vpn' ? _('напрямую, через Zapret') : _('напрямую');

			r.hits.forEach(function(h) { lines.push((h.to == 'vpn' ? _('VPN: ') : h.to == 'zapret' ? _('Zapret: ') : _('Напрямую: ')) + reason(h) + ', ' + h.entry); });
			if (vpn && (first.kind == 'subnet' || (first.kind == 'profile' && first.entry.indexOf('/') > 0)))
				lines.push(_('Имени сайта нет ни в одном списке: сработал его адрес ') + r.ips.join(', '));
			if (first && first.to == 'zapret' && !r.zapret)
				lines.push(_('Ни одна стратегия Zapret им не занимается: добавьте в неё --hostlist={lists}/direct.txt.'));
			if (r.zapret && r.zapret.list != 'vpn' && r.zapret.list != 'direct')
				lines.push(_('Zapret: список %s').format(r.zapret.list) + (vpn && r.vpn_on ? _(', но сайт до него не доходит: VPN важнее') : ''));
			if (r.hits.filter(function(h) { return h.to == 'vpn'; }).length > 1)
				lines.push(_('Правил несколько, хватило бы одного.'));
			if (!first && r.off.length)
				lines.push(_('Есть в неотмеченных списках: ') + Lists.names(r.off));
			if (!first && !r.zapret)
				lines.push(_('Ни одно правило его не касается.'));

			dom.content(out, [
				E('p', { 'class': (vpn && r.vpn_on) || (first && first.to == 'zapret' && r.zapret) ? 'mx-ok' : '' }, [ E('span', { 'class': 'mx-dot' }), E('b', {}, r.site + ' '), title ]),
				E('ul', { 'class': 'mx-small' }, lines.map(function(l) { return E('li', {}, l); }))
			]);
		});
	}
	input.addEventListener('keydown', function(ev) { if (ev.key == 'Enter') { ev.preventDefault(); ask(); } });

	return E('div', { 'class': 'mx-card' }, [
		E('div', { 'class': 'mx-head' }, [ E('h3', {}, _('Куда пойдёт сайт')),
			E('div', { 'class': 'mx-dim mx-small' }, _('Покажет, какое правило срабатывает, по сохранённым настройкам.')) ]),
		E('div', { 'class': 'mx-row' }, [ E('div', { 'class': 'mx-grow' }, input),
			E('button', { 'type': 'button', 'class': 'cbi-button', 'click': ui.createHandlerFn(this, ask) }, _('Проверить')) ]),
		out
	]);
}

var NOT_DOMAIN = _('Не похоже на домен'), NOT_SUBNET = _('Не похоже на адрес IPv4 или подсеть');

return view.extend({
	load: function() {
		return Promise.all([ mirax.call.catalog(), L.resolveDefault(mirax.call.lists(), {}), uci.load('mirax') ]);
	},

	render: function(res) {
		var m, s, o;
		var portal = uci.get('mirax', 'main', 'portal_domain') || 'mirax.cfg';
		var port = uci.get('mirax', 'main', 'portal_port') || '80';

		Lists.init(res[0], res[1]);
		m = new form.Map('mirax');

		s = m.section(form.NamedSection, 'routing', 'routing', _('Готовые списки'),
			_('Списки можно вести через VPN или через Zapret, остальное идёт напрямую. Если сайт есть и там и там, он идёт через VPN. Число рядом со списком показывает, сколько в нём сайтов; нажмите на него, чтобы их увидеть.'));

		var zapretOff = uci.get('mirax', 'zapret', 'enabled') == '1' ? '' : _(' Сейчас Zapret выключен, и они идут через VPN.');
		[ [ 'community_zapret', _('Вести через Zapret'), _('Для сайтов, которые замедляет или блокирует провайдер.') + zapretOff ],
		  [ 'community', _('Вести через VPN'), _('Для сайтов, которые сами не пускают из России, и тех, что Zapret не открыл.') ] ].forEach(function(c) {
			o = s.option(form.MultiValue, c[0], c[1], c[2]);
			// MultiValue draws a dropdown; a dozen switches read better in the open.
			o.renderWidget = function(section_id, option_index, cfgvalue) {
				var value = (cfgvalue != null) ? cfgvalue : this.default;
				return new ui.Select(L.toArray(value), this.transformChoices(), {
					id: this.cbid(section_id), widget: 'checkbox', multiple: true,
					optional: true, orientation: 'vertical', sort: this.keylist
				}).render();
			};
			(res[0].sets || []).forEach(function(set) {
				o.value(set.name, set.label);
			});
		});

		s = m.section(form.NamedSection, 'routing', 'routing', _('Свои правила'),
			_('По одной записи в строке. Чтобы временно отключить запись, поставьте перед ней #.'));

		textList(s, 'zapret_domain', _('Домены через Zapret'),
			_('Идут мимо VPN, даже если есть в его списках.') + zapretOff,
			'example.com', badDomain, NOT_DOMAIN);

		textList(s, 'domain', _('Домены через VPN'),
			_('Вместе со всеми поддоменами. Можно вставить ссылку целиком.'),
			'example.com\n#rutracker.org', badDomain, NOT_DOMAIN);

		textList(s, 'subnet', _('Подсети через VPN'), null,
			'203.0.113.0/24', badSubnet, NOT_SUBNET);

		textList(s, 'exclude_subnet', _('Всегда напрямую'),
			_('Эти адреса не попадут в VPN, даже если есть в списках выше.'),
			'10.0.0.0/8\n192.168.0.0/16', badSubnet, NOT_SUBNET);

		// Per-person lists. They are merged into the same Xray config, but
		// each is edited on its own - here, or from its page on the local
		// domain, so nobody has to open the router admin panel.
		s = m.section(form.TypedSection, 'profile', _('Личные списки'),
			_('У каждого своя страница в домашней сети, где он сам добавляет нужные сайты. ' +
			  'Имя латиницей станет её адресом: alice откроется на alice.%s.').format(portal));
		s.addremove = true;
		s.anonymous = false;
		s.addbtntitle = _('Добавить');

		o = s.option(form.DummyValue, '_page', _('Страница'));
		o.rawhtml = true;
		o.cfgvalue = function(section_id) {
			var host = section_id.toLowerCase().replace(/_/g, '-') + '.' + portal;
			return E('a', { 'href': 'http://' + host + (port != '80' ? ':' + port : '') + '/',
			                'target': '_blank', 'rel': 'noopener' }, host);
		};

		o = s.option(form.Value, 'name', _('Чей список'));
		o.placeholder = _('Имя');

		o = s.option(form.Flag, 'enabled', _('Включён'));
		o.default = '1';
		o.rmempty = false;

		textList(s, 'zapret_domain', _('Домены через Zapret'), null, 'example.com', badDomain, NOT_DOMAIN).rows = 5;
		textList(s, 'domain', _('Домены через VPN'), null, 'example.com', badDomain, NOT_DOMAIN).rows = 5;
		textList(s, 'subnet', _('Подсети через VPN'), null, '203.0.113.0/24', badSubnet, NOT_SUBNET).rows = 3;

		return m.render().then(function(rendered) {
			var page = mirax.wrap([ E('h2', {}, _('Маршрутизация')), mirax.bar(), whereCard(), rendered ]);
			// The rest works on what is in the document, and it is not there yet.
			window.setTimeout(function() {
				Lists.decorate();
				repeats('routing', 'domain');
				repeats('routing', 'subnet');
				uci.sections('mirax', 'profile').forEach(function(p) {
					repeats(p['.name'], 'domain', true);
					repeats(p['.name'], 'subnet', true);
				});
				Lists.refresh();
			}, 0);
			return page;
		});
	},

	handleSaveApply: function(ev) {
		return mirax.saveApply(this, ev);
	}
});
