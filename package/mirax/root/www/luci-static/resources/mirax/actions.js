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
	lists:   rpc.declare({ object: 'luci.mirax', method: 'lists' }),
	where:   rpc.declare({ object: 'luci.mirax', method: 'where', params: [ 'site' ] }),
	logs:    rpc.declare({ object: 'luci.mirax', method: 'logs' }),
	job:     rpc.declare({ object: 'luci.mirax', method: 'job', expect: { job: {} } }),
	run:     rpc.declare({ object: 'luci.mirax', method: 'run', params: [ 'action', 'args' ] }),
	pingAll: rpc.declare({ object: 'luci.mirax', method: 'ping_all' }),
	zapret:      rpc.declare({ object: 'luci.mirax', method: 'zapret' }),
	zapretFiles: rpc.declare({ object: 'luci.mirax', method: 'zapret_files' }),
	zapretSave:  rpc.declare({ object: 'luci.mirax', method: 'zapret_save', params: [ 'lists', 'strategies', 'options' ] })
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
	sub_del:    [ _('Удаляю подписку'),     _('Подписка удалена'),            _('Не удалось удалить подписку') ],
	xray_update:     [ _('Обновляю Xray, это займёт минуту-две'), _('Стоит последняя версия Xray'), _('Не удалось обновить Xray') ],
	xray_rollback:   [ _('Возвращаю прежнюю версию Xray'), _('Прежняя версия Xray возвращена'), _('Не удалось вернуть прежнюю версию Xray') ],
	zapret_enable:   [ _('Включаю Zapret'),        _('Zapret включён'),              _('Не удалось включить Zapret') ],
	zapret_disable:  [ _('Выключаю Zapret'),       _('Zapret выключен'),             _('Не удалось выключить Zapret') ],
	zapret_save:     [ _('Проверяю и применяю'),   _('Сохранено и работает'),        _('Не сохранено, Zapret работает как раньше') ],
	zapret_update:   [ _('Обновляю Zapret'),       _('Стоит последняя версия'),      _('Не удалось обновить Zapret, осталась прежняя версия') ],
	zapret_rollback: [ _('Возвращаю прежнюю версию'), _('Прежняя версия возвращена'), _('Не удалось вернуть прежнюю версию') ],
	zapret_test:     [ _('Проверяю сайты'),        _('Проверка закончена'),          _('Не удалось проверить сайты') ],
	zapret_import:   [ _('Переношу настройки zapret2'), _('Zapret теперь работает внутри Mirax'), _('Перенести не удалось, отдельный zapret2 работает как раньше') ],
	zapret_giveback: [ _('Возвращаю отдельный zapret2'), _('Отдельный zapret2 снова работает'), _('Не удалось вернуть отдельный zapret2') ]
};

// What the usual failures mean and what to do about them. The log lines stay
// underneath for the unusual ones.
var REASONS = [
	[ /but the VPN did not come up yet/,      _('Новая версия Xray не заработала. Прежняя возвращена, роутер поднимает VPN.') ],
	[ /the VPN did not come up yet/,          _('Эта версия Xray не заработала. Трафик идёт напрямую.') ],
	[ /went back to Xray (\S+)/,              _('Новая версия не справилась, роутер вернул Xray %s. VPN работает.') ],
	[ /does not get through to the node, the present one does/, _('Новая версия не соединяется с вашей нодой, поэтому осталась прежняя.') ],
	[ /the node does not answer now/,         _('Нода сейчас не отвечает, и проверить новую версию не на чем. Смените ноду или попробуйте позже.') ],
	[ /Xray \S+ does not take this config/,   _('Новая версия не принимает ваши настройки, поэтому осталась прежняя.') ],
	[ /are needed to try a new Xray/,         _('Мало свободной памяти, чтобы проверить новую версию. Переключите ноду или попробуйте позже.') ],
	[ /a second Xray needs (\d+KB), only (\d+KB)/, _('На роутере не хватает места: на время обновления нужны обе версии Xray.') ],
	[ /cannot be unpacked or does not run/,   _('Новая версия не запускается на этом роутере, осталась прежняя.') ],
	[ /Xray download (failed|is damaged)/,    _('Не удалось скачать Xray. Ничего не изменено, попробуйте позже.') ],
	[ /cannot find an Xray/,                  _('Не удалось узнать, какие есть версии Xray. Ничего не изменено, попробуйте позже.') ],
	[ /only (\d+) site\(s\) answer/,         _('После замены открылось меньше сайтов, поэтому роутер вернул всё как было.') ],
	[ /does not take these strategies/,       _('Новая версия не принимает ваши стратегии, осталась прежняя.') ],
	[ /nfqws2 does not accept ([^:]+)/,       _('В стратегии %s ошибка, подробности ниже.') ],
	[ /nft does not accept the rules/,        _('Ошибка в строке @match одной из стратегий, подробности ниже.') ],
	[ /zapret: (?:ERROR: )?.*there is no list "([^"]+)"/, _('Стратегия ссылается на список «%s», которого нет.') ],
	[ /cannot reach the release page|zapret: the download failed/, _('Не удалось скачать Zapret ни напрямую, ни через VPN. Попробуйте позже.') ],
	[ /release page makes no sense|download is damaged/, _('Вместо Zapret пришло что-то другое. Ничего не изменено, попробуйте позже.') ],
	[ /a match only selects packets/,         _('Строка @match должна только выбирать трафик, без drop, accept и подобных слов.') ],
	[ /MODE_FILTER=/,                         _('В отдельном zapret2 сайты выбираются способом, который перенести нельзя. Он работает как раньше.') ],
	[ /no space left/,                        _('На роутере не хватает места, ничего не изменено.') ],
	[ /needs \d+KB, only/,                    _('На роутере не хватает места.') ],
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
	// While it is running it is there, whatever the file is doing.
	if (!st.installed && !st.engine)
		return { cls: 'mx-bad', text: _('Xray не установлен'),
		         hint: _('Без него VPN не поднимется. Кнопка «Установить» внизу вкладки «Обзор».') };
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
		E('link', { 'rel': 'stylesheet', 'href': L.resource('mirax/style.css') + '?v=0.4.0' })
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

// The bare name in what people type or paste, the way the router reads it
// (clean_domain in mirax.uc), or null when there is none.
function domain(s) {
	s = s.trim().replace(/^[a-z][a-z0-9+.-]*:\/\//i, '').replace(/[\/?#].*$/, '').replace(/^[^@]*@/, '')
		.replace(/:\d+$/, '').replace(/^(\*?\.)+/, '').replace(/\.+$/, '').toLowerCase();
	// The browser knows how to write names like "сайт.рф" for the wire.
	if (/[^ -~]/.test(s)) {
		try { s = new URL('http://' + s).hostname; } catch (e) { return null; }
	}
	return (!s || /^[\d.]+$/.test(s) ||
		!/^[a-z0-9_]([a-z0-9_-]*[a-z0-9_])?(\.[a-z0-9_]([a-z0-9_-]*[a-z0-9_])?)*$/.test(s)) ? null : s;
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
	domain:      domain,
	run:         run,
	bar:         bar,
	wrap:        wrap,
	summary:     summary,
	jobStrip:    jobStrip,
	powerButton: powerButton,
	saveApply:   saveApply
});
