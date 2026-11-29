import 'dart:async';
import 'dart:convert';

import 'package:async/async.dart';
import 'package:dwds/data/connect_request.dart';
import 'package:dwds/dwds.dart';
import 'package:jaspr_cli/src/dev/client_manager.dart';
import 'package:jaspr_cli/src/dev/dev_workflow.dart';
import 'package:jaspr_cli/src/dev/page_status.dart';
import 'package:mocktail/mocktail.dart';
import 'package:stream_channel/stream_channel.dart';
import 'package:test/test.dart';

class _Connection extends Mock implements ClientConnection {}

class _App extends Mock implements AppConnection {}

class _Workflow extends Mock implements DevWorkflow {}

class _Clients extends Mock implements ClientManager {}

/// A client of the app [appId] that doesn't respond.
ClientConnection _unresponsiveClient(String appId) {
  final app = _App();
  when(() => app.request).thenReturn(ConnectRequest(appId: appId, instanceId: appId, entrypointPath: 'main.dart'));
  final connection = _Connection();
  when(() => connection.appConnection).thenReturn(app);
  when(() => connection.appliedBuild).thenReturn(0);
  when(() => connection.isUnresponsive).thenReturn(true);
  when(() => connection.isCatchingUp).thenReturn(false);
  return connection;
}

/// Lets [tab] run a whole operation of an update.
void _run(PageStatus status, PageTab tab) {
  status.tabReported(tab, done: false);
  status.tabReported(tab, done: true);
}

