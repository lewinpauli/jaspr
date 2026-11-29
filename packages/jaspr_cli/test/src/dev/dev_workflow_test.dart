import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:build_daemon/data/build_status.dart';
import 'package:dwds/data/connect_request.dart';
import 'package:dwds/dwds.dart';
import 'package:jaspr_cli/src/command_runner.dart';
import 'package:jaspr_cli/src/commands/dev_command.dart';
import 'package:jaspr_cli/src/commands/serve_command.dart';
import 'package:jaspr_cli/src/dev/dev_workflow.dart';
import 'package:jaspr_cli/src/dev/server_runner.dart';
import 'package:jaspr_cli/src/project.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';
import 'package:vm_service/vm_service.dart' as vm;

import '../fakes/fake_build_daemon.dart';
import '../fakes/fake_io.dart';
import '../fakes/fake_project.dart';
import '../fakes/fake_socket.dart';

const String _reloadHtmlCall = 'ext.jaspr.reload_html';

/// Expected RPCs in client mode.
/// Other modes follow these with `_reloadHtmlCall`.
const List<String> _reloadCalls = [
  'getVM',
  'reloadSources',
  'ext.jaspr.reassemble',
];

const List<String> _restartCalls = [
  'hotRestart',
];

/// The extension of the Jaspr client that reloads the page.
/// Used unless DWDS can reload the page itself, as it does when it debugs Chrome.
const String _refreshCall = 'ext.jaspr.reload_page';

