'use strict';
'require view';
'require ui';
'require uci';
'require dom';
'require poll';
'require mirax.actions as mirax';

var call = mirax.call;

var TITLES = {
	sites:         _('Мои сайты'),
	youtube:       _('YouTube'),
	youtube_main:  _('YouTube, сайт'),
	youtube_video: _('YouTube, видео'),
	discord:       _('Discord'),
	discord_media: _('Discord, медиа'),
	ip_discord:    _('Discord, адреса')
};

// The site a line names; null for one that says nothing the router understands.
function host(line) {
	return mirax.domain(line.replace(/^\ufeff/, '').replace(/(^|\s)#.*/, '').trim().replace(/^\^/, ''));
}

function lines(text) {
	return (text || '').split('\n').filter(function(l) { return l.replace(/(^|\s)#.*|^\s*\/\/.*/, '').trim(); });
}

function draw(box, key, fn) {
	key = JSON.stringify(key);
	if (box.mxKey === key)
		return;
	box.mxKey = key;
	dom.content(box, fn());
}

function confirm(title, text, button, action) {
	ui.showModal(title, text.map(function(t) { return E('p', {}, t); }).concat(
		E('div', { 'class': 'right' }, [
			E('button', { 'type': 'button', 'class': 'cbi-button', 'click': ui.hideModal }, _('Отмена')), ' ',
			E('button', {
				'type': 'button', 'class': 'cbi-button cbi-button-positive',
				'click': function() { ui.hideModal(); return action(); }
			}, button)
		])));
}

return view.extend({
	load: function() {
		return Promise.all([ call.zapret(), call.zapretFiles(), uci.load('mirax') ]);
	},

	run: function() {
		var self = this;
		return mirax.run.apply(mirax, arguments).then(function(ok) {
			return self.refresh().then(function() { return ok; });
		});
	},

	// ---- status ------------------------------------------------------------

	state: function(z) {
		if (z.old.active && !z.enabled)
			return { cls: 'mx-warn', text: _('Работает отдельный zapret2'),
			         hint: _('Перенесите его настройки сюда, и отдельная программа больше не понадобится.') };
		if (!z.enabled)
			return { cls: '', text: _('Zapret выключен'),
			         hint: _('Открывает заблокированные сайты без VPN: напрямую и на полной скорости.') };
		if (z.running)
			return { cls: 'mx-ok', text: _('Zapret работает'),
			         hint: _('Сайты из списков ниже открываются напрямую. Туннель VPN он не трогает.') };
		return { cls: 'mx-bad', text: _('Zapret не работает'), hint: _('Роутер сам попробует его поднять в течение минуты.') };
	},

	renderHero: function(z) {
		var self = this, s = this.state(z), button;

		if (z.old.active && !z.enabled)
			button = E('button', {
				'type': 'button', 'class': 'cbi-button cbi-button-positive mx-power',
				'click': function() { self.askImport(z); }
			}, _('Перенести настройки'));
		else
			button = E('button', {
				'type': 'button',
				'class': 'cbi-button mx-power ' + (z.enabled ? 'cbi-button-negative' : 'cbi-button-positive'),
				'click': ui.createHandlerFn(this, function() {
					return self.run(z.enabled ? 'zapret_disable' : 'zapret_enable').then(function(ok) {
						// The first start brings the stock lists and strategies.
						if (ok && !z.enabled) return self.reload();
					});
				})
			}, z.enabled ? _('Выключить Zapret') : _('Включить Zapret'));

		this.hero.className = 'mx-card mx-hero ' + s.cls;
		return [
			E('div', { 'class': 'mx-row' }, [
				E('div', { 'class': 'mx-grow' }, [
					E('div', { 'class': 'mx-title' }, [ E('span', { 'class': 'mx-dot' }), s.text ]),
					E('div', { 'class': 'mx-dim' }, s.hint)
				]),
				button
			]),
			z.running ? E('dl', { 'class': 'mx-stats' }, [
				[ _('Версия'), z.version ],
				[ _('Стратегий в работе'), z.processes ],
				[ _('Память'), z.memory + ' МБ' ],
				[ _('Выход в интернет'), z.wan || _('не найден') ]
			].map(function(r) { return E('div', {}, [ E('dt', {}, r[0]), E('dd', {}, String(r[1])) ]); })) : ''
		];
	},

	askImport: function(z) {
		var self = this;
		confirm(_('Перенести zapret2 в Mirax?'), [
			_('Списки сайтов, стратегии и дополнительные правила перейдут сюда. Версия программы останется той же.'),
			_('Если после переноса откроется меньше сайтов, роутер сам вернёт всё как было.')
		], _('Перенести'), function() {
			return self.run('zapret_import').then(function(ok) { if (ok) return self.reload(); });
		});
	},

	// ---- does it help? -----------------------------------------------------

	renderCheck: function(z) {
		var self = this, sites = (z.check && z.check.sites) || [];
		return [
			E('div', { 'class': 'mx-row mx-head' }, [
				E('div', { 'class': 'mx-grow' }, [
					E('h3', {}, _('Открываются ли сайты')),
					E('div', { 'class': 'mx-dim mx-small' }, z.check
						? _('Проверено ') + new Date(z.check.at * 1000).toLocaleString('ru-RU', { day: 'numeric', month: 'long', hour: '2-digit', minute: '2-digit' }) + _(', напрямую, без VPN')
						: _('Роутер откроет их напрямую, без VPN.'))
				]),
				E('button', {
					'type': 'button', 'class': 'cbi-button',
					'click': ui.createHandlerFn(this, function() { return self.run('zapret_test'); })
				}, _('Проверить'))
			]),
			sites.length ? E('ul', { 'class': 'mx-list' }, sites.map(function(s) {
				return E('li', { 'class': s.ok ? 'mx-ok' : 'mx-bad' }, [
					E('span', { 'class': 'mx-grow' }, [ E('span', { 'class': 'mx-dot' }), s.site.replace(/^https?:\/\/|\/$/g, '') ]),
					E('span', { 'class': 'mx-ping' }, s.ok ? s.ms + ' мс' : _('не открылся'))
				]);
			})) : ''
		];
	},

	// ---- lists and strategies ----------------------------------------------

	editor: function(kind, f, rows, placeholder) {
		var self = this;
		var area = E('textarea', {
			'class': 'cbi-input-textarea mx-edit', 'rows': rows, 'spellcheck': 'false',
			'autocapitalize': 'off', 'autocomplete': 'off', 'wrap': kind == 'strategies' ? 'soft' : 'off',
			'placeholder': placeholder || '', 'aria-label': f.title
		});
		area.value = f.text;
		area.addEventListener('input', function() {
			if (area.value === f.text) delete self.edits[kind][f.name];
			else self.edits[kind][f.name] = area.value;
			self.touched();
			if (area.mxChanged) area.mxChanged();
		});
		return area;
	},

	renderList: function(f, open) {
		var self = this;
		if (f.text == null)
			return E('div', { 'class': 'mx-item' }, [ E('b', {}, f.title), E('div', { 'class': 'mx-dim mx-small' },
				_('Список слишком большой для правки здесь. Он лежит на роутере: ') + f.path) ]);
		var net = f.kind == 'net';
		var area = this.editor('lists', f, Math.min(14, Math.max(5, f.text.split('\n').length + 1)),
		                       net ? '203.0.113.0/24' : 'example.com');
		var n = E('span', { 'class': 'mx-dim mx-small' }), note = E('p', { 'class': 'mx-dim mx-small' });

		area.mxChanged = function() {
			n.textContent = ' · ' + lines(area.value).length + (f.used ? '' : _(', не используется стратегиями'));
			// Harmless, but it explains why nothing changes for such a site.
			var all = net ? [] : lines(area.value), text = [];
			var bad = all.filter(function(l) { return !host(l); });
			var both = all.map(host).filter(function(h) { return h && self.vpn[h]; });
			if (bad.length) text.push(_('Не похоже на сайт, будет пропущено: ') + bad.slice(0, 5).join(', ') + '.');
			if (both.length) text.push(_('Уже идут через VPN, zapret возьмётся за них, только если VPN отключится: ') + both.slice(0, 5).join(', ') + '.');
			note.textContent = text.join(' ');
			note.style.display = text.length ? '' : 'none';
		};
		area.mxChanged();
		return E('details', { 'class': 'mx-item', 'open': open ? '' : null }, [
			E('summary', {}, [ E('b', {}, f.title), n ]), area, note
		]);
	},

	renderLists: function() {
		var self = this;
		if (!this.files.lists.length)
			return E('p', { 'class': 'mx-dim' }, _('Списки появятся, когда Zapret будет включён в первый раз.'));
		return this.files.lists.map(function(f, i) { return self.renderList(f, i == 0); });
	},

	renderStrategies: function() {
		var self = this;
		return this.files.strategies.map(function(f) {
			var area = self.editor('strategies', f, 9);
			return E('details', { 'class': 'mx-item' }, [
				E('summary', {}, [
					E('b', {}, f.title), E('span', { 'class': 'mx-dim mx-small' }, ' · ' + f.name + (f.off ? _(', отключена') : ''))
				]),
				area,
				E('div', { 'class': 'mx-row' }, E('button', {
					'type': 'button', 'class': 'cbi-button',
					'click': function() {
						confirm(_('Удалить стратегию «%s»?').format(f.title),
							[ _('Чтобы только отключить её, добавьте в текст строку @off.') ], _('Удалить'), function() {
								var gone = {};
								gone[f.name] = '';
								return self.save({ strategies: gone });
							});
					}
				}, _('Удалить')))
			]);
		}).concat(E('button', {
			'type': 'button', 'class': 'cbi-button',
			'click': function() { self.askNew(); }
		}, _('Добавить стратегию')));
	},

	askNew: function() {
		var self = this;
		var name = E('input', { 'id': 'mx-st-name', 'type': 'text', 'class': 'cbi-input-text', 'placeholder': '50-games', 'style': 'width:100%' });
		var text = E('textarea', { 'id': 'mx-st-text', 'class': 'cbi-input-textarea mx-edit', 'rows': 9, 'spellcheck': 'false' });
		var error = E('p', { 'class': 'alert-message warning', 'style': 'display:none' });
		text.value = '# Название\n@tcp 443 out=20 in=10\n--filter-tcp=443 --filter-l7=tls --hostlist={lists}/sites.txt --payload=tls_client_hello --lua-desync=multidisorder:pos=1,midsld\n';

		ui.showModal(_('Новая стратегия'), [
			error,
			E('p', {}, [ E('label', { 'for': 'mx-st-name' }, _('Имя файла. Число в начале задаёт порядок: меньше значит раньше.')), name ]),
			E('p', {}, [ E('label', { 'for': 'mx-st-text' }, _('Стратегия')), text ]),
			E('div', { 'class': 'right' }, [
				E('button', { 'type': 'button', 'class': 'cbi-button', 'click': ui.hideModal }, _('Отмена')), ' ',
				E('button', { 'type': 'button', 'class': 'cbi-button cbi-button-positive', 'click': function() {
					var n = name.value.trim(), o = {};
					var taken = self.files.strategies.some(function(f) { return f.name == n; });
					if (!/^[0-9]{2}-[a-z0-9_-]{1,40}$/i.test(n) || taken) {
						error.textContent = taken ? _('Такая стратегия уже есть.') : _('Имя: две цифры, дефис и латинские буквы, например 50-games.');
						error.style.display = '';
						return name.focus();
					}
					o[n] = text.value;
					ui.hideModal();
					return self.save({ strategies: o });
				} }, _('Добавить'))
			])
		]);
		name.focus();
	},

	// ---- saving ------------------------------------------------------------

	touched: function() {
		var n = Object.keys(this.edits.lists).length + Object.keys(this.edits.strategies).length;
		this.saveBar.style.display = n ? '' : 'none';
	},

	// The router tries what it gets before it keeps it: a strategy nfqws2 does
	// not accept is refused and the page keeps the text for another go.
	save: function(what) {
		var self = this;
		return call.zapretSave(what.lists || {}, what.strategies || {}, what.options || {}).then(function(res) {
			if (!res || !res.success)
				throw new Error((res && res.output) || _('Роутер не ответил'));
			return self.run('zapret_save');
		}).then(function(ok) {
			if (ok && !what.options)
				return self.reload();
			return ok;
		}).catch(function(err) {
			ui.addNotification(null, E('p', err.message || String(err)), 'error');
		});
	},

	reload: function() {
		var self = this;
		return call.zapretFiles().then(function(files) {
			self.files = files;
			self.edits = { lists: {}, strategies: {} };
			dom.content(self.lists, self.renderLists());
			dom.content(self.strategies, self.renderStrategies());
			self.touched();
		});
	},

	// ---- version -----------------------------------------------------------

	renderVersion: function(z) {
		var self = this;
		var fresh = z.version && z.latest && z.latest != z.version;

		return [
			E('div', { 'class': 'mx-row mx-head' }, [
				E('div', { 'class': 'mx-grow' }, [
					E('h3', {}, _('Версия')),
					E('div', { 'class': 'mx-dim' }, !z.version ? _('Программа загрузится при первом включении.')
						: fresh ? _('Стоит %s, у автора вышла %s.').format(z.version, z.latest)
						: _('Стоит %s.').format(z.version))
				]),
				z.previous ? E('button', {
					'type': 'button', 'class': 'cbi-button',
					'click': ui.createHandlerFn(this, function() { return self.run('zapret_rollback'); })
				}, _('Вернуть ') + z.previous) : '',
				z.version ? E('button', {
					'type': 'button', 'class': 'cbi-button' + (fresh ? ' cbi-button-positive' : ''),
					'click': ui.createHandlerFn(this, function() { return self.run('zapret_update'); })
				}, fresh ? _('Обновить') : _('Проверить обновление')) : ''
			]),
			E('p', { 'class': 'mx-dim mx-small' },
				_('Новая версия остаётся, только если принимает ваши стратегии и открывает не меньше сайтов, чем прежняя.')),
			E('label', { 'class': 'mx-check' }, [
				E('input', {
					'type': 'checkbox', 'checked': z.auto_update ? '' : null,
					'change': function(ev) { return self.save({ options: { auto_update: ev.target.checked ? '1' : '0' } }); }
				}), ' ', _('Обновлять самому, ночью')
			]),
			E('label', { 'class': 'mx-check' }, [
				E('input', {
					'type': 'checkbox', 'checked': z.cover_vpn ? '' : null,
					'change': function(ev) { return self.save({ options: { cover_vpn: ev.target.checked ? '1' : '0' } }); }
				}), ' ', _('Подхватывать сайты из списков VPN, когда VPN не работает')
			]),
			(z.old.installed && z.enabled) ? E('div', { 'class': 'mx-row mx-foot' }, [
				E('div', { 'class': 'mx-grow mx-dim mx-small' },
					_('Отдельный пакет zapret2 остановлен, но ещё установлен. Когда убедитесь, что всё работает, его можно удалить.')),
				E('button', {
					'type': 'button', 'class': 'cbi-button',
					'click': function() {
						confirm(_('Вернуть отдельный zapret2?'),
							[ _('Он запустится со своими прежними настройками, а zapret внутри Mirax выключится.') ],
							_('Вернуть'), function() { return self.run('zapret_giveback'); });
					}
				}, _('Вернуть отдельный'))
			]) : ''
		];
	},

	// ---- page --------------------------------------------------------------

	refresh: function() {
		var self = this;
		return L.resolveDefault(call.zapret(), null).then(function(z) {
			if (z && z.old)
				self.update(z);
		});
	},

	update: function(z) {
		var self = this;
		draw(this.hero, z, function() { return self.renderHero(z); });
		draw(this.check, z.check, function() { return self.renderCheck(z); });
		draw(this.version, [ z.version, z.latest, z.previous, z.auto_update, z.cover_vpn, z.old, z.enabled ],
			function() { return self.renderVersion(z); });
		this.check.style.display = z.running || z.old.active ? '' : 'none';
	},

	render: function(data) {
		var self = this, z = data[0];

		this.files = data[1];
		this.edits = { lists: {}, strategies: {} };
		this.vpn = {};
		[ uci.get('mirax', 'routing', 'domain') ].concat(uci.sections('mirax', 'profile').map(function(s) { return s.domain; }))
			.forEach(function(v) {
				(Array.isArray(v) ? v : v ? [ v ] : []).filter(function(l) { return !/^\s*#/.test(l); }).map(host).forEach(function(h) { if (h) self.vpn[h] = true; });
			});

		this.hero = E('div', { 'class': 'mx-card mx-hero' });
		this.check = E('div', { 'class': 'mx-card' });
		this.version = E('div', { 'class': 'mx-card' });
		this.lists = E('div', {}, this.renderLists());
		this.strategies = E('div', {}, this.renderStrategies());
		this.saveBar = E('div', { 'class': 'mx-card mx-save', 'style': 'display:none' }, E('div', { 'class': 'mx-row' }, [
			E('div', { 'class': 'mx-grow' }, _('Есть несохранённые изменения')),
			E('button', { 'type': 'button', 'class': 'cbi-button', 'click': function() { return self.reload(); } }, _('Отменить')),
			E('button', {
				'type': 'button', 'class': 'cbi-button cbi-button-positive',
				'click': ui.createHandlerFn(this, function() { return self.save(self.edits); })
			}, _('Сохранить и применить'))
		]));
		this.update(z);

		poll.add(function() { return self.refresh(); }, 10);

		return mirax.wrap([
			E('h2', {}, _('Zapret')),
			this.hero,
			mirax.jobStrip(),
			this.check,
			E('div', { 'class': 'mx-card' }, [
				E('div', { 'class': 'mx-head' }, [
					E('h3', {}, _('Сайты')),
					E('div', { 'class': 'mx-dim mx-small' },
						_('По одному в строке, поддомены входят сами. Чтобы временно отключить сайт, поставьте перед ним #.'))
				]),
				this.lists
			]),
			E('div', { 'class': 'mx-card' }, [
				E('details', {}, [
					E('summary', { 'class': 'mx-sum' }, E('h3', {}, _('Стратегии'))),
					E('p', { 'class': 'mx-dim mx-small' }, [
						_('Как именно обманывать фильтр. Меняйте, только если сайты не открываются.'), ' ',
						_('Строки с @ говорят, какой трафик брать: @tcp 80,443, @udp 443 или @match с условием nft. Остальное передаётся nfqws2 как есть. {lists} и {fake} означают папки со списками и подделками.')
					]),
					this.strategies
				])
			]),
			this.version,
			this.saveBar
		]);
	},

	handleSave: null,
	handleSaveApply: null,
	handleReset: null
});
