'use strict';
'require baseclass';
'require dom';
'require poll';
'require rpc';
'require ui';

// Shared by every Mirax tab: the RPC surface, the power button, and the strip
// that shows what the router is doing right now.
//
// Anything that changes something runs on the router as a background job. The
// page starts it and follows along, so a slow provider does not turn into a
// timeout, and reloading or switching tabs picks the same job up again.

var call = {
	status:  rpc.declare({ object: 'luci.mirax', method: 'status' }),
	nodes:   rpc.declare({ object: 'luci.mirax', method: 'nodes' }),
	catalog: rpc.declare({ object: 'luci.mirax', method: 'catalog' }),
	logs:    rpc.declare({ object: 'luci.mirax', method: 'logs' }),
	job:     rpc.declare({ object: 'luci.mirax', method: 'job', expect: { job: {} } }),
	run:     rpc.declare({ object: 'luci.mirax', method: 'run', params: [ 'action', 'args' ] }),
	pingAll: rpc.declare({ object: 'luci.mirax', method: 'ping_all' })
};

// rpcd keeps form edits in the browser session; only a commit made in that
// same session writes them out. `uci commit` on the router would not see them.
var callCommit = rpc.declare({
	object: 'uci', method: 'commit', params: [ 'config' ], reject: true
});

// While it runs, when it worked, when it did not.
var LABELS = {
	apply:      [ _('Применяю настройки'),  _('Настройки применены'),         _('Настройки сохранены, но применить их не удалось') ],
	update:     [ _('Обновляю подписку'),   _('Подписка и списки обновлены'), _('Не удалось обновить подписку') ],
	enable:     [ _('Включаю VPN'),         _('VPN включён'),                 _('Не удалось включить VPN') ],
	disable:    [ _('Выключаю VPN'),        _('VPN выключен'),                _('Не удалось выключить VPN') ],
	restart:    [ _('Перезапускаю VPN'),    _('VPN перезапущен'),             _('Не удалось перезапустить VPN') ],
	'switch':   [ _('Переключаю ноду'),     _('Нода переключена'),            _('Не удалось переключить ноду, осталась прежняя') ],
	sub_import: [ _('Загружаю подписку'),   _('Подписка добавлена'),          _('Не удалось добавить подписку') ],
	sub_use:    [ _('Переключаю подписку'), _('Подписка переключена'),        _('Не удалось переключить подписку') ],
	sub_del:    [ _('Удаляю подписку'),     _('Подписка удалена'),            _('Не удалось удалить подписку') ]
};

// What the usual failures mean and what to do about them. The log lines stay
// underneath for the unusual ones.
var REASONS = [
	[ /provider refused: (.*) \(previous list kept\)/, _('Провайдер отказал: %s. Прежний список нод сохранён.') ],
	[ /subscription download failed/,         _('Сервер подписки не ответил. Проверьте ссылку и попробуйте ещё раз.') ],
	[ /empty response|neither a URI list/,    _('По этой ссылке нет подписки. Проверьте, что она скопирована целиком.') ],
	[ /no VLESS nodes/,                       _('В подписке нет нод VLESS, а другие Mirax не поддерживает.') ],
	[ /is missing - install the Xray/,        _('Xray не установлен.') ],
	[ /the previous one is running again/,    _('С новыми настройками Xray не запустился. VPN работает на прежних.') ],
	[ /leaving the running one alone/,        _('Новый Xray не запустился. VPN работает на прежних настройках.') ],
	[ /xray rejected the generated config/,   _('Xray не принял настройки. VPN работает на прежних.') ],
	[ /another mirax operation/,              _('Роутер занят другим действием. Попробуйте через минуту.') ]
];

function reason(lines) {
	var text = lines.join('\n');
	for (var i = 0; i < REASONS.length; i++) {
		var m = text.match(REASONS[i][0]);
		if (m)
			return REASONS[i][1].format(m[1] || '');
	}
	return null;
}

var strip = null,      // the DOM node of the strip on this page
    following = null;  // id of the job being followed

function show(state, title, lines, closable, hint) {
	if (!strip)
		return;

	strip.className = 'mx-card mx-job mx-on ' + (state || '');
	dom.content(strip, [
		E('div', { 'class': 'mx-row' }, [
			E('div', { 'class': 'mx-grow' + (state ? '' : ' spinning') }, [
				(state && hint) ? E('b', {}, title) : title,
				hint ? E('div', {}, hint) : ''
			]),
			closable ? E('button', {
				'class': 'cbi-button', 'type': 'button',
				'click': function() { strip.className = 'mx-card mx-job'; }
			}, _('Закрыть')) : ''
		]),
		(lines && lines.length) ? E('pre', {}, lines.join('\n')) : ''
	]);
}

function pause(ms) {
	return new Promise(function(resolve) { window.setTimeout(resolve, ms); });
}

function follow(id, action) {
	var label = LABELS[action] || [ action, _('Готово'), _('Не получилось') ];
	var misses = 0;

	following = id;
	show('', label[0] + '…');

	function step() {
		return L.resolveDefault(call.job(), null).then(function(job) {
			// uhttpd or rpcd may be restarting under us; that is not a failure.
			if (!job || job.id != id) {
				if (++misses > 20)
					throw new Error(_('Роутер не отвечает'));
				return pause(1000).then(step);
			}
			misses = 0;

			if (job.running) {
				show('', label[0] + '…', job.output.slice(-1));
				return pause(1000).then(step);
			}

			following = null;
			if (job.success) {
				show('mx-ok', label[1]);
				window.setTimeout(function() {
					if (strip && !following && strip.classList.contains('mx-ok'))
						strip.className = 'mx-card mx-job';
				}, 4000);
			}
			else {
				show('mx-bad', label[2], job.output, true, reason(job.output));
			}
			return job.success;
		});
	}

	return step().catch(function(err) {
		following = null;
		show('mx-bad', err.message || String(err), null, true);
		return false;
	});
}

