'use strict';
'require view';
'require form';
'require uci';
'require ui';
'require mirax.actions as actions';

var call = actions.call;

// A UCI list edited as free text: one entry per line, blank lines and
// anything after # ignored. Keeping the comments in the stored list is what
// lets an entry be parked with a # instead of deleted.
function textList(section, name, title, description, placeholder) {
	var o = section.option(form.TextValue, name, title, description);

	o.rows = 10;
	o.monospace = true;
	o.placeholder = placeholder;

	o.cfgvalue = function(section_id) {
		var v = uci.get('mirax', section_id, name);
		if (v == null)
			return '';
		return (Array.isArray(v) ? v : [ v ]).join('\n');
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

return view.extend({
	load: function() {
		return call.catalog();
	},

	render: function(catalog) {
		var m, s;

		m = new form.Map('mirax', _('Маршрутизация'),
			_('Что уходит в VPN. Всё остальное идёт напрямую — там работает zapret2.'));

		s = m.section(form.NamedSection, 'routing', 'routing', _('Готовые списки'),
			_('Наборы доменов от itdoginfo/allow-domains. ' +
			  'Mirax скачивает их через сам VPN и держит локально, ' +
			  'поэтому недоступность источника не мешает Xray запуститься.'));

		var o = s.option(form.MultiValue, 'community', _('Что вести через VPN'));
		o.widget = 'checkbox';
		o.orientation = 'vertical';
		(catalog.sets || []).forEach(function(set) {
			o.value(set.name, set.label);
		});

		s = m.section(form.NamedSection, 'routing', 'routing', _('Свои правила'),
			_('По одной записи в строке. Пустые строки игнорируются, ' +
			  'строка с # в начале — комментарий: так запись можно временно ' +
			  'отключить, не удаляя её.'));

		textList(s, 'domain', _('Домены через VPN'),
			_('Домен и все его поддомены.'),
			'# соцсети\nexample.com\n# отключено до выходных\n#rutracker.org');

		textList(s, 'subnet', _('Подсети через VPN'),
			_('IP-диапазоны, которые нужно завернуть в туннель.'),
			'203.0.113.0/24\n# 198.51.100.0/24');

		textList(s, 'exclude_subnet', _('Исключения'),
			_('Всегда напрямую, даже если попали в список выше.'),
			'10.0.0.0/8\n192.168.0.0/16');

		// Per-person lists. They are merged into the same Xray config, but
		// each is edited on its own - here, or from its page on the local
		// domain, so nobody has to open the router admin panel.
		var portal = uci.get('mirax', 'main', 'portal_domain') || 'mirax.cfg';

		s = m.section(form.TypedSection, 'profile', _('Профили'),
			_('Отдельный список для каждого. Страница профиля открывается ' +
			  'по адресу <идентификатор>.' + portal + ' — идентификатор секции ' +
			  'и есть имя хоста, поэтому только строчные латинские буквы, ' +
			  'цифры и дефис.'));
		s.addremove = true;
		s.anonymous = false;
		s.addbtntitle = _('Добавить профиль');
		s.nodescriptions = true;

		o = s.option(form.Value, 'name', _('Кто это'));
		o.placeholder = _('Имя');

		o = s.option(form.Flag, 'enabled', _('Учитывать'));
		o.default = '1';
		o.rmempty = false;

		textList(s, 'domain', _('Домены через VPN'), null, 'example.com');
		textList(s, 'subnet', _('Подсети через VPN'), null, '203.0.113.0/24');

		// The action bar belongs on every tab, not only on the overview.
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
