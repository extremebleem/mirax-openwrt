'use strict';
'require view';
'require ui';
'require dom';
'require poll';
'require mirax.actions as mirax';

var call = mirax.call;

// A measurement older than this is shown but no longer counts as known, so
// reopening the page later re-tests instead of trusting a stale number.
var PING_TTL = 30 * 60;

function plural(n, one, few, many) {
	var d = n % 10, h = n % 100;
	return n + ' ' + ((d == 1 && h != 11) ? one
	                : (d >= 2 && d <= 4 && (h < 12 || h > 14)) ? few : many);
}

function duration(s) {
	if (s < 60)    return _('меньше минуты');
	if (s < 3600)  return Math.floor(s / 60) + ' мин';
	if (s < 86400) return Math.floor(s / 3600) + ' ч ' + Math.floor(s % 3600 / 60) + ' мин';
	return plural(Math.floor(s / 86400), 'день', 'дня', 'дней') + ' ' + Math.floor(s % 86400 / 3600) + ' ч';
}

function when(ts) {
	if (!ts)
		return _('никогда');
	var d = new Date(ts * 1000), today = new Date();
	var time = d.toLocaleTimeString('ru-RU', { hour: '2-digit', minute: '2-digit' });
	return (d.toDateString() == today.toDateString())
		? _('сегодня в ') + time
		: d.toLocaleDateString('ru-RU', { day: 'numeric', month: 'long' }) + _(' в ') + time;
}

// Replace the content only when it would differ: a redraw every few seconds
// otherwise takes away focus, text selection and an opened list.
function draw(box, key, fn) {
	key = JSON.stringify(key);
	if (box.mxKey === key)
		return;
	box.mxKey = key;
	dom.content(box, fn());
}