void main() {
  for (final mode in JasprMode.values) {
    for (final (auto, shortcut, failingRpc, baseCalls) in [
      ('reload', null, 'getVM', _reloadCalls),
      ('reload', null, 'reloadSources', _reloadCalls),
      ('restart', null, 'hotRestart', _restartCalls),
      (null, 'r', 'reloadSources', _reloadCalls),
      (null, 'R', 'hotRestart', _restartCalls),
    ]) {
      final trigger = shortcut == null ? 'automatic $auto' : 'keyboard $shortcut';
      final expectedCalls = [...baseCalls, if (mode != JasprMode.client) _reloadHtmlCall];
      test('$trigger survives a browser disconnect during $failingRpc in ${mode.name} mode', () async {
        await _withWorkflow(auto, mode: mode, (fixture) async {
          Future<void> update({String? warning}) =>
              fixture.update(expectedCalls.last, shortcut: shortcut, warning: warning);

          final closing = await fixture.connectBrowser('closing');
          final healthy = await fixture.connectBrowser('healthy');

          // Establish that both browsers were connected and receiving updates.
          await update();
          expect(closing.calls, expectedCalls);
          expect(healthy.calls, expectedCalls);
          closing.calls.clear();
          healthy.calls.clear();

          // An in-flight VM request can fail before DWDS reports `onDone`.
          closing.failingRpc = failingRpc;
          await update(warning: 'client closing: Bad state: VM service disconnected');
          expect(closing.calls, expectedCalls.take(expectedCalls.indexOf(failingRpc) + 1).toList());
          expect(healthy.calls, expectedCalls);
          expect(fixture.workflow.isShuttingDown, isFalse);

          // Complete disconnect cleanup and reconnect the app.
          // The next update must still reach both clients
          // through the original build listener.
          await closing.disconnect();
          expect(fixture.workflow.clients.getConnection('closing'), isNull);
          final reconnected = await fixture.connectBrowser('closing');
          healthy.calls.clear();
          await update();
          expect(healthy.calls, expectedCalls);
          expect(reconnected.calls, expectedCalls);
        });
      });
    }
  }

  for (final (action, Future<void> Function(DevWorkflow) runUpdate, firstRpc, expectedCalls) in [
    ('reload', (DevWorkflow w) => w.reloadClients(), 'getVM', _reloadCalls),
    ('restart', (DevWorkflow w) => w.restartClients(incremental: true), 'hotRestart', _restartCalls),
    ('refresh', (DevWorkflow w) => w.refreshClients(), _refreshCall, [_refreshCall]),
  ]) {
    test('$action tolerates browsers connecting and disconnecting during an update', () async {
      await _withWorkflow(null, (fixture) async {
        final first = await fixture.connectBrowser('first');
        final closing = await fixture.connectBrowser('closing');

        Future<void> update() => runUpdate(fixture.workflow);

        await update();
        expect(first.calls, expectedCalls);
        expect(closing.calls, expectedCalls);
        first.calls.clear();
        closing.calls.clear();

        final entered = Completer<void>();
        final resume = Completer<void>();
        first.beforeRpc = (method) async {
          if (method == firstRpc) {
            entered.complete();
            await resume.future;
          }
        };
        final pendingUpdate = update();
        await entered.future;
        late final _Browser added;
        try {
          await closing.disconnect();
          expect(fixture.workflow.clients.getConnection('closing'), isNull);
          added = await fixture.connectBrowser('added');
        } finally {
          resume.complete();
        }
        await pendingUpdate;
        expect(first.calls, expectedCalls);
        expect(closing.calls, isEmpty, reason: 'A disposed connection in the snapshot should be skipped.');
        expect(added.calls, isEmpty, reason: 'New connections participate in the next update.');

        first.beforeRpc = null;
        first.calls.clear();
        await update();
        expect(first.calls, expectedCalls);
        expect(added.calls, expectedCalls);
      });
    });
  }

  for (final (action, Future<void> Function(DevWorkflow) runUpdate, hangingRpc, expectedCalls) in [
    ('reload', (DevWorkflow w) => w.reloadClients(), 'reloadSources', _reloadCalls),
    ('restart', (DevWorkflow w) => w.restartClients(incremental: true), 'hotRestart', _restartCalls),
    ('refresh', (DevWorkflow w) => w.refreshClients(), _refreshCall, [_refreshCall]),
  ]) {
    test('$action skips a browser that stops responding', () async {
      await _withWorkflow(null, (fixture) async {
        fixture.workflow.clients.callTimeout = const Duration(milliseconds: 100);
        final hanging = await fixture.connectBrowser('hanging');
        final healthy = await fixture.connectBrowser('healthy');

        // Fails instead of hanging when an unresponsive browser blocks the update.
        Future<void> update() => runUpdate(fixture.workflow).timeout(const Duration(seconds: 5));

        // The browser never answers, e.g. a phone with the screen turned off.
        final respond = Completer<void>();
        hanging.beforeRpc = (method) async {
          if (method == hangingRpc) await respond.future;
        };

        await update();
        expect(hanging.calls, expectedCalls.take(expectedCalls.indexOf(hangingRpc) + 1).toList());
        expect(healthy.calls, expectedCalls);
        await expectLater(
          fixture.io.stdout.queue,
          emitsWithTimeout(emitsThrough(contains('Client hanging did not respond'))),
        );

        // Following updates skip the browser without waiting for it again.
        hanging.calls.clear();
        healthy.calls.clear();
        await update();
        expect(hanging.calls, isEmpty);
        expect(healthy.calls, expectedCalls);

        // Once the pending call completes, the browser catches up on the update it was skipped for.
        respond.complete();
        await pumpEventQueue();
        await expectLater(
          fixture.io.stdout.queue,
          emitsWithTimeout(
            emitsThrough(contains('Client hanging is responding again, catching up on the missed $action.')),
          ),
        );
        expect(hanging.calls, expectedCalls);
        expect(healthy.calls, expectedCalls, reason: 'Other browsers are not updated again.');

        // Afterwards it takes part in updates again.
        hanging.beforeRpc = null;
        hanging.calls.clear();
        healthy.calls.clear();
        await update();
        expect(hanging.calls, expectedCalls);
        expect(healthy.calls, expectedCalls);
      });
    });
  }

  test('delivers missed stylesheets once a browser responds again', () async {
    await _withWorkflow(null, (fixture) async {
      fixture.workflow.clients.callTimeout = const Duration(milliseconds: 100);
      final hanging = await fixture.connectBrowser('hanging');
      final respond = Completer<void>();
      hanging.beforeRpc = (method) async {
        if (method == 'reloadSources') await respond.future;
      };

      await fixture.workflow.reloadClients().timeout(const Duration(seconds: 5));
      final connection = fixture.workflow.clients.getConnection('hanging')!;
      expect(await connection.reloadStylesheets(['main.css']), isNull, reason: 'The browser is skipped.');
      expect(hanging.calls, isNot(contains('ext.jaspr.reload_stylesheets')));

      hanging.beforeRpc = null;
      respond.complete();
      await pumpEventQueue();
      expect(hanging.calls, contains('ext.jaspr.reload_stylesheets'));
      verify(
        () => hanging.service.callServiceExtension(
          'ext.jaspr.reload_stylesheets',
          args: {
            'urls': jsonEncode(['main.css']),
          },
        ),
      ).called(1);
    });
  });

  for (final (action, Future<void> Function(DevWorkflow) runUpdate, hangingRpc, expectedCalls) in [
    ('reload', (DevWorkflow w) => w.reloadClients(), 'reloadSources', [..._reloadCalls, _reloadHtmlCall]),
    ('restart', (DevWorkflow w) => w.restartClients(incremental: true), 'hotRestart', ['hotRestart', _reloadHtmlCall]),
  ]) {
    test('$action is repeated for a browser that responds again after it timed out', () async {
      await _withWorkflow(null, mode: JasprMode.server, (fixture) async {
        fixture.workflow.clients.callTimeout = const Duration(milliseconds: 100);
        final hanging = await fixture.connectBrowser('hanging');
        final respond = Completer<void>();
        hanging.beforeRpc = (method) async {
          if (method == hangingRpc) await respond.future;
        };

        // The calls after the one that timed out are skipped.
        await runUpdate(fixture.workflow).timeout(const Duration(seconds: 5));
        expect(hanging.calls, expectedCalls.take(expectedCalls.indexOf(hangingRpc) + 1).toList());

        // No further update is needed for the browser to get them.
        hanging.calls.clear();
        respond.complete();
        await pumpEventQueue();
        expect(hanging.calls, expectedCalls);
        await expectLater(
          fixture.io.stdout.queue,
          emitsWithTimeout(
            emitsThrough(contains('Client hanging is responding again, catching up on the missed $action.')),
          ),
        );
      });
    });
  }

  test('refresh is not repeated for a browser that responds again after it timed out', () async {
    await _withWorkflow(null, (fixture) async {
      fixture.workflow.clients.callTimeout = const Duration(milliseconds: 100);
      final hanging = await fixture.connectBrowser('hanging');
      final respond = Completer<void>();
      hanging.beforeRpc = (method) async {
        if (method == _refreshCall) await respond.future;
      };

      await fixture.workflow.refreshClients().timeout(const Duration(seconds: 5));
      expect(hanging.calls, [_refreshCall]);

      // The page reloads once the pending call gets through.
      respond.complete();
      await pumpEventQueue();
      expect(hanging.calls, [_refreshCall]);
      await expectLater(
        fixture.io.stdout.queue,
        emitsWithTimeout(emitsThrough(endsWith('Client hanging is responding again.'))),
      );
    });
  });

  test('catches up with the most extensive update a browser missed', () async {
    await _withWorkflow(null, (fixture) async {
      fixture.workflow.clients.callTimeout = const Duration(milliseconds: 100);
      final hanging = await fixture.connectBrowser('hanging');
      final respond = Completer<void>();
      hanging.beforeRpc = (method) async {
        if (method == 'reloadSources') await respond.future;
      };

      await fixture.workflow.reloadClients().timeout(const Duration(seconds: 5));
      await fixture.workflow.restartClients(incremental: true).timeout(const Duration(seconds: 5));
      await fixture.workflow.reloadClients().timeout(const Duration(seconds: 5));

      hanging.calls.clear();
      respond.complete();
      await pumpEventQueue();
      expect(hanging.calls, _restartCalls);
    });
  });

  test('includes an update the catch-up could not apply in the next update', () async {
    await _withWorkflow(null, (fixture) async {
      fixture.workflow.clients.callTimeout = const Duration(milliseconds: 100);
      final hanging = await fixture.connectBrowser('hanging');
      final respond = Completer<void>();
      hanging.beforeRpc = (method) async {
        if (method == 'reloadSources') await respond.future;
      };

      await fixture.workflow.reloadClients().timeout(const Duration(seconds: 5));
      await fixture.workflow.restartClients(incremental: true).timeout(const Duration(seconds: 5));

      // The browser responds again, but the restart it missed fails.
      hanging.failingRpc = 'hotRestart';
      hanging.calls.clear();
      respond.complete();
      await pumpEventQueue();
      expect(hanging.calls, _restartCalls);
      await expectLater(
        fixture.io.stdout.queue,
        emitsWithTimeout(emitsThrough(contains('Catching up failed for client hanging'))),
      );

      // The next update is a reload, which must not replace the restart.
      hanging.failingRpc = null;
      hanging.beforeRpc = null;
      hanging.calls.clear();
      await fixture.workflow.reloadClients();
      expect(hanging.calls, _restartCalls);

      // Afterwards updates are applied as usual.
      hanging.calls.clear();
      await fixture.workflow.reloadClients();
      expect(hanging.calls, _reloadCalls);
    });
  });

  // A background tab throttled by the browser still answers, but may take
  // longer than the timeout for every call.
  test('catches up a browser that responds slower than the timeout', () async {
    await _withWorkflow(null, mode: JasprMode.server, (fixture) async {
      const timeout = Duration(milliseconds: 100);
      fixture.workflow.clients.callTimeout = timeout;
      final slow = await fixture.connectBrowser('slow');
      slow.beforeRpc = (_) => Future<void>.delayed(timeout * 1.5);

      await fixture.workflow.reloadClients().timeout(const Duration(seconds: 5));
      expect(slow.calls, ['getVM']);
      await expectLater(
        fixture.io.stdout.queue,
        emitsWithTimeout(emitsThrough(contains('Client slow did not respond'))),
      );

      // The hot reload that timed out finishes first, then the whole reload is repeated.
      const caughtUpCalls = ['getVM', 'reloadSources', ..._reloadCalls, _reloadHtmlCall];
      await slow.completedRpcs.stream.firstWhere((method) => method == _reloadHtmlCall);
      expect(slow.calls, caughtUpCalls);

      // It is up to date now, so it isn't updated or reported as unresponsive again.
      await Future<void>.delayed(timeout * 3);
      expect(slow.calls, caughtUpCalls);
      slow.beforeRpc = null;
      slow.calls.clear();
      await fixture.workflow.reloadClients();
      expect(slow.calls, [..._reloadCalls, _reloadHtmlCall]);
    });
  });

  test('updates skip a browser that is catching up and are applied afterwards', () async {
    await _withWorkflow(null, (fixture) async {
      fixture.workflow.clients.callTimeout = const Duration(milliseconds: 100);
      final hanging = await fixture.connectBrowser('hanging');
      final healthy = await fixture.connectBrowser('healthy');
      final respond = Completer<void>();
      hanging.beforeRpc = (method) async {
        if (method == 'reloadSources') await respond.future;
      };

      // Fails instead of hanging when the update waits for the catch-up.
      Future<void> update() => fixture.workflow.reloadClients().timeout(const Duration(seconds: 5));
      await update();

      // The browser responds again, but its catch-up takes a while.
      final resume = Completer<void>();
      hanging.beforeRpc = (method) async {
        if (method == 'ext.jaspr.reassemble') await resume.future;
      };
      hanging.calls.clear();
      healthy.calls.clear();
      respond.complete();
      await pumpEventQueue();
      expect(hanging.calls, _reloadCalls);

      await update();
      expect(healthy.calls, _reloadCalls);
      expect(hanging.calls, _reloadCalls, reason: 'The update should not overlap with the catch-up.');
      final connection = fixture.workflow.clients.getConnection('hanging')!;
      expect(await connection.reloadStylesheets(['main.css']), isNull, reason: 'The browser is skipped.');

      hanging.beforeRpc = null;
      hanging.calls.clear();
      resume.complete();
      await pumpEventQueue();
      expect(hanging.calls, [..._reloadCalls, 'ext.jaspr.reload_stylesheets']);
    });
  });

  for (final (action, Future<void> Function(DevWorkflow) runUpdate, expectedCalls) in [
    ('reload', (DevWorkflow w) => w.reloadClients(), [..._reloadCalls, _reloadHtmlCall]),
    ('restart', (DevWorkflow w) => w.restartClients(), [..._restartCalls, _reloadHtmlCall]),
    ('refresh', (DevWorkflow w) => w.refreshClients(), [_refreshCall]),
  ]) {
    test('$action waits for the server to reload before updating browsers', () async {
      await _withWorkflow(null, mode: JasprMode.server, (fixture) async {
        final browser = await fixture.connectBrowser('browser');
        final serverReload = Completer<void>();
        final server = _Server();
        when(() => server.reload()).thenAnswer((_) => serverReload.future);
        when(() => server.stop()).thenAnswer((_) async {});
        fixture.workflow.server = server;

        final pendingUpdate = runUpdate(fixture.workflow);
        await pumpEventQueue();
        verify(() => server.reload()).called(1);
        expect(browser.calls, isEmpty, reason: 'Browsers should wait for the server to finish reloading.');

        serverReload.complete();
        await pendingUpdate;
        expect(browser.calls, expectedCalls);
      });
    });
  }

  test(
    'connects the browser tabs to DWDS with web sockets, so that a closed tab no longer counts as a client',
    () async {
      await _withWorkflow('reload', (fixture) async {
        // With server-sent events, DWDS keeps a tab that is gone for 3000 days
        // and sends it every hot reload, which then times out for all tabs.
        expect(fixture.workflow.debugSettings.useSseForInjectedClient, isFalse);
      });
    },
  );

  for (final (state, Future<vm.VM> Function() getVM, reloadError) in [
    ('has no isolate left', () async => vm.VM(isolates: <vm.IsolateRef>[]), null),
    (
      'has no clients left',
      () async => vm.VM(
        isolates: [vm.IsolateRef(id: 'isolates/1', name: 'main')],
      ),
      vm.RPCError('reloadSources', 109, 'Hot reload failed: No clients available.'),
    ),
  ]) {
    test('does not warn about an update while no browser tab is open and DWDS $state', () async {
      await _withWorkflow(null, (fixture) async {
        final browser = await fixture.connectBrowser('browser');
        // The tab was closed, but DWDS keeps the debug connection.
        when(() => browser.service.getVM()).thenAnswer((_) => getVM());
        if (reloadError != null) {
          when(() => browser.service.reloadSources(any())).thenThrow(reloadError);
        }

        await fixture.workflow.reloadClients();
        fixture.sendBuild(BuildStatus.started);
        await expectLater(
          fixture.io.stdout.queue,
          emitsWithTimeout(
            emitsInOrder([
              emitsThrough(
                allOf(contains('Skipped the update, no browser tab is connected.'), isNot(contains('WARNING'))),
              ),
              // Nothing else was logged about the update.
              contains('Rebuilding web assets'),
            ]),
          ),
        );
        expect(fixture.workflow.clients.getConnection('browser')!.appliedBuild, 0);
      });
    });
  }

  test('still warns about other errors of a hot reload', () async {
    await _withWorkflow(null, (fixture) async {
      final browser = await fixture.connectBrowser('browser');
      when(() => browser.service.reloadSources(any())).thenThrow(vm.RPCError('reloadSources', 100, 'Something else.'));

      await fixture.workflow.reloadClients();
      await expectLater(
        fixture.io.stdout.queue,
        emitsWithTimeout(emitsThrough(allOf(contains('Hot reload failed for client browser'), contains('WARNING')))),
      );
    });
  });

  group('page status', () {
    test('follows the builds and what a browser has applied', () async {
      await _withWorkflow('reload', (fixture) async {
        final status = fixture.workflow.status;
        final browser = await fixture.connectBrowser('browser');
        final connection = fixture.workflow.clients.getConnection('browser')!;
        expect(status.build, 0);
        expect(status.autoUpdate, isTrue);
        expect(connection.appliedBuild, 0);

        fixture.sendBuild(BuildStatus.started);
        await pumpEventQueue();
        expect(status.isBuilding, isTrue);
        expect(status.build, 0);

        await fixture.update(_reloadCalls.last);
        expect(browser.calls, _reloadCalls);
        expect(status.isBuilding, isFalse);
        expect(status.isUpdating, isFalse);
        expect(status.build, 1);
        expect(connection.appliedBuild, 1);

        // A failed build leaves the browsers on the build before it.
        fixture.sendBuild(BuildStatus.started);
        fixture.sendBuild(BuildStatus.failed);
        await pumpEventQueue();
        expect(status.hasFailed, isTrue);
        expect(status.build, 1);
        expect(connection.appliedBuild, 1);

        await fixture.update(_reloadCalls.last);
        expect(status.hasFailed, isFalse);
        expect(status.build, 2);
        expect(connection.appliedBuild, 2);
      });
    });

    test('is updating while a build is applied to the browsers', () async {
      await _withWorkflow('reload', (fixture) async {
        final status = fixture.workflow.status;
        await fixture.connectBrowser('browser');
        final connection = fixture.workflow.clients.getConnection('browser')!;

        final states = <Map<String, Object?>>[];
        final changes = status.changes.listen((_) => states.add(status.toJson(connection)));
        await fixture.update(_reloadCalls.last);
        await changes.cancel();

        expect(
          states,
          containsAllInOrder([
            // The build is done, but the browser doesn't have it yet.
            allOf(containsPair('build', 1), containsPair('updating', true), containsPair('applied', 0)),
            allOf(containsPair('build', 1), containsPair('updating', false), containsPair('applied', 1)),
          ]),
        );
      });
    });

    test('keeps a browser behind without --auto until the build is applied', () async {
      await _withWorkflow(null, (fixture) async {
        final status = fixture.workflow.status;
        final browser = await fixture.connectBrowser('browser');
        final connection = fixture.workflow.clients.getConnection('browser')!;
        expect(status.autoUpdate, isFalse);

        fixture.sendBuild(BuildStatus.succeeded);
        await pumpEventQueue();
        expect(browser.calls, isEmpty);
        expect(status.build, 1);
        expect(connection.appliedBuild, 0);

        await fixture.update(_reloadCalls.last, shortcut: 'r');
        expect(connection.appliedBuild, 1);
      });
    });

    test('keeps a browser that stops responding behind until it has caught up', () async {
      await _withWorkflow(null, (fixture) async {
        final status = fixture.workflow.status;
        fixture.workflow.clients.callTimeout = const Duration(milliseconds: 100);
        final hanging = await fixture.connectBrowser('hanging');
        await fixture.connectBrowser('healthy');
        final hangingConnection = fixture.workflow.clients.getConnection('hanging')!;
        final healthyConnection = fixture.workflow.clients.getConnection('healthy')!;

        // A page of each browser shows the status.
        final hangingTab = status.addTab('hanging')..title = 'Hanging';
        final healthyTab = status.addTab('healthy');

        final respond = Completer<void>();
        hanging.beforeRpc = (method) async {
          if (method == 'reloadSources') await respond.future;
        };

        fixture.sendBuild(BuildStatus.succeeded);
        await pumpEventQueue();
        await fixture.workflow.reloadClients().timeout(const Duration(seconds: 5));
        expect(status.toJson(hangingConnection, hangingTab)['waitingFor'], [
          {'title': 'Hanging', 'path': '', 'hidden': false, 'self': true},
        ]);
        expect(status.toJson(healthyConnection, healthyTab), isNot(contains('waitingFor')));
        expect(healthyConnection.appliedBuild, 1);
        expect(healthyConnection.isUnresponsive, isFalse);
        expect(hangingConnection.appliedBuild, 0);
        expect(hangingConnection.isUnresponsive, isTrue);
        expect(
          status.toJson(hangingConnection),
          allOf(containsPair('build', 1), containsPair('applied', 0), containsPair('unresponsive', true)),
        );

        // The pages are told once the browser has caught up.
        final caughtUp = status.changes.firstWhere((_) => hangingConnection.appliedBuild == 1);
        hanging.beforeRpc = null;
        respond.complete();
        await caughtUp.timeout(const Duration(seconds: 5));
        await pumpEventQueue();
        expect(hangingConnection.isUnresponsive, isFalse);
        expect(hangingConnection.isCatchingUp, isFalse);
        expect(status.toJson(hangingConnection, hangingTab), isNot(contains('waitingFor')));
        expect(
          status.toJson(hangingConnection),
          allOf(containsPair('applied', 1), containsPair('unresponsive', false), containsPair('updating', false)),
        );
      });
    });

    test('does not count an update that failed for a browser as applied', () async {
      await _withWorkflow(null, (fixture) async {
        final browser = await fixture.connectBrowser('browser');
        final connection = fixture.workflow.clients.getConnection('browser')!;
        when(() => browser.service.reloadSources('isolates/1')).thenAnswer((_) async {
          return vm.ReloadReport(success: false);
        });

        fixture.sendBuild(BuildStatus.succeeded);
        await pumpEventQueue();
        await fixture.workflow.reloadClients();
        expect(fixture.workflow.status.build, 1);
        expect(connection.appliedBuild, 0, reason: 'The page still shows the build before.');
      });
    });

    for (final shown in [true, false]) {
      test('is served to the pages and ${shown ? 'shown with' : 'hidden without'} --status', () async {
        await _withWorkflow(null, args: [if (shown) '--status'], (fixture) async {
          expect(fixture.workflow.status.isVisible, shown);

          // Also served while hidden, so that it can be shown without loading the pages again.
          final socket = FakeSocket(InternetAddress.loopbackIPv4, 0);
          final response = socket.reverse.map(latin1.decode).first;
          fixture.proxySocket.addSocket(socket);
          socket.send(
            'GET /\$jasprStatus HTTP/1.1\r\n'
            'Host: localhost:8080\r\n'
            'Connection: Upgrade\r\n'
            'Upgrade: websocket\r\n'
            'Sec-WebSocket-Version: 13\r\n'
            'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n'
            '\r\n',
          );
          expect(
            await response.timeout(const Duration(seconds: 5)),
            startsWith('HTTP/1.1 101 Switching Protocols'),
          );
        });
      });
    }

    for (final (columns, keys) in [
      (140, allOf(contains('[s]: Status'), contains('[q]: Quit'))),
      // Only the keys fit.
      (40, allOf(contains('[s]'), contains('[q]'), isNot(contains('Status')))),
    ]) {
      test('lists its key in the footer of a terminal with $columns columns', () async {
        await _withWorkflow(null, (fixture) async {
          fixture.io.terminalColumns = columns;
          addTearDown(() => fixture.io.terminalColumns = null);

          fixture.command.updateFooter(DevStatus.ready);
          await expectLater(fixture.io.stdout.queue, emitsWithTimeout(emitsThrough(keys)));
        });
      });
    }

    test('knows which build a browser shows before its debug connection is ready', () async {
      await _withWorkflow(null, (fixture) async {
        fixture.sendBuild(BuildStatus.succeeded);
        await pumpEventQueue();

        // A page can ask for its status as soon as DWDS has announced the app.
        final browser = _Browser('early');
        addTearDown(browser.completedRpcs.close);
        final debug = Completer<DebugConnection>();
        when(() => fixture.dwds.debugConnection(browser.app)).thenAnswer((_) => debug.future);
        fixture.apps.add(browser.app);
        await pumpEventQueue();

        final connection = fixture.workflow.clients.getConnection('early')!;
        expect(connection.vmService, isNull);
        expect(connection.appliedBuild, 1);
        expect(fixture.workflow.status.toJson(connection), containsPair('applied', 1));

        debug.completeError(StateError('The tab was closed.'));
        await browser.started.future;
      });
    });

    test('is shown and hidden with the key s', () async {
      await _withWorkflow(null, (fixture) async {
        final status = fixture.workflow.status;
        var changes = 0;
        final sub = status.changes.listen((_) => changes++);
        expect(status.isVisible, isFalse);

        fixture.io.stdin.addBytes(utf8.encode('s'));
        await expectLater(
          fixture.io.stdout.queue,
          emitsWithTimeout(emitsThrough(contains('Showing the status on the page.'))),
        );
        expect(status.isVisible, isTrue);
        expect(changes, 1);

        fixture.io.stdin.addBytes(utf8.encode('s'));
        await expectLater(
          fixture.io.stdout.queue,
          emitsWithTimeout(emitsThrough(contains('Hiding the status on the page.'))),
        );
        expect(status.isVisible, isFalse);
        await sub.cancel();
      });
    });

    test('tells the pages when a browser connects or disconnects', () async {
      await _withWorkflow('reload', (fixture) async {
        final status = fixture.workflow.status;
        await fixture.connectBrowser('first');
        await fixture.update(_reloadCalls.last);

        var changes = 0;
        final sub = status.changes.listen((_) => changes++);

        // A browser that connects loads the current build.
        final second = await fixture.connectBrowser('second');
        expect(changes, greaterThan(0));
        expect(fixture.workflow.clients.getConnection('second')!.appliedBuild, 1);

        changes = 0;
        await second.disconnect();
        expect(fixture.workflow.clients.getConnection('second'), isNull);
        expect(changes, greaterThan(0));
        await sub.cancel();
      });
    });
  });

  /// Lets DWDS announce to the client of [browser] that it registered [service].
  Future<void> registerService(_Browser browser, String service) async {
    browser.loggingSocket.add(
      jsonEncode({
        'jsonrpc': '2.0',
        'method': 'streamNotify',
        'params': {
          'streamId': 'Service',
          'event': {
            'type': 'Event',
            'kind': 'ServiceRegistered',
            'timestamp': 0,
            'service': service,
            'method': 's0.$service',
            'alias': 'DWDS',
          },
        },
      }),
    );
    await pumpEventQueue();
  }

  test('refresh reloads the page through DWDS when it debugs Chrome', () async {
    await _withWorkflow(null, (fixture) async {
      final browser = await fixture.connectBrowser('browser');
      // Only registered when DWDS debugs Chrome.
      await registerService(browser, 'fullReload');
      await registerService(browser, 'ext.dwds.reload');

      await fixture.workflow.refreshClients();
      expect(browser.calls, ['s0.fullReload']);
    });
  });

  test('refresh lets the app reload its page when DWDS cannot', () async {
    await _withWorkflow(null, (fixture) async {
      final browser = await fixture.connectBrowser('browser');
      // Without Chrome debugging, DWDS registers this service as well,
      // but only answers it with "Reload not implemented".
      await registerService(browser, 'ext.dwds.reload');

      await fixture.workflow.refreshClients();
      expect(browser.calls, [_refreshCall]);
    });
  });
}

