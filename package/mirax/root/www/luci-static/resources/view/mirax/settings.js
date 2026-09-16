'use strict';
'require view';
'require form';
'require tools.widgets as widgets';
'require ui';
'require mirax.actions as actions';

var call = actions.call;

return view.extend({
	render: function() {
		var m, s, o;

		m = new form.Map('mirax', _('Настройки Mirax'),
			_('Подписка, туннель и параметры прозрачного прокси.'));

		s = m.section(form.NamedSection, 'main', 'main', _('Основное'));

		o = s.option(form.Flag, 'enabled', _('Включить VPN'),
			_('Выключено — Xray может работать, но клиенты в туннель не направляются.'));
		o.rmempty = false;

		o = s.option(form.Value, 'subscription_url', _('URL подписки'),
			_('Адрес подписки как есть. HWID устройства сохраняется между обновлениями.'));
		o.placeholder = 'https://provider.example/abcdef';

		o = s.option(form.Value, 'active_node', _('Активная нода'),
			_('Обычно меняется на вкладке «Обзор». Здесь — на случай ручной правки.'));
		o.rmempty = true;

		s = m.section(form.NamedSection, 'main', 'main', _('DNS'));

		o = s.option(form.Flag, 'dns_hijack', _('Перехватывать DNS'),
			_('dnsmasq начинает спрашивать Xray, тот резолвит по DoH. Снимает подмену ответов провайдером.'));
		o.rmempty = false;

		// Editable combobox: pick a known resolver or type your own.
		o = s.option(form.Value, 'dns_upstream', _('DoH-сервер'),
			_('Можно выбрать из списка или вписать свой адрес — ' +
			  'полный URL или просто хост, тогда путь /dns-query подставится сам.'));
		o.depends('dns_hijack', '1');
		o.placeholder = 'https://dns.google/dns-query';
		[
			[ 'https://dns.google/dns-query',          'Google' ],
			[ 'https://cloudflare-dns.com/dns-query',  'Cloudflare' ],
			[ 'https://dns.quad9.net/dns-query',       'Quad9 (фильтрует вредоносные)' ],
			[ 'https://dns.adguard-dns.com/dns-query', 'AdGuard (режет рекламу)' ],
			[ 'https://doh.opendns.com/dns-query',     'OpenDNS' ],
			[ 'https://dns.controld.com/comss',        'Comss.one (обходит часть блокировок)' ],
			[ 'https://dns.nextdns.io',                'NextDNS' ]
		].forEach(function(p) { o.value(p[0], p[1] + ' — ' + p[0]); });

		o = s.option(form.Value, 'dns_bootstrap', _('Bootstrap DNS'),
			_('Обычный UDP-резолвер: им находится сам DoH-сервер, ' +
			  'через него же отвечает перехват DNS, пока туннель поднимается.'));
		o.depends('dns_hijack', '1');
		o.placeholder = '9.9.9.9';
		o.datatype = 'ipaddr';
		[
			[ '9.9.9.9',         'Quad9' ],
			[ '1.1.1.1',         'Cloudflare' ],
			[ '8.8.8.8',         'Google' ],
			[ '77.88.8.8',       'Яндекс' ],
			[ '94.140.14.14',    'AdGuard' ],
			[ '208.67.222.222',  'OpenDNS' ]
		].forEach(function(p) { o.value(p[0], p[1] + ' — ' + p[0]); });

		o = s.option(form.Value, 'dns_listen', _('Адрес прослушивания'));
		o.depends('dns_hijack', '1');
		o.placeholder = '127.0.0.42';
		o.datatype = 'ipaddr';

		s = m.section(form.NamedSection, 'main', 'main', _('Прозрачный прокси'));

		o = s.option(form.Value, 'tproxy_port', _('Порт tproxy'));
		o.placeholder = '1602';
		o.datatype = 'port';

		o = s.option(widgets.DeviceSelect, 'lan_device', _('LAN-интерфейс'),
			_('В туннель направляется только трафик, пришедший с этого интерфейса.'));
		o.noaliases = true;
		o.nobridges = false;
		o.default = 'br-lan';

		o = s.option(form.Value, 'route_mark', _('fwmark'));
		o.placeholder = '0x1602';

		o = s.option(form.Value, 'route_table', _('Таблица маршрутизации'));
		o.placeholder = '1602';
		o.datatype = 'uinteger';

		s = m.section(form.NamedSection, 'main', 'main', _('Прочее'));

		o = s.option(form.ListValue, 'log_level', _('Уровень логов Xray'));
		[ 'debug', 'info', 'warning', 'error', 'none' ].forEach(function(l) { o.value(l, l); });

		o = s.option(form.Value, 'ruleset_cache_ttl', _('Время жизни кеша списков, с'),
			_('Пока кеш свежее этого возраста, списки не перекачиваются.'));
		o.placeholder = '600';
		o.datatype = 'uinteger';

		o = s.option(form.Value, 'bootstrap_port', _('Порт bootstrap-туннеля'),
			_('Временный SOCKS, через который качаются списки и замеряется задержка. Поднимается только на время операции.'));
		o.placeholder = '1603';
		o.datatype = 'port';

		return m.render().then(function(rendered) {
			return E([], [ actions.bar(), rendered ]);
		});
	},

	// handleSave only stages the edits - committing them is what the base
	// handleSaveApply does, and this page replaces it. Commit and rebuild
	// happen together on the router so they cannot get out of order; if that
	// fails, say why and fall back to LuCI's own apply rather than leaving
	// the edit staged in silence.
	handleSaveApply: function(ev, mode) {
		return this.handleSave(ev).then(function() {
			return call.saveApply();
		}).then(function(res) {
			if (!res || res.success !== true)
				throw new Error((res && res.output) || 'save_apply gave no answer');

			ui.addNotification(null, E('p', _('Применено')), 'info');
			window.setTimeout(function() { window.location.reload(); }, 800);
		}).catch(function(err) {
			ui.addNotification(null, [
				E('p', _('Mirax не смог применить: ') + (err.message || err)),
				E('p', _('Фиксирую изменения штатным способом LuCI.'))
			], 'warning');
			return ui.changes.apply(mode == '0');
		});
	}

});
