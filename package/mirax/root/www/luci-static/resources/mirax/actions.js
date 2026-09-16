'use strict';
'require baseclass';
'require ui';
'require rpc';

// Shared bits for every Mirax tab: the RPC surface, a uniform way to run a
// slow backend command, and the action bar itself - the buttons belong on
// each page, not only on the overview.

var call = {
	status:    rpc.declare({ object: 'luci.mirax', method: 'status' }),
	nodes:     rpc.declare({ object: 'luci.mirax', method: 'nodes' }),
	catalog:   rpc.declare({ object: 'luci.mirax', method: 'catalog' }),
	subs:      rpc.declare({ object: 'luci.mirax', method: 'subs' }),
	logs:      rpc.declare({ object: 'luci.mirax', method: 'logs' }),
	update:    rpc.declare({ object: 'luci.mirax', method: 'update' }),
	apply:     rpc.declare({ object: 'luci.mirax', method: 'apply' }),
	saveApply: rpc.declare({ object: 'luci.mirax', method: 'save_apply' }),
	start:     rpc.declare({ object: 'luci.mirax', method: 'start' }),
	stop:      rpc.declare({ object: 'luci.mirax', method: 'stop' }),
	pingAll:   rpc.declare({ object: 'luci.mirax', method: 'ping_all' }),
	ping:      rpc.declare({ object: 'luci.mirax', method: 'ping',        params: [ 'node' ] }),
	switchTo:  rpc.declare({ object: 'luci.mirax', method: 'switch_node', params: [ 'node' ] }),
	subAdd:    rpc.declare({ object: 'luci.mirax', method: 'sub_add',     params: [ 'name', 'url' ] }),
	subUse:    rpc.declare({ object: 'luci.mirax', method: 'sub_use',     params: [ 'id' ] }),
	subDel:    rpc.declare({ object: 'luci.mirax', method: 'sub_del',     params: [ 'id' ] })
};

function badge(text, cls, title) {
	return E('span', {
		'class': 'label ' + cls,
		'style': 'padding:2px 8px;border-radius:3px;white-space:nowrap',
		'title': title || ''
	}, text);
}

// Runs a backend call behind a modal and reports the tail of its output.
function task(label, fn) {
	ui.showModal(label, [
		E('p', { 'class': 'spinning' }, _('Выполняется, это может занять до минуты...'))
	]);

	return Promise.resolve(fn()).then(function(res) {
		ui.hideModal();
		if (res && res.success !== false)
			ui.addNotification(null, E('p', label + ': ' + _('готово')), 'info');
		else
			ui.addNotification(null, [
				E('p', label + ': ' + _('ошибка')),
				E('pre', { 'style': 'white-space:pre-wrap' },
				  (res && res.output) ? res.output : _('нет вывода'))
			], 'error');
		return res;
	}).catch(function(err) {
		ui.hideModal();
		ui.addNotification(null, E('p', label + ': ' + err.message), 'error');
		throw err;
	});
}

// The bar sits at the top of every tab: these are the actions you reach for,
// and hunting for them under a long form is needless work.
//
// `after` is called once a command finishes, so a page can refresh itself.
function bar(after) {
	function run(label, fn) {
		return function() {
			return task(label, fn).then(function() {
				if (typeof after == 'function')
					return after();
			}).catch(function() {});
		};
	}

	return E('div', {
		'class': 'cbi-section',
		'style': 'display:flex;flex-wrap:wrap;gap:.5em;align-items:center;' +
		         'margin:0 0 1em 0;padding:.6em .8em;border-radius:6px;' +
		         'border:1px solid var(--border-color-medium, #444)'
	}, [
		E('button', {
			'class': 'cbi-button cbi-button-action',
			'click': ui.createHandlerFn(this, run(_('Обновление подписки'), call.update))
		}, _('Обновить подписку')),

		E('button', {
			'class': 'cbi-button cbi-button-action',
			'click': ui.createHandlerFn(this, run(_('Применение конфига'), call.apply))
		}, _('Применить конфиг')),

		E('button', {
			'class': 'cbi-button cbi-button-positive',
			'click': ui.createHandlerFn(this, run(_('Запуск'), call.start))
		}, _('Включить VPN')),

		E('button', {
			'class': 'cbi-button cbi-button-remove',
			'click': ui.createHandlerFn(this, run(_('Остановка'), call.stop))
		}, _('Выключить VPN'))
	]);
}

return baseclass.extend({
	call:  call,
	task:  task,
	bar:   bar,
	badge: badge,

	GOOD: 'label-success',
	WARN: 'label-warning',
	BAD:  'label-danger'
});