/// Runs [test] against a `jaspr serve` workflow started with the
/// optional `--auto` mode [auto] in the rendering [mode], stopping it afterwards.
Future<void> _withWorkflow(
  String? auto,
  Future<void> Function(_WorkflowFixture) test, {
  JasprMode mode = JasprMode.client,
  List<String> args = const [],
}) async {
  final io = FakeIO();
  addTearDown(io.tearDown);
  await io.runZoned(() async {
    final fixture = _WorkflowFixture(io);
    try {
      await fixture.start(auto, mode, args);
      await test(fixture);
    } finally {
      await fixture.stop();
    }
  });
}

/// A running `jaspr serve` command backed by fake IO, a fake build daemon,
/// and mocked DWDS browser connections.
class _WorkflowFixture {
  _WorkflowFixture(this.io);

  final FakeIO io;
  final dwds = _Dwds();
  final apps = StreamController<AppConnection>();
  final browsers = <_Browser>[];
  late final FakeBuildDaemon buildDaemon;
  late final ServeCommand command;

  /// The socket the proxy of `jaspr serve` accepts its connections on.
  late final FakeServerSocket proxySocket;
  late final Future<void> serve;
  Object? serveError;
  bool serveFinished = false;

  DevWorkflow get workflow => command.workflow;

  /// Starts `jaspr serve` and waits until it's serving and listening for apps.
  ///
  /// Modes other than client skip starting the server process.
  Future<void> start(String? auto, JasprMode mode, [List<String> args = const []]) async {
    io.stdin.hasTerminalOverride = true;
    io.setupFakeProject('myapp', mode: mode.name);
    io.stubDartSDK();
    buildDaemon = io.setupFakeBuildDaemon();
    final runner = JasprCommandRunner(false, false);
    command = runner.commands['serve']! as ServeCommand;
    serve = runner
        .run([
          'serve',
          '--verbose',
          if (auto != null) '--auto=$auto',
          if (mode != JasprMode.client) '--skip-server',
          ...args,
        ])
        .then<void>(
          (_) => serveFinished = true,
          onError: (Object error, StackTrace stack) {
            serveError = error;
            serveFinished = true;
          },
        );

    await expectLater(io.stdout.queue, emitsWithTimeout(emitsThrough('[BUILDER] Starting initial build...')));
    await io.runInitialBuild(buildDaemon);
    proxySocket = await io.serverSockets.next;
    await expectLater(
      io.stdout.queue,
      emitsWithTimeout(
        emitsThrough(mode == JasprMode.client ? '[LOG] Serving at http://localhost:8080' : contains('Skipping server')),
      ),
    );

    when(() => dwds.connectedApps).thenAnswer((_) => apps.stream);
    workflow.clients.listenTo(dwds);
  }

