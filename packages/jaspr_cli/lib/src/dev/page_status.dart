import 'dart:async';
import 'dart:convert';

import 'package:meta/meta.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf_web_socket/shelf_web_socket.dart';
import 'package:stream_channel/stream_channel.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'client_manager.dart';
import 'dev_workflow.dart';

/// The path the status indicator on the page connects to.
const String pageStatusPath = r'$jasprStatus';

/// The build and update state of `jaspr serve` that the status indicator
/// shows on the page.
class PageStatus {
  PageStatus({required this.autoUpdate});

  /// Whether a successful build is applied to the browsers automatically.
  final bool autoUpdate;

  /// Identifies this run of the dev workflow.
  ///
  /// A page that was loaded by an earlier run can't tell which build it shows.
  final String session = DateTime.now().microsecondsSinceEpoch.toRadixString(36);

  /// Whether the pages show the indicator.
  ///
  /// A page always connects, so that it can be shown without loading the page again.
  bool get isVisible => _isVisible;
  bool _isVisible = false;
  set isVisible(bool value) {
    if (_isVisible == value) return;
    _isVisible = value;
    notify();
  }

  final _changes = StreamController<void>.broadcast(sync: true);

  /// Emits whenever a page may have to show something else.
  Stream<void> get changes => _changes.stream;

  /// The number of successful builds since the initial build.
  int get build => _build;
  int _build = 0;

  /// When the last successful build finished.
  DateTime get builtAt => _builtAt;
  DateTime _builtAt = DateTime.now();

  /// Whether a build is running.
  bool get isBuilding => _isBuilding;
  bool _isBuilding = false;

  /// Whether the last build failed. The browsers keep the build before it.
  bool get hasFailed => _hasFailed;
  bool _hasFailed = false;

  /// Whether a build is being applied to the browsers, or is about to be.
  bool get isUpdating => _updates > 0 || _isUpdateExpected;
  int _updates = 0;

  /// Whether the update for the last build hasn't started yet.
  ///
  /// Without it, the pages would be outdated for a moment after every build.
  bool _isUpdateExpected = false;

  void buildStarted() {
    _isBuilding = true;
    _isUpdateExpected = false;
    notify();
  }

  void buildSucceeded() {
    _isBuilding = false;
    _hasFailed = false;
    _build++;
    _builtAt = DateTime.now();
    _isUpdateExpected = autoUpdate;
    notify();
  }

  void buildFailed() {
    _isBuilding = false;
    _hasFailed = true;
    notify();
  }

  final Set<PageTab> _tabs = {};

  /// The tabs a client waits for, by the id of its app.
  ///
  /// There is no entry if it is unknown which tabs keep the client from
  /// responding. The set is empty once all of them did what it waits for.
  final Map<String, Set<PageTab>> _stalledTabs = {};

  /// Adds a tab that shows a page of the app [appId] with the status indicator.
  PageTab addTab(String? appId) {
    final tab = PageTab._(appId);
    _tabs.add(tab);
    return tab;
  }

  void removeTab(PageTab tab) {
    _tabs.remove(tab);
    for (final tabs in _stalledTabs.values) {
      tabs.remove(tab);
    }
    notify();
  }

  /// Records that [tab] started an operation of an update, or completed it if [done].
  ///
  /// A client is updated through all of its tabs at once, and only knows
  /// whether all of them responded. What the tabs report tells them apart.
  void tabReported(PageTab tab, {required bool done}) {
    if (!done) {
      tab._running++;
      return;
    }
    if (tab._running > 0) tab._running--;
    tab._completed++;
    if (tab._running == 0) {
      // It did what the client was waiting for.
      var changed = false;
      for (final tabs in _stalledTabs.values) {
        changed = tabs.remove(tab) || changed;
      }
      if (changed) notify();
    }
  }

  /// Records that the client of the app [appId] didn't respond in time,
  /// and works out which of its tabs it waits for.
  void clientStalled(String appId) {
    // A tab that was opened after the update started didn't get its
    // operations, and the tab that did may be closed by now.
    final tabs = _tabs.where((tab) => tab.appId == appId && tab._isTracked).toList();
    final Set<PageTab> stalled;
    if (tabs.length == 1) {
      stalled = {tabs.single};
    } else {
      // Tabs that got as far as the others, and aren't busy, did respond.
      final reporting = tabs.where((tab) => tab.reportsOperations).toList();
      final furthest = reporting.fold(0, (max, tab) => tab._completed > max ? tab._completed : max);
      stalled = {
        for (final tab in reporting)
          if (tab._running > 0 || tab._completed < furthest) tab,
      };
    }
    if (stalled.isEmpty) {
      _stalledTabs.remove(appId);
    } else {
      _stalledTabs[appId] = stalled;
    }
    notify();
  }

