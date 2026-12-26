'use strict';
'require view';
'require poll';
'require dom';
'require mirax.actions as mirax';

var call = mirax.call;

// "Sat Dec 26 01:15:46 2026 daemon.err mirax: text"
function miraxLine(line) {
	var m = line.match(/^\w+ (\w+ +\d+ [\d:]+) \d+ \w+\.(\w+) [^:]+: (.*)$/);
	return m ? { time: m[1], text: m[3], cls: m[2] == 'err' ? 'mx-bad' : '' } : { text: line };
}

// "2026/12/26 08:47:25.269918 [Warning] text"
function xrayLine(line) {
	var m = line.match(/^\d+\/(\d+\/\d+ [\d:]+)\S* (.*)$/);
	var text = m ? m[2] : line;
	return { time: m ? m[1] : '', text: text,
	         cls: /^\[Error\]|Failed/.test(text) ? 'mx-bad' : /^\[Warning\]/.test(text) ? 'mx-warn' : '' };
}

return view.extend({
	load: function() {
		return call.logs();
	},

	render: function(data) {
		var self = this;
		var box = E('div', { 'class': 'mx-log', 'tabindex': '0', 'role': 'log' });
		var source = E('select', { 'class': 'cbi-input-select', 'aria-label': _('Журнал') }, [
			E('option', { 'value': 'mirax' }, 'Mirax'),
			E('option', { 'value': 'xray' }, 'Xray')
		]);
		var problems = E('input', { 'type': 'checkbox', 'id': 'mx-problems' });
		var last = null;

		function draw() {
			var raw = data[source.value] || '';
			var key = source.value + problems.checked + raw;
			if (key === last)
				return;
			// Follow the end only while the reader is there.
			var follow = last === null || box.scrollHeight - box.scrollTop - box.clientHeight < 40;
			last = key;

			var lines = raw.split('\n').filter(function(l) { return l.trim(); })
				.map(source.value == 'mirax' ? miraxLine : xrayLine)
				.filter(function(l) { return !problems.checked || l.cls; });

			dom.content(box, lines.length ? lines.map(function(l) {
				return E('div', { 'class': l.cls || '' }, [ l.time ? E('time', {}, l.time) : '', l.text ]);
			}) : E('div', { 'class': 'mx-dim' }, problems.checked ? _('Ошибок нет.') : _('Записей пока нет.')));

			if (follow)
				box.scrollTop = box.scrollHeight;
		}

		source.addEventListener('change', function() { last = null; draw(); });
		problems.addEventListener('change', function() { last = null; draw(); });

		poll.add(function() {
			return call.logs().then(function(res) { data = res; draw(); });
		}, 5);
		window.setTimeout(draw, 0);

		return mirax.wrap([
			E('h2', {}, _('Журнал')),
			mirax.bar(),
			E('div', { 'class': 'mx-card' }, [
				E('div', { 'class': 'mx-row mx-head' }, [
					source,
					E('label', { 'for': 'mx-problems' }, [ problems, ' ', _('только ошибки') ])
				]),
				box
			])
		]);
	},

	handleSave: null,
	handleSaveApply: null,
	handleReset: null
});