  /// Connects a new mocked browser with [appId] and
  /// waits until its client connection has started.
  Future<_Browser> connectBrowser(String appId) async {
    final browser = _Browser(appId);
    browsers.add(browser);
    when(() => dwds.debugConnection(browser.app)).thenAnswer((_) async => browser.debug);

    // The connection uses a separate VM service socket for logging and service
    // registration. Exercise its normal setup so onDone and disposal are real.
    final socket = FakeSocket(InternetAddress.loopbackIPv4, 0);
    when(() => io.sockets.connect('localhost', 9000)).thenAnswer((_) async => socket);
    final pendingLoggingSocket = io.upgradeToReverseWebSocket(socket);
    apps.add(browser.app);
    await pumpEventQueue();
    browser.loggingSocket = await pendingLoggingSocket;
    browser.loggingSocket.listen((data) {
      final request = jsonDecode(data as String) as Map<String, Object?>;
      browser.loggingSocket.add(
        jsonEncode({
          'jsonrpc': '2.0',
          'id': request['id'],
          'result': {'type': 'Success'},
        }),
      );
    });
    await browser.started.future;
    expect(workflow.clients.getConnection(appId)?.vmService, same(browser.service));
    return browser;
  }

  /// Triggers an update with the keyboard [shortcut],
  /// or a successful build if `null`,
  /// and waits until each browser
  /// without a [_Browser.failingRpc] has completed [lastRpc].
  ///
  /// If [warning] is provided, also waits for it to be logged.
  Future<void> update(String lastRpc, {String? shortcut, String? warning}) async {
    final updated = [
      for (final browser in browsers)
        if (browser.failingRpc == null) browser.completedRpcs.stream.firstWhere((method) => method == lastRpc),
    ].wait;
    if (shortcut != null) {
      io.stdin.addBytes(utf8.encode(shortcut));
    } else {
      buildDaemon.sendMessage(
        BuildResults((b) {
          b.results.add(
            DefaultBuildResult((b) {
              b.target = 'web';
              b.status = BuildStatus.succeeded;
            }),
          );
        }),
      );
    }

    // Stop promptly on the original regression instead of waiting for a reload
    // that can never finish after BaseCommand shuts down the workflow.
    await Future.any([updated, serve]).timeout(const Duration(seconds: 10));
    expect(serveError, isNull);
    expect(serveFinished, isFalse);
    await updated;
    if (warning != null) {
      await expectLater(io.stdout.queue, emitsWithTimeout(emitsThrough(contains(warning))));
    }
    if (shortcut != null) {
      await expectLater(
        io.stdout.queue,
        emitsWithTimeout(emitsThrough('[CLIENT] ${shortcut == 'r' ? 'Reload' : 'Restart'} complete.')),
      );
    }
    await pumpEventQueue();
  }