  /// Records that the client of the app [appId] responds again or is gone.
  void clientRecovered(String appId) {
    if (_stalledTabs.remove(appId) != null) {
      notify();
    }
  }

  /// Runs [update], which applies the current build to the browsers.
  Future<void> runUpdate(Future<void> Function() update) async {
    // All tabs of a client get the same operations from here on,
    // so how many each one completed is comparable.
    for (final tab in _tabs) {
      tab._completed = 0;
      tab._isTracked = true;
    }
    _isUpdateExpected = false;
    _updates++;
    notify();
    try {
      await update();
    } finally {
      _updates--;
      notify();
    }
  }

  /// Tells the pages that the state of a client changed.
  void notify() {
    if (!_changes.isClosed) {
      _changes.add(null);
    }
  }

  Future<void> close() => _changes.close();

  /// The state for a page of the client [connection],
  /// or of a page without a debug connection if it is `null`.
  ///
  /// If the page is shown in [tab], the tabs the client waits for
  /// say whether they are this one.
  Map<String, Object?> toJson(ClientConnection? connection, [PageTab? tab]) {
    final stalledTabs = connection != null && connection.isUnresponsive
        ? _stalledTabs[connection.appConnection.request.appId]
        : null;
    return {
      'visible': isVisible,
      'session': session,
      'build': build,
      'builtAt': builtAt.millisecondsSinceEpoch,
      'building': isBuilding,
      'failed': hasFailed,
      'updating': isUpdating || (connection?.isCatchingUp ?? false),
      'auto': autoUpdate,
      'connected': connection != null,
      if (connection != null) ...{
        'applied': connection.appliedBuild,
        'unresponsive': connection.isUnresponsive,
      },
      if (stalledTabs != null)
        'waitingFor': [
          for (final stalled in stalledTabs)
            {
              'title': stalled.title,
              'path': stalled.path,
              'hidden': stalled.isHidden,
              'self': identical(stalled, tab),
            },
        ],
    };
  }
}

/// A browser tab that shows a page with the status indicator.
class PageTab {
  PageTab._(this.appId);

  /// The id of the app the page belongs to, or `null` without a debug connection.
  ///
  /// The page only knows it once the debug client is loaded.
  String? appId;

  /// The title of the page.
  String title = '';

  /// The path of the page.
  String path = '';

  /// Whether the tab is in the background.
  bool isHidden = false;

  /// Whether the page reports the operations of an update it runs.
  ///
  /// It can't with a compiler other than DDC.
  bool reportsOperations = false;

  /// Operations of an update that the page started and hasn't completed.
  int _running = 0;

  /// Operations the page completed since the last update started.
  int _completed = 0;

  /// Whether the page was there when the last update started,
  /// so that it got the same operations as the other tabs.
  bool _isTracked = false;
}

/// Serves the [PageStatus] of [workflow] to the status indicator on a page
/// through a web socket.
///
/// The state of the updates differs per client, so each page reports the id of
/// its app. It also reports what the client can't tell per tab: its title and
/// path, whether it is in the background, and the operations of an update it
/// starts and completes.
Handler pageStatusHandler(DevWorkflow workflow) {
  return (Request request) {
    return webSocketHandler((WebSocketChannel channel, String? _) {
      servePageStatus(workflow, channel, appId: request.url.queryParameters['app']);
    })(request);
  };
}

