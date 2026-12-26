'use strict';
'require view';
'require form';
'require uci';
'require ui';
'require mirax.actions as mirax';

// The same rules the router applies (mirax.uc), so that a typo is pointed out
// here instead of being skipped silently there.
function badDomain(s) {
	s = s.replace(/^[a-z][a-z0-9+.-]*:\/\//i, '').replace(/[\/?#].*$/, '').replace(/^[^@]*@/, '')
	     .replace(/:\d+$/, '').replace(/^(\*?\.)+/, '').replace(/\.+$/, '');
	return /^[\d.]+$/.test(s) ||
		!/^[a-z0-9_]([a-z0-9_-]*[a-z0-9_])?(\.[a-z0-9_]([a-z0-9_-]*[a-z0-9_])?)*$/i.test(s);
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

var NOT_DOMAIN = _('Не похоже на домен'), NOT_SUBNET = _('Не похоже на адрес IPv4 или подсеть');

return view.extend({
	load: function() {
		return Promise.all([ mirax.call.catalog(), uci.load('mirax') ]);
	},

	render: function(res) {
		var m, s, o;
		var portal = uci.get('mirax', 'main', 'portal_domain') || 'mirax.cfg';
		var port = uci.get('mirax', 'main', 'portal_port') || '80';

		m = new form.Map('mirax');

		s = m.section(form.NamedSection, 'routing', 'routing', _('Готовые списки'),
			_('Сайты из отмеченных списков идут через VPN, остальное напрямую.'));

		o = s.option(form.MultiValue, 'community', _('Вести через VPN'));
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

		s = m.section(form.NamedSection, 'routing', 'routing', _('Свои правила'),
			_('По одной записи в строке. Чтобы временно отключить запись, поставьте перед ней #.'));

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

		textList(s, 'domain', _('Домены через VPN'), null, 'example.com', badDomain, NOT_DOMAIN).rows = 5;
		textList(s, 'subnet', _('Подсети через VPN'), null, '203.0.113.0/24', badSubnet, NOT_SUBNET).rows = 3;

		return m.render().then(function(rendered) {
			return mirax.wrap([ E('h2', {}, _('Маршрутизация')), mirax.bar(), rendered ]);
		});
	},

	handleSaveApply: function(ev) {
		return mirax.saveApply(this, ev);
	}
});