  /// Reports a build of the web target with [status] from the build daemon.
  void sendBuild(BuildStatus status) {
    buildDaemon.sendMessage(
      BuildResults((b) {
        b.results.add(
          DefaultBuildResult((b) {
            b.target = 'web';
            b.status = status;
          }),
        );
      }),
    );
  }

  /// Stops the serve command and closes all fake connections.
  Future<void> stop() async {
    await command.stop();
    await serve;
    await apps.close();
    for (final browser in browsers) {
      await browser.loggingSocket.close();
      await browser.completedRpcs.close();
    }
    await buildDaemon.close();
  }
}

/// A mocked browser app connection with a VM service that records RPCs.
class _Browser {
  _Browser(String appId) {
    when(() => app.request).thenReturn(ConnectRequest(appId: appId, instanceId: appId, entrypointPath: 'main.dart'));
    when(() => app.runMain()).thenAnswer((_) => started.complete());
    when(() => debug.vmService).thenReturn(service);
    when(() => debug.ddsUri).thenReturn('ws://localhost:9000/ws');
    when(() => debug.uri).thenReturn('ws://localhost:9000/ws');
    when(() => debug.port).thenReturn(0);
    when(() => debug.onDone).thenAnswer((_) => done.future);
    when(() => debug.close()).thenAnswer((_) async {
      if (!done.isCompleted) done.complete();
    });
    when(() => service.getVM()).thenAnswer((_) async {
      await _rpc('getVM');
      return vm.VM(
        isolates: [vm.IsolateRef(id: 'isolates/1', name: 'main')],
      );
    });
    when(() => service.reloadSources('isolates/1')).thenAnswer((_) async {
      await _rpc('reloadSources');
      return vm.ReloadReport(success: true);
    });
    when(() => service.callServiceExtension(any(), args: any(named: 'args'))).thenAnswer((invocation) async {
      final method = invocation.positionalArguments.first as String;
      await _rpc(method);
      return vm.Success();
    });
  }

  final app = _App();
  final debug = _Debug();
  final service = _Vm();
  final started = Completer<void>();
  final done = Completer<void>();
  final completedRpcs = StreamController<String>.broadcast();

  /// The VM service methods called on this browser, in order.
  final calls = <String>[];
  late final WebSocket loggingSocket;

  /// A VM service method that should throw as if the browser disconnected.
  String? failingRpc;

  /// Called before each recorded RPC, allowing tests to pause mid-update.
  Future<void> Function(String method)? beforeRpc;

  Future<void> _rpc(String method) async {
    calls.add(method);
    await beforeRpc?.call(method);
    if (method == failingRpc) throw StateError('VM service disconnected');
    completedRpcs.add(method);
  }

  /// Closes the debug connection and waits for the client to be cleaned up.
  Future<void> disconnect() async {
    await debug.close();
    await pumpEventQueue();
  }
}

class _Dwds extends Mock implements Dwds {}

class _App extends Mock implements AppConnection {}

class _Debug extends Mock implements DebugConnection {}

class _Vm extends Mock implements vm.VmService {}

class _Server extends Mock implements ServerRunner {}