/// Serves the [PageStatus] of [workflow] to the page on the other end of [channel].
@visibleForTesting
void servePageStatus(DevWorkflow workflow, StreamChannel<dynamic> channel, {String? appId}) {
  final status = workflow.status;
  final tab = status.addTab(appId);

  String? lastMessage;
  void send({bool force = false}) {
    final message = jsonEncode(status.toJson(workflow.clients.getConnection(tab.appId), tab));
    if (message == lastMessage && !force) return;
    lastMessage = message;
    channel.sink.add(message);
  }

  void receive(Object? data) {
    final Object? message;
    try {
      message = jsonDecode(data as String);
    } catch (_) {
      return;
    }
    switch (message) {
      case {'type': 'page'}:
        tab
          ..appId = message['app'] is String ? message['app'] as String : tab.appId
          ..title = message['title'] is String ? message['title'] as String : tab.title
          ..path = message['path'] is String ? message['path'] as String : tab.path
          ..isHidden = message['hidden'] == true
          ..reportsOperations = message['operations'] == true;
        // The other tabs may name this one.
        status.notify();
        // A tab that was in the background may have missed messages,
        // so it asks again when it is looked at.
        send(force: true);
      case {'type': 'operation', 'done': final bool done}:
        status.tabReported(tab, done: done);
    }
  }

  send();
  final changes = status.changes.listen((_) => send(), onDone: () => channel.sink.close());

  var isClosed = false;
  void close() {
    if (isClosed) return;
    isClosed = true;
    changes.cancel();
    status.removeTab(tab);
    // A browser that is killed doesn't close the connection properly.
    // Without closing our side, the socket would stay half-open.
    channel.sink.close();
  }

  channel.stream.listen(
    receive,
    onError: (Object _) => close(),
    onDone: close,
    cancelOnError: true,
  );
}

/// The script for the status indicator, to put in front of the entrypoint
/// script of the client.
///
/// It is a single line, so that it doesn't move the lines of the script it is
/// added to and source maps stay valid. It connects to [pageStatusPath] on
/// [port], where the proxy of `jaspr serve` is reachable from the browser.
String pageStatusScript(int port) {
  return _script
      .split('\n')
      .map((line) => line.trim())
      .where((line) => line.isNotEmpty)
      .join(' ')
      .replaceFirst('__PORT__', '$port')
      .replaceFirst('__PATH__', pageStatusPath);
}