// Start an action. Resolves to true when it succeeded; a failure is already on
// the screen by then, so callers only decide what to refresh.
function run(action /*, args... */) {
	var args = Array.prototype.slice.call(arguments, 1);

	return call.run(action, args).then(function(res) {
		// Settings are stored by now. Being told to come back later would
		// leave them unapplied, so wait for whatever is running instead.
		if (res && res.busy && action == 'apply')
			return call.job().then(function(job) {
				return job.running ? follow(job.id, job.action) : pause(1000);
			}).then(function() { return run('apply'); });

		if (!res || !res.success) {
			show('mx-warn', (res && res.output) || _('Роутер не ответил'), null, true);
			return false;
		}
		return follow(res.id, action);
	}).catch(function(err) {
		show('mx-bad', err.message || String(err), null, true);
		return false;
	});
}

function jobStrip(job) {
	strip = E('div', { 'class': 'mx-card mx-job', 'role': 'status', 'aria-live': 'polite' });
	if (job && job.running && !following)
		window.setTimeout(function() { follow(job.id, job.action); }, 0);
	return strip;
}

// What the status adds up to, in one word for the colour and one line of text.
function summary(st) {
	if (!st.installed)
		return { cls: 'mx-bad', text: _('Xray не установлен'),
		         hint: _('Поставьте его скриптом scripts/install-xray.sh, без него VPN не поднимется.') };
	if (!st.enabled)
		return { cls: '', text: _('VPN выключен'), hint: _('Весь трафик идёт напрямую.') };
	if (st.stopped)
		return { cls: 'mx-warn', text: _('VPN остановлен'),
		         hint: _('Остановлен командой mirax stop. Весь трафик идёт напрямую.') };
	if (st.engine && st.steering)
		return { cls: 'mx-ok', text: _('VPN работает'), hint: '' };
	if (!st.subs.length)
		return { cls: 'mx-warn', text: _('Нет подписки'), hint: _('Добавьте подписку, чтобы VPN заработал.') };
	return { cls: 'mx-bad', text: _('VPN не работает'),
	         hint: _('Роутер сам пробует его поднять. Пока трафик идёт напрямую.') };
}

function powerButton(st, after) {
	var on = st.enabled && !st.stopped;
	return E('button', {
		'type': 'button',
		'class': 'cbi-button mx-power ' + (on ? 'cbi-button-negative' : 'cbi-button-positive'),
		'disabled': (!on && !(st.subs || []).length) ? '' : null,
		'click': ui.createHandlerFn(this, function() {
			return run(on ? 'disable' : 'enable').then(after);
		})
	}, on ? _('Выключить VPN') : _('Включить VPN'));
}

function wrap(children) {
	return E('div', { 'class': 'mirax' }, [
		E('link', { 'rel': 'stylesheet', 'href': L.resource('mirax/style.css') + '?v=0.2.0' })
	].concat(children));
}

// The compact bar on top of the tabs that are not the overview.
function bar() {
	var box = E('div', { 'class': 'mx-card' }, E('span', { 'class': 'mx-dim' }, _('Загрузка…')));
	var last = '';

	function refresh() {
		return L.resolveDefault(call.status(), null).then(function(st) {
			if (!st)
				return;
			var s = summary(st);
			var key = JSON.stringify([ s, st.active_node, st.enabled, st.stopped, !st.subs.length ]);
			if (key == last)
				return;
			last = key;

			box.className = 'mx-card mx-hero ' + s.cls;
			dom.content(box, E('div', { 'class': 'mx-row' }, [
				E('div', { 'class': 'mx-grow' }, [
					E('span', { 'class': 'mx-dot' }), E('b', {}, s.text),
					st.active_node ? E('span', { 'class': 'mx-dim' }, ' · ' + st.active_node) : ''
				]),
				E('button', {
					'type': 'button', 'class': 'cbi-button',
					'disabled': st.subs.length ? null : '',
					'click': ui.createHandlerFn(this, function() { return run('update').then(refresh); })
				}, _('Обновить подписку')),
				powerButton(st, refresh)
			]));
		});
	}

	var head = E('div', {}, [ box, jobStrip() ]);
	call.job().then(function(job) {
		if (job && job.running && !following)
			follow(job.id, job.action).then(refresh);
	}).catch(function() {});
	refresh();
	poll.add(refresh, 10);
	return head;
}

// For the form pages: stage, commit in this session, rebuild, report.
function saveApply(page, ev) {
	return page.handleSave(ev).then(function() {
		return callCommit('mirax');
	}).then(function() {
		ui.changes.setIndicator(0);
		return run('apply');
	}).then(function() {
		if (strip)
			strip.scrollIntoView({ behavior: 'smooth', block: 'center' });
	});
}

return baseclass.extend({
	call:        call,
	run:         run,
	bar:         bar,
	wrap:        wrap,
	summary:     summary,
	jobStrip:    jobStrip,
	powerButton: powerButton,
	saveApply:   saveApply
});
