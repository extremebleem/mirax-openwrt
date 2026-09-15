'use strict';
'require view';
'require ui';
'require dom';
'require poll';
'require mirax.actions as actions';

var call = actions.call;

// A measurement older than this is shown but no longer counts as known, so
// reopening the page later re-tests instead of trusting a stale number.
var PING_TTL = 30 * 60;

function fmtTime(ts) {
	return ts ? new Date(ts * 1000).toLocaleString() : '—';
}

function pingBadge(entry) {
	if (!entry)
		return actions.badge(_('не замерено'), '');

	if (entry.ms == null)
		return actions.badge(_('нет ответа'), actions.BAD, fmtTime(entry.at));

	var cls = entry.ms < 300 ? actions.GOOD
	        : entry.ms < 800 ? actions.WARN
	        : actions.BAD;

	return actions.badge(entry.ms + ' ms', cls, _('замерено') + ': ' + fmtTime(entry.at));
}

return view.extend({
	load: function() {
		return Promise.all([ call.status(), call.nodes() ]);
	},

	// ---- subscriptions -----------------------------------------------------

	promptImport: function() {
		var self = this;
		var name = E('input', { 'type': 'text', 'class': 'cbi-input-text',
		                        'placeholder': _('Название'), 'style': 'width:100%' });
		var url  = E('input', { 'type': 'text', 'class': 'cbi-input-text',
		                        'placeholder': 'https://provider.example/abcdef',
		                        'style': 'width:100%' });

		ui.showModal(_('Импорт подписки'), [
			E('p', {}, _('Ссылка на подписку в обычном формате — тот же адрес, ' +
			             'что вы вставляете в Happ или v2rayNG.')),
			E('div', { 'class': 'cbi-value' }, [
				E('label', { 'class': 'cbi-value-title' }, _('Название')),
				E('div', { 'class': 'cbi-value-field' }, name)
			]),
			E('div', { 'class': 'cbi-value' }, [
				E('label', { 'class': 'cbi-value-title' }, _('Ссылка')),
				E('div', { 'class': 'cbi-value-field' }, url)
			]),
			E('div', { 'class': 'right' }, [
				E('button', { 'class': 'cbi-button', 'click': ui.hideModal }, _('Отмена')),
				' ',
				E('button', {
					'class': 'cbi-button cbi-button-positive',
					'click': ui.createHandlerFn(this, function() {
						var u = url.value.trim();
						if (!u) {
							ui.addNotification(null, E('p', _('Укажите ссылку')), 'warning');
							return;
						}
						ui.hideModal();
						return actions.task(_('Импорт подписки'), function() {
							return call.subAdd(name.value.trim() || _('Подписка'), u);
						}).then(function() {
							return actions.task(_('Загрузка нод'), call.update);
						}).then(function() {
							return self.refresh();
						}).catch(function() {});
					})
				}, _('Импортировать'))
			])
		]);
	},

	renderSubs: function(st) {
		var self = this;
		var subs = st.subs || [];

		if (!subs.length)
			return E('div', { 'class': 'cbi-section' }, [
				E('p', {}, _('Подписок пока нет.')),
				E('button', {
					'class': 'cbi-button cbi-button-positive',
					'click': ui.createHandlerFn(this, function() { return self.promptImport(); })
				}, _('Импортировать подписку'))
			]);

		var select = E('select', { 'class': 'cbi-input-select', 'style': 'min-width:16em' },
			subs.map(function(s) {
				return E('option', {
					'value': s.id,
					'selected': s.active ? '' : null
				}, s.name + ' (' + s.nodes + ' ' + _('нод') + ')');
			}));

		return E('div', {
			'style': 'display:flex;flex-wrap:wrap;gap:.5em;align-items:center'
		}, [
			E('label', { 'style': 'margin-right:.3em' }, _('Подписка:')),
			select,
			E('button', {
				'class': 'cbi-button cbi-button-action',
				'click': ui.createHandlerFn(this, function() {
					var id = select.value;
					if (subs.filter(function(s) { return s.id == id && s.active; }).length)
						return;
					return actions.task(_('Смена подписки'), function() {
						return call.subUse(id);
					}).then(function() { return self.refresh(); }).catch(function() {});
				})
			}, _('Переключиться')),
			E('button', {
				'class': 'cbi-button cbi-button-positive',
				'click': ui.createHandlerFn(this, function() { return self.promptImport(); })
			}, _('Импортировать')),
			E('button', {
				'class': 'cbi-button cbi-button-remove',
				'click': ui.createHandlerFn(this, function() {
					var id = select.value;
					if (!confirm(_('Удалить подписку «%s»?').format(
							subs.filter(function(s) { return s.id == id; })[0].name)))
						return;
					return actions.task(_('Удаление подписки'), function() {
						return call.subDel(id);
					}).then(function() { return self.refresh(); }).catch(function() {});
				})
			}, _('Удалить'))
		]);
	},

	// ---- status ------------------------------------------------------------

	renderStatus: function(st) {
		var xrayOk = (st.xray || '').indexOf('running') === 0;

		var rows = [
			[ _('Состояние'),    st.enabled ? actions.badge(_('включён'), actions.GOOD)
			                                : actions.badge(_('выключен'), actions.WARN) ],
			[ _('Xray'),         actions.badge(st.xray || '—', xrayOk ? actions.GOOD : actions.BAD) ],
			[ _('Прозрачный прокси'), actions.badge(st.steering || '—',
			                          st.steering == 'active' ? actions.GOOD : actions.BAD) ],
			[ _('Активная нода'), E('strong', {}, st.active_node || '—') ],
			[ _('Ноды'),         (st.node_count || 0) + '' ],
			[ _('Списки'),       st.geosite
			                       ? actions.badge(Math.round(st.geosite / 1024) + ' КБ', actions.GOOD)
			                       : actions.badge(_('не загружены'), actions.WARN) ]
		];

		return E('table', { 'class': 'table' }, rows.map(function(r) {
			return E('tr', { 'class': 'tr' }, [
				E('td', { 'class': 'td left', 'width': '33%' }, r[0]),
				E('td', { 'class': 'td left' }, r[1])
			]);
		}));
	},

	// ---- nodes as cards ----------------------------------------------------

	renderCard: function(n, active, pings) {
		var self = this;
		var isActive = (n.tag === active);
		var entry = pings ? pings[n.tag] : null;

		var border = isActive ? 'var(--primary, #5bc0de)'
		           : n.supported ? 'var(--border-color-medium, #444)'
		           : 'var(--border-color-low, #333)';

		var head = E('div', {
			'style': 'display:flex;justify-content:space-between;align-items:flex-start;gap:.5em'
		}, [
			E('strong', { 'style': 'word-break:break-word' }, n.tag),
			pingBadge(entry)
		]);

		var meta = E('div', { 'style': 'opacity:.75;font-size:90%;margin:.4em 0' }, [
			E('div', {}, n.type + (n.security && n.security != 'none' ? ' / ' + n.security : '')),
			E('div', {}, n.server ? (n.server + ':' + n.server_port) : '—')
		]);

		var foot;

		if (!n.supported) {
			foot = E('div', { 'style': 'margin-top:.5em' },
				actions.badge(_('недоступна: ') + (n.reason || _('причина неизвестна')),
				              actions.WARN));
		}
		else {
			foot = E('div', { 'style': 'display:flex;gap:.4em;margin-top:.5em' }, [
				E('button', {
					'class': 'cbi-button cbi-button-neutral',
					'click': ui.createHandlerFn(this, function() {
						return call.ping(n.tag).then(function() { return self.refresh(); });
					})
				}, _('Замерить')),
				E('button', {
					'class': 'cbi-button ' + (isActive ? 'cbi-button-positive' : 'cbi-button-action'),
					'disabled': isActive || null,
					'click': ui.createHandlerFn(this, function() {
						return actions.task(_('Переключение ноды'), function() {
							return call.switchTo(n.tag);
						}).then(function() { return self.refresh(); }).catch(function() {});
					})
				}, isActive ? _('Активна') : _('Выбрать'))
			]);
		}

		return E('div', {
			'style': 'flex:1 1 20em;min-width:18em;border:1px solid ' + border + ';' +
			         'border-radius:6px;padding:.75em;' +
			         (n.supported ? '' : 'opacity:.6;') +
			         (isActive ? 'box-shadow:0 0 0 1px ' + border + ' inset;' : '')
		}, [ head, meta, foot ]);
	},

	renderNodes: function(data) {
		var self = this;
		var nodes = data.nodes || [];

		if (!nodes.length)
			return E('p', {}, _('Список нод пуст — импортируйте подписку или обновите её.'));

		return E('div', {
			'style': 'display:flex;flex-wrap:wrap;gap:.75em'
		}, nodes.map(function(n) {
			return self.renderCard(n, data.active, data.pings);
		}));
	},

	// ---- plumbing ----------------------------------------------------------

	// Measure anything that has never been measured, or whose result went
	// stale, and do it once per page rather than on every refresh.
	autoMeasure: function(data) {
		if (this.measureRequested || data.measuring)
			return;

		var now = Date.now() / 1000;
		var pings = data.pings || {};

		var pending = (data.nodes || []).filter(function(n) {
			if (!n.supported)
				return false;
			var e = pings[n.tag];
			return !e || (now - (e.at || 0)) > PING_TTL;
		});

		if (!pending.length)
			return;

		this.measureRequested = true;
		return call.pingAll();
	},

	refresh: function() {
		var self = this;
		return Promise.all([ call.status(), call.nodes() ]).then(function(data) {
			dom.content(self.subsBox,   self.renderSubs(data[0]));
			dom.content(self.statusBox, self.renderStatus(data[0]));
			dom.content(self.nodesBox,  self.renderNodes(data[1]));
			dom.content(self.measureNote, data[1].measuring
				? E('em', { 'class': 'spinning' }, _('идёт замер нод...'))
				: '');
			self.autoMeasure(data[1]);
		});
	},

	render: function(data) {
		var self = this;

		this.measureRequested = false;
		this.subsBox      = E('div', {}, this.renderSubs(data[0]));
		this.statusBox    = E('div', {}, this.renderStatus(data[0]));
		this.nodesBox     = E('div', {}, this.renderNodes(data[1]));
		this.measureNote  = E('span', { 'style': 'margin-left:.75em' }, '');

		this.autoMeasure(data[1]);

		poll.add(function() { return self.refresh(); }, 5);

		return E([], [
			E('h2', {}, _('Mirax')),
			E('p', { 'class': 'cbi-section-descr' },
				_('Управление Xray поверх подписки. Трафик из списков идёт через VPN, ' +
				  'остальной — напрямую, где его обрабатывает zapret2.')),

			actions.bar(function() { return self.refresh(); }),

			E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, _('Подписки')),
				this.subsBox
			]),

			E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, _('Состояние')),
				this.statusBox
			]),

			E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, [
					_('Ноды'),
					E('button', {
						'class': 'cbi-button cbi-button-neutral',
						'style': 'margin-left:1em;font-weight:normal',
						'click': ui.createHandlerFn(this, function() {
							return call.pingAll().then(function() { return self.refresh(); });
						})
					}, _('Замерить все')),
					this.measureNote
				]),
				this.nodesBox
			])
		]);
	},

	handleSave: null,
	handleSaveApply: null,
	handleReset: null
});
