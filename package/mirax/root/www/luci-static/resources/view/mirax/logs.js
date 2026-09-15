'use strict';
'require view';
'require poll';
'require dom';
'require mirax.actions as actions';

var call = actions.call;

return view.extend({
	load: function() {
		return call.logs();
	},

	render: function(data) {
		var box = E('pre', {
			'style': 'white-space:pre-wrap;word-break:break-word;max-height:60vh;overflow:auto',
			'wrap': 'off'
		}, (data && data.log) ? data.log : _('пусто'));

		poll.add(function() {
			return call.logs().then(function(res) {
				dom.content(box, (res && res.log) ? res.log : _('пусто'));
			});
		}, 5);

		return E([], [
			E('h2', {}, _('Журнал')),
			E('p', { 'class': 'cbi-section-descr' },
				_('Последние записи mirax и лог Xray.')),
			E('div', { 'class': 'cbi-section' }, box),
			actions.bar()
		]);
	},

	handleSave: null,
	handleSaveApply: null,
	handleReset: null
});
