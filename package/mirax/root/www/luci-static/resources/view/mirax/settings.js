'use strict';
'require view';
'require form';
'require tools.widgets as widgets';
'require mirax.actions as mirax';

return view.extend({
	render: function() {
		var m, s, o;

		m = new form.Map('mirax');

		s = m.section(form.NamedSection, 'main', 'main');
		s.tab('dns', _('DNS'));
		s.tab('engine', _('Работа VPN'));
		s.tab('portal', _('Личные страницы'));
		s.tab('expert', _('Для опытных'));

		// ---- DNS ----
		o = s.taboption('dns', form.Flag, 'dns_hijack', _('Защищённый DNS'),
			_('Запросы идут по шифрованному каналу, и провайдер не может подменить ответы.'));
		o.default = '1';
		o.rmempty = false;

		o = s.taboption('dns', form.Value, 'dns_upstream', _('Сервер'),
			_('Выберите из списка или впишите свой: адрес целиком или только имя.'));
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
		].forEach(function(p) { o.value(p[0], p[1]); });

		o = s.taboption('dns', form.Value, 'dns_bootstrap', _('Запасной DNS'),
			_('Обычный DNS. Нужен, чтобы найти сам защищённый сервер, и выручает, если тот молчит.'));
		o.depends('dns_hijack', '1');
		o.placeholder = '9.9.9.9';
		o.datatype = 'ip4addr("nomask")';
		[
			[ '9.9.9.9',         'Quad9' ],
			[ '1.1.1.1',         'Cloudflare' ],
			[ '8.8.8.8',         'Google' ],
			[ '77.88.8.8',       'Яндекс' ],
			[ '94.140.14.14',    'AdGuard' ],
			[ '208.67.222.222',  'OpenDNS' ]
		].forEach(function(p) { o.value(p[0], p[1] + ' (' + p[0] + ')'); });

		// ---- engine ----
		o = s.taboption('engine', form.Flag, 'handover', _('Переключать без обрыва'),
			_('Новый Xray запускается рядом со старым, поэтому открытые соединения не рвутся. ' +
			  'На несколько секунд нужно около 50 МБ памяти. Если её нет, будет обычный перезапуск.'));
		o.default = '1';
		o.rmempty = false;

		o = s.taboption('engine', form.Value, 'memory_limit', _('Предел памяти Xray, МБ'),
			_('Пустое поле: роутер подберёт сам, около четверти всей памяти. 0: без предела.'));
		o.placeholder = _('авто');
		o.datatype = 'or(0, range(32, 4096))';

		o = s.taboption('engine', form.ListValue, 'log_level', _('Подробность журнала'));
		o.default = 'warning';
		o.value('error', _('Только ошибки'));
		o.value('warning', _('Ошибки и предупреждения'));
		o.value('info', _('Подробно'));
		o.value('debug', _('Для отладки'));
		o.value('none', _('Не вести'));

		o = s.taboption('engine', form.Flag, 'access_log', _('Записывать каждое соединение'),
			_('Журнал всех открытых сайтов. Хранится в памяти роутера, поэтому включайте ненадолго.'));
		o.default = '0';

		// ---- portal ----
		o = s.taboption('portal', form.Flag, 'portal_enabled', _('Личные страницы в домашней сети'),
			_('Каждый правит свой список без доступа к настройкам роутера. Пароля на страницах нет.'));
		o.default = '1';
		o.rmempty = false;

		o = s.taboption('portal', form.Value, 'portal_domain', _('Домен'));
		o.depends('portal_enabled', '1');
		o.placeholder = 'mirax.cfg';
		o.datatype = 'hostname';

		o = s.taboption('portal', form.Value, 'portal_ip', _('Адрес'),
			_('Свободный адрес из домашней сети.'));
		o.depends('portal_enabled', '1');
		o.placeholder = '192.168.0.2';
		o.datatype = 'ip4addr("nomask")';

		o = s.taboption('portal', form.Value, 'portal_port', _('Порт'));
		o.depends('portal_enabled', '1');
		o.placeholder = '80';
		o.datatype = 'port';

		// ---- expert ----
		o = s.taboption('expert', widgets.DeviceSelect, 'lan_device', _('Домашняя сеть'),
			_('В VPN попадает только трафик с этого интерфейса.'));
		o.noaliases = true;
		o.default = 'br-lan';

		o = s.taboption('expert', form.Value, 'dns_listen', _('Адрес DNS в Xray'));
		o.placeholder = '127.0.0.42';
		o.datatype = 'ip4addr("nomask")';

		o = s.taboption('expert', form.Value, 'tproxy_port', _('Порт прозрачного прокси'),
			_('При переключении без обрыва занимается ещё и порт на 2 больше.'));
		o.placeholder = '1602';
		o.datatype = 'range(1, 65533)';

		o = s.taboption('expert', form.Value, 'bootstrap_port', _('Порт проверочного туннеля'),
			_('Через него загружаются списки и замеряется задержка.'));
		o.placeholder = '1603';
		o.datatype = 'port';

		o = s.taboption('expert', form.Value, 'route_mark', _('Метка пакетов (fwmark)'));
		o.placeholder = '0x1602';
		o.validate = function(section_id, value) {
			return !value || /^(0x[0-9a-f]{1,8}|\d+)$/i.test(value) || _('Нужно число, например 0x1602');
		};

		o = s.taboption('expert', form.Value, 'route_table', _('Таблица маршрутизации'));
		o.placeholder = '1602';
		o.datatype = 'range(1, 65535)';

		return m.render().then(function(rendered) {
			return mirax.wrap([ E('h2', {}, _('Настройки')), mirax.bar(), rendered ]);
		});
	},

	handleSaveApply: function(ev) {
		return mirax.saveApply(this, ev);
	}
});