return view.extend({
	load: function() {
		return Promise.all([ call.status(), call.nodes() ]);
	},

	// ---- status ------------------------------------------------------------

	renderHero: function(st, ping) {
		var s = mirax.summary(st), up = (s.cls == 'mx-ok');
		var line = [];

		if (up) {
			line.push(st.active_node || '—');
			if (ping && ping.ms != null)
				line.push(ping.ms + ' мс');
			line.push(_('работает ') + duration(Math.max(0, st.now - st.engine.since)));
		}

		var stats = [];
		if (st.engine)
			stats.push([ _('Память Xray'), st.engine.memory + ' МБ' +
				(st.engine.limit ? _(', предел ') + st.engine.limit + ' МБ' : '') ]);
		stats.push([ _('Свободно на роутере'), st.memory_free + ' МБ' ]);
		stats.push([ _('Списки сайтов'), st.geosite.size
			? _('обновлены ') + when(st.geosite.time) : _('ещё не загружены') ]);
		if (st.zapret)
			stats.push([ _('Zapret'), E('a', { 'href': L.url('admin/services/mirax/zapret') },
				!st.zapret.enabled ? _('выключен') : st.zapret.running ? _('работает, ') + st.zapret.version : _('не работает')) ]);
		if (st.restarts.count)
			stats.push([ _('Сбои с момента загрузки'),
				st.restarts.count + _(', последний ') + when(st.restarts.last) ]);

		this.hero.className = 'mx-card mx-hero ' + s.cls;
		return [
			E('div', { 'class': 'mx-row' }, [
				E('div', { 'class': 'mx-grow' }, [
					E('div', { 'class': 'mx-title' }, [ E('span', { 'class': 'mx-dot' }), s.text ]),
					E('div', { 'class': 'mx-dim' }, up ? line.join(' · ') : s.hint)
				]),
				mirax.powerButton(st, L.bind(this.refresh, this))
			]),
			E('dl', { 'class': 'mx-stats' }, stats.map(function(r) {
				return E('div', {}, [ E('dt', {}, r[0]), E('dd', {}, r[1]) ]);
			}))
		];
	},

	// ---- nodes -------------------------------------------------------------

	renderNode: function(n, data) {
		var self = this;
		var active = (n.tag === data.active), entry = data.pings[n.tag];
		var ping = '', cls = '';

		if (entry && entry.ms != null) {
			ping = entry.ms + ' мс';
			cls = entry.ms < 700 ? 'mx-ok' : entry.ms < 1500 ? 'mx-warn' : 'mx-bad';
		}
		else if (entry) {
			ping = _('нет ответа');
			cls = 'mx-bad';
		}

		return E('button', {
			'type': 'button',
			'class': 'mx-node',
			'aria-pressed': active ? 'true' : 'false',
			'disabled': active ? '' : null,
			'title': n.server + ':' + n.port + (entry ? '\n' + _('Замерено ') + when(entry.at) : ''),
			'click': function() {
				return mirax.run('switch', n.tag).then(function() { return self.refresh(); });
			}
		}, [
			E('span', { 'class': 'mx-name' }, [
				E('b', {}, n.tag),
				E('span', { 'class': 'mx-dim mx-small' }, active ? _('Используется сейчас') :
					n.type + ' · ' + n.transport + (n.security != 'none' ? ' · ' + n.security : ''))
			]),
			E('span', { 'class': 'mx-ping ' + cls }, ping)
		]);
	},

	renderNodes: function(data) {
		var self = this;
		var good = data.nodes.filter(function(n) { return n.supported; });
		var bad  = data.nodes.filter(function(n) { return !n.supported; });

		if (!data.nodes.length)
			return E('p', { 'class': 'mx-dim' }, _('Ноды появятся после добавления подписки.'));

		// Fastest first; unmeasured after those, silent ones last. The order in
		// the subscription breaks ties, so the list does not jump around.
		function rank(n) {
			var e = data.pings[n.tag];
			return !e ? 1e6 : e.ms == null ? 1e7 : e.ms;
		}
		good = good.map(function(n, i) { return [ rank(n), i, n ]; })
			.sort(function(a, b) { return a[0] - b[0] || a[1] - b[1]; })
			.map(function(x) { return x[2]; });

		return [
			E('div', { 'class': 'mx-nodes' }, good.map(function(n) { return self.renderNode(n, data); })),
			bad.length ? E('details', {}, [
				E('summary', {}, _('Не поддерживаются: ') + bad.length),
				E('ul', { 'class': 'mx-list mx-small' }, bad.map(function(n) {
					return E('li', {}, [ E('span', { 'class': 'mx-grow' }, n.tag),
					                     E('span', { 'class': 'mx-dim' }, n.reason) ]);
				}))
			]) : ''
		];
	},

	// ---- subscriptions -----------------------------------------------------

	promptImport: function() {
		var self = this;
		var name = E('input', { 'id': 'mx-sub-name', 'type': 'text', 'class': 'cbi-input-text',
		                        'placeholder': _('Например, Домашняя'), 'style': 'width:100%' });
		var url  = E('input', { 'id': 'mx-sub-url', 'type': 'url', 'class': 'cbi-input-text',
		                        'placeholder': 'https://provider.example/abcdef', 'style': 'width:100%' });
		var error = E('p', { 'class': 'alert-message warning', 'style': 'display:none' });

		function submit() {
			var u = url.value.trim();
			if (!/^https?:\/\/[^\s\/]+/i.test(u)) {
				error.textContent = _('Вставьте ссылку целиком, она начинается с https://');
				error.style.display = '';
				url.focus();
				return;
			}
			ui.hideModal();
			var host = u.replace(/^https?:\/\//i, '').replace(/[\/:?#].*$/, '');
			return mirax.run('sub_import', name.value.trim() || host, u)
				.then(function() { return self.refresh(); });
		}

		ui.showModal(_('Новая подписка'), [
			E('p', {}, _('Вставьте ту же ссылку, что и в Happ или v2rayNG.')),
			error,
			E('p', {}, [ E('label', { 'for': 'mx-sub-url' }, _('Ссылка')), url ]),
			E('p', {}, [ E('label', { 'for': 'mx-sub-name' }, _('Название, необязательно')), name ]),
			E('div', { 'class': 'right' }, [
				E('button', { 'type': 'button', 'class': 'cbi-button', 'click': ui.hideModal }, _('Отмена')),
				' ',
				E('button', { 'type': 'button', 'class': 'cbi-button cbi-button-positive', 'click': submit },
				  _('Добавить'))
			])
		]);
		[ url, name ].forEach(function(el) {
			el.addEventListener('keydown', function(ev) { if (ev.key == 'Enter') submit(); });
		});
		url.focus();
	},

	confirmDelete: function(s, last) {
		var self = this;
		ui.showModal(_('Удалить подписку «%s»?').format(s.name), [
			E('p', {}, !s.active ? _('Её ноды пропадут из роутера. На работу VPN это не повлияет.')
				: last ? _('Это единственная подписка: VPN остановится, трафик пойдёт напрямую.')
				: _('Она используется сейчас. Роутер переключится на другую подписку.')),
			E('div', { 'class': 'right' }, [
				E('button', { 'type': 'button', 'class': 'cbi-button', 'click': ui.hideModal }, _('Отмена')),
				' ',
				E('button', {
					'type': 'button', 'class': 'cbi-button cbi-button-negative',
					'click': function() {
						ui.hideModal();
						return mirax.run('sub_del', s.id).then(function() { return self.refresh(); });
					}
				}, _('Удалить'))
			])
		]);
	},

	renderSubs: function(subs) {
		var self = this;

		if (!subs.length)
			return E('p', { 'class': 'mx-dim' },
				_('Подписок пока нет. Добавьте ссылку от провайдера, и роутер сам загрузит ноды и списки.'));

		return E('ul', { 'class': 'mx-list' }, subs.map(function(s) {
			return E('li', {}, [
				E('div', { 'class': 'mx-grow' }, [
					E('b', {}, s.name),
					s.active ? E('span', { 'class': 'mx-tag' }, _('используется')) : '',
					E('div', { 'class': 'mx-dim mx-small' },
						s.fetched ? plural(s.nodes, 'нода', 'ноды', 'нод') + _(', обновлена ') + when(s.fetched)
						          : _('ещё не загружалась'))
				]),
				s.active ? '' : E('button', {
					'type': 'button', 'class': 'cbi-button cbi-button-action',
					'click': ui.createHandlerFn(self, function() {
						return mirax.run('sub_use', s.id).then(function() { return self.refresh(); });
					})
				}, _('Использовать')),
				E('button', {
					'type': 'button', 'class': 'cbi-button',
					'aria-label': _('Удалить подписку ') + s.name,
					'click': function() { self.confirmDelete(s, subs.length == 1); }
				}, _('Удалить'))
			]);
		}));
	},

	// ---- the engine --------------------------------------------------------

	renderXray: function(x) {
		var self = this;
		// Not while the newer one is already in place, on trial.
		var fresh = x.version && x.latest && x.latest != x.version;

		function button(action, text, cls) {
			return E('button', {
				'type': 'button', 'class': 'cbi-button ' + (cls || ''),
				'click': ui.createHandlerFn(self, function() {
					return mirax.run(action).then(function() { return self.refresh(); });
				})
			}, text);
		}

		return [
			E('div', { 'class': 'mx-row mx-head' }, [
				E('div', { 'class': 'mx-grow' }, [
					E('h3', {}, 'Xray'),
					E('div', { 'class': 'mx-dim' }, !x.version ? _('Не установлен. Роутер скачает его сам.')
						: fresh ? _('Стоит %s, вышла %s.').format(x.version, x.latest)
						: _('Стоит %s.').format(x.version))
				]),
				x.previous && x.version ? button('xray_rollback', _('Вернуть ') + x.previous) : '',
				button('xray_update', !x.version ? _('Установить') : fresh ? _('Обновить') : _('Проверить и обновить'),
					!x.version || fresh ? 'cbi-button-positive' : '')
			]),
			E('p', { 'class': 'mx-dim mx-small' },
				_('Новая версия сначала сама подключается к вашей ноде и только потом получает трафик. ' +
				  'Если что-то не так, роутер оставит прежнюю. ' +
				  'Когда памяти на обе сразу не хватает, VPN прерывается на несколько секунд.'))
		];
	},

	// ---- plumbing ----------------------------------------------------------

	// Measure what was never measured or went stale, once per page view.
	autoMeasure: function(data) {
		if (this.measured || data.measuring)
			return;
		this.measured = true;

		var now = Date.now() / 1000;
		if (data.nodes.some(function(n) {
			var e = data.pings[n.tag];
			return n.supported && (!e || now - (e.at || 0) > PING_TTL);
		}))
			return this.measure();
	},

	measure: function() {
		var self = this;
		return call.pingAll().then(function() {
			window.setTimeout(function() { self.refresh(); }, 1500);
		});
	},

	update: function(st, data) {
		var self = this;
		data.pings = data.pings || {};

		// The uptime counts minutes, so the clock alone does not force a redraw.
		var shown = Object.assign({}, st, { now: Math.floor(st.now / 60), job: null });
		draw(this.hero, [ shown, data.pings[data.active] ], function() {
			return self.renderHero(st, data.pings[data.active]);
		});
		draw(this.nodesBox, [ data.nodes, data.active, data.pings ], function() {
			return self.renderNodes(data);
		});
		draw(this.subsBox, st.subs, function() { return self.renderSubs(st.subs); });
		draw(this.xrayBox, st.xray, function() { return self.renderXray(st.xray); });

		this.pingButton.disabled = data.measuring || !data.nodes.length;
		this.pingButton.textContent = data.measuring ? _('Замеряю…') : _('Замерить задержку');
		this.updateButton.disabled = !st.subs.length;
	},

	refresh: function() {
		var self = this;
		return Promise.all([ call.status(), call.nodes() ]).then(function(res) {
			self.update(res[0], res[1]);
		});
	},

	render: function(res) {
		var self = this;

		this.hero     = E('div', { 'class': 'mx-card mx-hero' });
		this.nodesBox = E('div');
		this.subsBox  = E('div');
		this.xrayBox  = E('div', { 'class': 'mx-card' });

		this.pingButton = E('button', {
			'type': 'button', 'class': 'cbi-button', 'click': function() {
				self.pingButton.disabled = true;
				self.pingButton.textContent = _('Замеряю…');
				return self.measure();
			}
		});
		this.updateButton = E('button', {
			'type': 'button', 'class': 'cbi-button',
			'click': ui.createHandlerFn(this, function() {
				return mirax.run('update').then(function() { return self.refresh(); });
			})
		}, _('Обновить'));

		this.update(res[0], res[1]);
		this.autoMeasure(res[1]);
		poll.add(function() { return self.refresh(); }, 5);

		return mirax.wrap([
			E('h2', {}, 'Mirax'),
			this.hero,
			mirax.jobStrip(res[0].job),
			E('div', { 'class': 'mx-card' }, [
				E('div', { 'class': 'mx-row mx-head' }, [
					E('h3', { 'class': 'mx-grow' }, _('Ноды')), this.pingButton
				]),
				this.nodesBox
			]),
			E('div', { 'class': 'mx-card' }, [
				E('div', { 'class': 'mx-row mx-head' }, [
					E('h3', { 'class': 'mx-grow' }, _('Подписки')),
					this.updateButton,
					E('button', {
						'type': 'button', 'class': 'cbi-button cbi-button-positive',
						'click': function() { self.promptImport(); }
					}, _('Добавить'))
				]),
				this.subsBox
			]),
			this.xrayBox
		]);
	},

	handleSave: null,
	handleSaveApply: null,
	handleReset: null
});