void main() {
  group('PageStatus', () {
    test('counts successful builds and keeps the last one while a build runs or fails', () {
      final status = PageStatus(autoUpdate: true);
      expect(status.toJson(null), containsPair('build', 0));

      status.buildStarted();
      expect(status.toJson(null), allOf(containsPair('building', true), containsPair('build', 0)));

      status.buildSucceeded();
      expect(
        status.toJson(null),
        allOf(containsPair('building', false), containsPair('failed', false), containsPair('build', 1)),
      );

      status.buildStarted();
      status.buildFailed();
      expect(
        status.toJson(null),
        allOf(containsPair('building', false), containsPair('failed', true), containsPair('build', 1)),
      );

      // The next successful build clears the failure.
      status.buildStarted();
      status.buildSucceeded();
      expect(status.toJson(null), allOf(containsPair('failed', false), containsPair('build', 2)));
    });

    test('is updating until every running update is done, also when one throws', () async {
      final status = PageStatus(autoUpdate: true);
      final first = Completer<void>();
      final second = Completer<void>();

      final firstUpdate = status.runUpdate(() => first.future);
      final secondUpdate = status.runUpdate(() => second.future);
      expect(status.isUpdating, isTrue);

      first.completeError(StateError('failed'));
      await expectLater(firstUpdate, throwsStateError);
      expect(status.isUpdating, isTrue);

      second.complete();
      await secondUpdate;
      expect(status.isUpdating, isFalse);
    });

    test('expects the update right after a build with --auto, so the pages are not outdated in between', () async {
      final status = PageStatus(autoUpdate: true)..buildSucceeded();
      expect(status.isUpdating, isTrue);
      await status.runUpdate(() async {});
      expect(status.isUpdating, isFalse);

      // A build that starts before the update did replaces it.
      status.buildSucceeded();
      status.buildStarted();
      expect(status.isUpdating, isFalse);

      final manual = PageStatus(autoUpdate: false)..buildSucceeded();
      expect(manual.isUpdating, isFalse, reason: 'Without --auto the build waits for the reload key.');
    });

    test('tells the pages when the indicator is shown or hidden', () {
      final status = PageStatus(autoUpdate: true);
      var changes = 0;
      status.changes.listen((_) => changes++);
      expect(status.toJson(null), containsPair('visible', false));

      status.isVisible = true;
      expect(status.toJson(null), containsPair('visible', true));
      expect(changes, 1);

      status.isVisible = true;
      expect(changes, 1, reason: 'Nothing changed.');
    });

    test('notifies about every change', () async {
      final status = PageStatus(autoUpdate: true);
      var changes = 0;
      status.changes.listen((_) => changes++);

      status.buildStarted();
      status.buildSucceeded();
      status.buildFailed();
      await status.runUpdate(() async {});
      status.notify();
      expect(changes, 6, reason: 'An update notifies when it starts and when it ends.');

      // Clients can still change after the workflow shut down.
      await status.close();
      status.notify();
    });

    test('describes a page without a debug connection', () {
      final status = PageStatus(autoUpdate: false);
      expect(status.toJson(null), {
        'visible': false,
        'session': status.session,
        'build': 0,
        'builtAt': status.builtAt.millisecondsSinceEpoch,
        'building': false,
        'failed': false,
        'updating': false,
        'auto': false,
        'connected': false,
      });
    });

    test('describes the page of a client by what the client has applied', () {
      final status = PageStatus(autoUpdate: false)..buildSucceeded();
      final connection = _unresponsiveClient('app');

      expect(
        status.toJson(connection),
        allOf(
          containsPair('build', 1),
          containsPair('connected', true),
          containsPair('applied', 0),
          containsPair('unresponsive', true),
          containsPair('updating', false),
        ),
      );

      // A client that catches up is being updated, even if no update runs for the others.
      when(() => connection.isUnresponsive).thenReturn(false);
      when(() => connection.isCatchingUp).thenReturn(true);
      expect(
        status.toJson(connection),
        allOf(containsPair('unresponsive', false), containsPair('updating', true)),
      );
    });
  });

  group('PageStatus tabs', () {
    late PageStatus status;
    late ClientConnection client;

    setUp(() {
      status = PageStatus(autoUpdate: true);
      client = _unresponsiveClient('app');
    });

    PageTab addTab(String title, {String appId = 'app', bool reportsOperations = true}) {
      return status.addTab(appId)
        ..title = title
        ..path = '/${title.toLowerCase()}'
        ..reportsOperations = reportsOperations;
    }

    /// The tabs that the page in [tab] is told the client waits for.
    Object? waitingFor(PageTab tab) => status.toJson(client, tab)['waitingFor'];

    test('names the tab that did not get as far as the others', () async {
      final home = addTab('Home');
      final about = addTab('About')..isHidden = true;

      await status.runUpdate(() async {
        _run(status, home);
        status.clientStalled('app');
      });

      expect(waitingFor(home), [
        {'title': 'About', 'path': '/about', 'hidden': true, 'self': false},
      ]);
      expect(waitingFor(about), [
        {'title': 'About', 'path': '/about', 'hidden': true, 'self': true},
      ]);
    });

    test('names the tab that is still busy', () async {
      final home = addTab('Home');
      final about = addTab('About');

      await status.runUpdate(() async {
        _run(status, home);
        _run(status, about);
        status.tabReported(about, done: false);
        status.clientStalled('app');
      });

      expect(waitingFor(home), [containsPair('title', 'About')]);
    });

    test('compares the tabs by what they did since the update started', () async {
      final home = addTab('Home');
      final about = addTab('About');
      await status.runUpdate(() async {
        _run(status, home);
        _run(status, about);
      });

      // Home has done more over time, but not in this update.
      _run(status, home);
      await status.runUpdate(() async {
        _run(status, about);
        status.clientStalled('app');
      });
      expect(waitingFor(about), [containsPair('title', 'Home')]);
    });

    test('stops naming a tab once it did what the client waits for', () async {
      final home = addTab('Home');
      final about = addTab('About');
      await status.runUpdate(() async {
        _run(status, home);
        status.clientStalled('app');
      });

      var changes = 0;
      status.changes.listen((_) => changes++);
      _run(status, about);
      expect(waitingFor(home), isEmpty, reason: 'All tabs responded, the client only has to notice.');
      expect(changes, 1);

      status.clientRecovered('app');
      expect(status.toJson(client, home), isNot(contains('waitingFor')));
    });

    test('names the only tab of the app', () async {
      final only = addTab('Home', reportsOperations: false);
      addTab('Other', appId: 'other');
      await status.runUpdate(() async => status.clientStalled('app'));

      expect(waitingFor(only), [containsPair('self', true)]);
    });

    test('does not name a tab when all of them got equally far', () async {
      final home = addTab('Home');
      final about = addTab('About');
      await status.runUpdate(() async {
        _run(status, home);
        _run(status, about);
        status.clientStalled('app');
      });

      expect(status.toJson(client, home), isNot(contains('waitingFor')));
    });

    test('does not name a tab that was opened after the update started', () async {
      final closed = addTab('Closed');
      await status.runUpdate(() async {
        // The tab the update went to is closed, and a new one opens.
        status.removeTab(closed);
        final opened = addTab('Opened');
        status.clientStalled('app');
        expect(status.toJson(client, opened), isNot(contains('waitingFor')));
      });
    });

    test('does not name a tab that cannot report its operations', () async {
      final reporting = addTab('Reporting');
      addTab('Silent', reportsOperations: false);
      await status.runUpdate(() async {
        _run(status, reporting);
        status.clientStalled('app');
      });

      expect(status.toJson(client, reporting), isNot(contains('waitingFor')));
    });

    test('forgets a tab that is closed', () async {
      final home = addTab('Home');
      final about = addTab('About');
      await status.runUpdate(() async {
        _run(status, home);
        status.clientStalled('app');
      });

      status.removeTab(about);
      expect(waitingFor(home), isEmpty);
    });

    test('only names tabs while the client does not respond', () async {
      final home = addTab('Home');
      addTab('About');
      await status.runUpdate(() async {
        _run(status, home);
        status.clientStalled('app');
      });

      when(() => client.isUnresponsive).thenReturn(false);
      expect(status.toJson(client, home), isNot(contains('waitingFor')));
    });
  });

  group('servePageStatus', () {
    test('forgets a tab and closes its connection when the connection fails', () async {
      final status = PageStatus(autoUpdate: true);
      final workflow = _Workflow();
      final clients = _Clients();
      when(() => workflow.status).thenReturn(status);
      when(() => workflow.clients).thenReturn(clients);
      final client = _unresponsiveClient('app');
      when(() => clients.getConnection('app')).thenReturn(client);

      final failing = StreamChannelController<dynamic>();
      final other = StreamChannelController<dynamic>();
      servePageStatus(workflow, failing.foreign, appId: 'app');
      servePageStatus(workflow, other.foreign, appId: 'app');
      final failingMessages = StreamQueue<dynamic>(failing.local.stream);
      final otherMessages = StreamQueue<dynamic>(other.local.stream);
      await failingMessages.next;
      await otherMessages.next;

      failing.local.sink.addError(StateError('The connection failed.'));
      // The handler closes its side, which ends the stream of the page.
      expect(await failingMessages.hasNext.timeout(const Duration(seconds: 5)), isFalse);

      // Only the other tab is left, so it is the one the client waits for.
      await status.runUpdate(() async => status.clientStalled('app'));
      Map<String, Object?> message;
      do {
        final next = await otherMessages.next.timeout(const Duration(seconds: 5));
        message = jsonDecode(next as String) as Map<String, Object?>;
      } while (!message.containsKey('waitingFor'));
      expect(message['waitingFor'], [containsPair('self', true)]);

      // A change no longer reaches the connection that failed.
      status.buildStarted();
      await pumpEventQueue();
      await other.local.sink.close();
    });
  });

  group('pageStatusScript', () {
    test('is a single line that connects to the status path on the given port', () {
      final script = pageStatusScript(5567);
      expect(script, isNot(contains('\n')), reason: 'It must not move the lines of the entrypoint script.');
      expect(script, contains(r"':5567/$jasprStatus'"));
      expect(script.codeUnits.every((unit) => unit < 128), isTrue, reason: 'It must not depend on a charset.');
      expect(script, isNot(contains('__PORT__')));
      expect(script, isNot(contains('__PATH__')));
      expect(script, endsWith('})();'));
    });

    test('has no line comments, which would swallow the code joined after them', () {
      // "://" in the web socket URL is the only place two slashes may follow each other.
      expect(pageStatusScript(8080).replaceAll("'ws://'", ''), isNot(contains('//')));
    });
  });
}