// Kept free of line comments and of statements without a semicolon,
// because [pageStatusScript] joins the lines, and of characters outside ASCII,
// because the charset the browser assumes for the script isn't under our control.
const String _script = r'''
(function () {
  if (window.$jasprStatus || typeof document === 'undefined') { return; }
  window.$jasprStatus = true;

  var GREEN = '#3ecf8e', BLUE = '#5aa9ff', ORANGE = '#ffb224', RED = '#ff6369', GREY = '#9a9aa6';
  var session = null, loaded = 0, restarted = false, state = null, socket = null, retry = null, connecting = true;
  var tracked = false, app = null, visible = false, drag = null, moved = false;
  var collapsed = false, position = null;
  try {
    collapsed = localStorage.getItem('jaspr-status-collapsed') === '1';
    position = JSON.parse(localStorage.getItem('jaspr-status-position'));
  } catch (e) {}

  var host = document.createElement('jaspr-status');
  host.style.cssText = 'all:initial;position:fixed;z-index:2147483647;';

  function place() {
    var p = position && typeof position.x === 'number' && typeof position.y === 'number'
      ? position : { h: 'left', x: 12, v: 'bottom', y: 12 };
    host.style.left = host.style.right = host.style.top = host.style.bottom = 'auto';
    host.style[p.h === 'right' ? 'right' : 'left'] = Math.max(0, p.x) + 'px';
    host.style[p.v === 'top' ? 'top' : 'bottom'] = Math.max(0, p.y) + 'px';
  }
  place();
  var root = host.attachShadow({ mode: 'open' });
  var css =
    'button{all:unset;box-sizing:border-box;display:flex;align-items:center;gap:8px;padding:6px 11px 6px 9px;' +
    'border-radius:999px;background:#16161d;color:#fff;border:1px solid rgba(255,255,255,.2);cursor:pointer;' +
    'font:500 12px/1.3 ui-sans-serif,system-ui,-apple-system,"Segoe UI",Roboto,sans-serif;white-space:nowrap;' +
    'user-select:none;-webkit-user-select:none;touch-action:none;opacity:.94}' +
    'button:hover{opacity:1}' +
    'button:focus-visible{outline:2px solid #fff;outline-offset:2px}' +
    'button.collapsed{padding:6px}' +
    'button.collapsed .label{display:none}' +
    '.dot{box-sizing:border-box;flex:none;width:10px;height:10px;border-radius:50%;background:var(--c)}' +
    '.dot.spin{background:none;border:2px solid var(--c);border-top-color:transparent;animation:spin .8s linear infinite}' +
    '@keyframes spin{to{transform:rotate(360deg)}}' +
    '@media (prefers-reduced-motion:reduce){.dot.spin{animation-duration:3s}}' +
    '@media print{button{display:none}}';
  try {
    var sheet = new CSSStyleSheet();
    sheet.replaceSync(css);
    root.adoptedStyleSheets = [sheet];
  } catch (e) {
    var style = document.createElement('style');
    style.textContent = css;
    root.appendChild(style);
  }

  var button = document.createElement('button');
  button.type = 'button';
  var dot = document.createElement('span');
  var label = document.createElement('span');
  label.className = 'label';
  button.appendChild(dot);
  button.appendChild(label);
  root.appendChild(button);
  button.addEventListener('click', function () {
    if (moved) { moved = false; return; }
    collapsed = !collapsed;
    try { localStorage.setItem('jaspr-status-collapsed', collapsed ? '1' : '0'); } catch (e) {}
    render();
  });
  button.addEventListener('pointerdown', function (event) {
    if (event.button !== 0) { return; }
    var box = host.getBoundingClientRect();
    drag = { id: event.pointerId, dx: event.clientX - box.left, dy: event.clientY - box.top, x: event.clientX, y: event.clientY };
    moved = false;
    try { button.setPointerCapture(event.pointerId); } catch (e) {}
  });
  button.addEventListener('pointermove', function (event) {
    if (!drag || event.pointerId !== drag.id) { return; }
    if (!moved && Math.abs(event.clientX - drag.x) + Math.abs(event.clientY - drag.y) < 5) { return; }
    moved = true;
    var box = host.getBoundingClientRect();
    var width = document.documentElement.clientWidth, height = document.documentElement.clientHeight;
    var left = Math.min(Math.max(0, event.clientX - drag.dx), Math.max(0, width - box.width));
    var top = Math.min(Math.max(0, event.clientY - drag.dy), Math.max(0, height - box.height));
    var right = left + box.width / 2 > width / 2, bottom = top + box.height / 2 > height / 2;
    position = {
      h: right ? 'right' : 'left',
      x: Math.round(right ? width - left - box.width : left),
      v: bottom ? 'bottom' : 'top',
      y: Math.round(bottom ? height - top - box.height : top)
    };
    place();
  });
  var drop = function (event) {
    if (!drag || event.pointerId !== drag.id) { return; }
    drag = null;
    if (moved) {
      try { localStorage.setItem('jaspr-status-position', JSON.stringify(position)); } catch (e) {}
    }
  };
  button.addEventListener('pointerup', drop);
  button.addEventListener('pointercancel', drop);

  function time(ms) {
    try {
      return new Date(ms).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit', second: '2-digit' });
    } catch (e) {
      return '';
    }
  }

  function view() {
    if (!state) {
      return connecting
        ? [GREY, true, 'Connecting\u2026', 'Connecting to jaspr serve.']
        : [GREY, false, 'Disconnected', 'jaspr serve is not reachable.'];
    }
    if (restarted) {
      return [ORANGE, false, 'Server restarted \u00b7 reload page', 'jaspr serve was restarted. Reload the page to get its build.'];
    }
    if (state.building) {
      return [BLUE, true, 'Building\u2026', 'A build is running.'];
    }
    if (state.failed) {
      return [RED, false, 'Build failed', 'The last build has errors. The page shows the build before it. See the terminal.'];
    }
    if (state.updating) {
      return [BLUE, true, 'Updating\u2026', 'The build is done and is being applied to the browser.'];
    }
    if (state.unresponsive) {
      if (state.waitingFor && !state.waitingFor.length) {
        return [BLUE, true, 'Updating\u2026', 'All tabs responded again. The build is being applied to the browser.'];
      }
      return waiting(state.waitingFor || []);
    }
    var mine = Math.max(loaded, state.connected ? state.applied : -1);
    if (mine < state.build) {
      if (state.connected && !state.auto) {
        return [ORANGE, false, 'New build \u00b7 press r', 'A newer build is available. Press r in the terminal to apply it.'];
      }
      return [ORANGE, false, 'Outdated \u00b7 reload page', state.connected
        ? 'The last build could not be applied to this page.'
        : 'This page is not connected to jaspr serve for updates.'];
    }
    return [GREEN, false, 'Up to date \u00b7 ' + time(state.builtAt), 'This page shows the last successful build.'];
  }

  function describe(tab) {
    return '\u201c' + (tab.title || tab.path || 'untitled') + '\u201d' + (tab.title && tab.path ? ' (' + tab.path + ')' : '') +
      (tab.hidden ? ', in the background' : '');
  }

  function short(text) {
    return text.length > 28 ? text.slice(0, 27) + '\u2026' : text;
  }

  function waiting(tabs) {
    var paused = ' Updates are paused for all tabs of this app until it responds again.';
    if (!tabs.length) {
      return [ORANGE, false, 'Waiting for a tab\u2026', 'A browser tab did not respond in time.' + paused];
    }
    for (var i = 0; i < tabs.length; i++) {
      if (tabs[i].self) {
        return [ORANGE, true, 'This tab is behind\u2026', 'This tab did not respond in time. It catches up as soon as it responds.'];
      }
    }
    if (tabs.length === 1) {
      return [ORANGE, false, 'Waiting for tab \u201c' + short(tabs[0].title || tabs[0].path || 'untitled') + '\u201d',
        'The tab ' + describe(tabs[0]) + ' did not respond in time.' + paused];
    }
    var names = [];
    for (var j = 0; j < tabs.length; j++) { names.push(describe(tabs[j])); }
    return [ORANGE, false, 'Waiting for ' + tabs.length + ' tabs\u2026',
      'These tabs did not respond in time: ' + names.join('; ') + '.' + paused];
  }

  function send(message) {
    if (socket && socket.readyState === 1) {
      try { socket.send(JSON.stringify(message)); } catch (e) {}
    }
  }

  function sendPage() {
    send({ type: 'page', app: app, title: document.title, path: location.pathname, hidden: document.hidden, operations: tracked });
  }

  function track(target, name) {
    var original = target[name];
    if (typeof original !== 'function' || original.$jasprTracked) { return; }
    var wrapped = function () {
      var operation = name === 'invokeExtension' ? String(arguments[0]) : name;
      var done = function () { send({ type: 'operation', name: operation, done: true }); };
      send({ type: 'operation', name: operation, done: false });
      var result;
      try {
        result = original.apply(this, arguments);
      } catch (e) {
        done();
        throw e;
      }
      if (result && typeof result.then === 'function') {
        result.then(done, done);
      } else {
        done();
      }
      return result;
    };
    wrapped.$jasprTracked = true;
    target[name] = wrapped;
  }

  function trackOperations() {
    var embedder = window.dartDevEmbedder;
    if (!embedder || !embedder.debugger) { return false; }
    try {
      track(embedder, 'hotReload');
      track(embedder, 'hotRestart');
      track(embedder.debugger, 'invokeExtension');
    } catch (e) {
      return true;
    }
    tracked = true;
    sendPage();
    return true;
  }

  function findApp() {
    if (typeof window.$dartAppId !== 'string') { return false; }
    app = window.$dartAppId;
    sendPage();
    return true;
  }

  function render() {
    if (!visible) {
      if (host.isConnected) { host.remove(); }
      return;
    }
    var v = view();
    dot.className = v[1] ? 'dot spin' : 'dot';
    dot.style.setProperty('--c', v[0]);
    label.textContent = v[2];
    button.className = collapsed ? 'collapsed' : '';
    button.title = (collapsed ? v[2] + '. ' : '') + v[3] + ' Click to ' + (collapsed ? 'expand' : 'collapse') + ', drag to move.';
    button.setAttribute('aria-label', 'Jaspr: ' + v[2]);
    host.setAttribute('data-state', v[2]);
    if (!host.isConnected) {
      document.documentElement.appendChild(host);
    }
  }

  function schedule() {
    if (retry === null) {
      retry = setTimeout(connect, 2000);
    }
  }

  function connect() {
    retry = null;
    if (socket) { return; }
    var ws;
    try {
      ws = new WebSocket('ws://' + location.hostname + ':__PORT__/__PATH__');
    } catch (e) {
      schedule();
      return;
    }
    socket = ws;
    ws.onopen = sendPage;
    ws.onmessage = function (event) {
      var next;
      try { next = JSON.parse(event.data); } catch (e) { return; }
      if (session === null) {
        session = next.session;
        loaded = next.build;
      } else if (session !== next.session) {
        restarted = true;
      }
      state = next;
      visible = next.visible !== false;
      connecting = false;
      render();
    };
    ws.onclose = function () {
      if (socket === ws) { socket = null; }
      state = null;
      connecting = false;
      render();
      schedule();
    };
  }

  document.addEventListener('visibilitychange', function () {
    if (!document.hidden && !socket) {
      if (retry !== null) { clearTimeout(retry); }
      connect();
    } else {
      sendPage();
    }
  });

  var attempts = 0, foundApp = false, foundEmbedder = false;
  var finding = setInterval(function () {
    foundApp = foundApp || findApp();
    foundEmbedder = foundEmbedder || trackOperations();
    if ((foundApp && foundEmbedder) || ++attempts > 300) { clearInterval(finding); }
  }, 100);

  render();
  setTimeout(connect, 0);
})();
''';
