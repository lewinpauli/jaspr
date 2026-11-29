import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:async/async.dart';
import 'package:dwds/data/connect_request.dart';
import 'package:dwds/dwds.dart';
import 'package:http/http.dart' as http;
import 'package:jaspr_cli/src/commands/base_command.dart';
import 'package:jaspr_cli/src/dev/client_manager.dart';
import 'package:jaspr_cli/src/dev/dev_workflow.dart';
import 'package:jaspr_cli/src/dev/page_status.dart';
import 'package:jaspr_cli/src/helpers/proxy_helper.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

class MockDevWorkflow extends Mock implements DevWorkflow {}

class MockClientManager extends Mock implements ClientManager {}

class MockClientConnection extends Mock implements ClientConnection {}

class MockAppConnection extends Mock implements AppConnection {}

class TestCommand extends BaseCommand with ProxyHelper {
  @override
  String get name => 'test';

  @override
  String get description => 'Test command';

  @override
  Future<int> runCommand() async => 0;
}

void main() {
  group('ProxyHelper redirectNotFound', () {
    late HttpServer server;
    late http.Client client;

    setUp(() async {
      client = http.Client();
      final mockDevWorkflow = MockDevWorkflow();

      when(() => mockDevWorkflow.client).thenReturn(client);
      when(() => mockDevWorkflow.handler).thenReturn((req) async {
        if (req.url.path.isEmpty) {
          return Response.ok('root page');
        }
        return Response.notFound('Not found');
      });

      final command = TestCommand();
      server = await command.startProxy(
        0,
        devWorkflow: mockDevWorkflow,
        redirectNotFound: true,
      );
    });

    tearDown(() async {
      await server.close(force: true);
      client.close();
    });

    test('redirects valid routes containing "dwds" to root', () async {
      final res = await client.get(Uri.parse('http://localhost:${server.port}/guides/dwds'));
      expect(res.statusCode, equals(200));
      expect(res.body, equals('root page'));

      final res2 = await client.get(Uri.parse('http://localhost:${server.port}/dwds'));
      expect(res2.statusCode, equals(200));
      expect(res2.body, equals('root page'));
    });

    test('redirects valid route /null to root', () async {
      final res = await client.get(Uri.parse('http://localhost:${server.port}/null'));
      expect(res.statusCode, equals(200));
      expect(res.body, equals('root page'));
    });

    test('does not redirect concrete DWDS endpoint prefixes', () async {
      final res = await client.get(Uri.parse('http://localhost:${server.port}/\$dwdsSseHandler'));
      expect(res.statusCode, equals(404));

      final res2 = await client.get(Uri.parse('http://localhost:${server.port}/\$dwdsExtensionAuthentication'));
      expect(res2.statusCode, equals(404));
    });

    test('does not redirect concrete internal endpoint prefixes', () async {
      final res = await client.get(Uri.parse('http://localhost:${server.port}/\$jasprInternal'));
      expect(res.statusCode, equals(404));
    });
  });

  group('ProxyHelper statusIndicator', () {
    const entrypoint = '/* ENTRYPOINT_EXTENTION_MARKER */\n(function() {\n  main();\n})();\n';

    late HttpServer server;
    late http.Client client;
    late PageStatus status;
    late MockClientManager clients;
    late List<Request> entrypointRequests;
    late List<WebSocket> sockets;

    Future<void> startProxy({required bool statusIndicator}) async {
      sockets = [];
      client = http.Client();
      status = PageStatus(autoUpdate: true);
      clients = MockClientManager();
      entrypointRequests = [];
      final mockDevWorkflow = MockDevWorkflow();

      when(() => mockDevWorkflow.client).thenReturn(client);
      when(() => mockDevWorkflow.status).thenReturn(status);
      when(() => mockDevWorkflow.clients).thenReturn(clients);
      when(() => clients.getConnection(any())).thenReturn(null);
      when(() => mockDevWorkflow.handler).thenReturn((req) async {
        if (req.url.path == 'main.client.dart.js') {
          entrypointRequests.add(req);
          return Response.ok(
            entrypoint,
            headers: {'content-type': 'application/javascript', 'etag': 'abc'},
          );
        }
        return Response.notFound('Not found');
      });

      server = await TestCommand().startProxy(0, devWorkflow: mockDevWorkflow, statusIndicator: statusIndicator);
    }

    tearDown(() async {
      await server.close(force: true);
      client.close();
    });

    Uri uri(String path) => Uri.parse('http://localhost:${server.port}/$path');

    /// Connects like the status indicator of a page of the app [appId].
    Future<StreamQueue<Map<String, Object?>>> connect([String? appId]) async {
      final query = appId != null ? '?app=$appId' : '';
      final socket = await WebSocket.connect('ws://localhost:${server.port}/\$jasprStatus$query');
      addTearDown(socket.close);
      sockets.add(socket);
      return StreamQueue(socket.map((message) => jsonDecode(message as String) as Map<String, Object?>));
    }

    /// A client of the app [appId] that the proxy finds for its pages.
    MockClientConnection addClient(String appId, {bool isUnresponsive = false}) {
      final app = MockAppConnection();
      when(
        () => app.request,
      ).thenReturn(ConnectRequest(appId: appId, instanceId: appId, entrypointPath: 'main.dart'));
      final connection = MockClientConnection();
      when(() => connection.appConnection).thenReturn(app);
      when(() => connection.appliedBuild).thenReturn(0);
      when(() => connection.isUnresponsive).thenReturn(isUnresponsive);
      when(() => connection.isCatchingUp).thenReturn(false);
      when(() => clients.getConnection(appId)).thenReturn(connection);
      return connection;
    }

    test('adds the status script in front of the entrypoint script', () async {
      await startProxy(statusIndicator: true);

      final res = await client.get(uri('main.client.dart.js'));
      expect(res.statusCode, 200);
      expect(res.body, '${pageStatusScript(server.port)}$entrypoint');
      expect(
        '\n'.allMatches(res.body).length,
        '\n'.allMatches(entrypoint).length,
        reason: 'The lines of the entrypoint script must stay where they are.',
      );
    });

    test('does not let the browser cache the entrypoint script', () async {
      await startProxy(statusIndicator: true);

      final res = await client.get(
        uri('main.client.dart.js'),
        headers: {'if-none-match': 'abc', 'if-modified-since': 'Wed, 21 Oct 2026 07:28:00 GMT'},
      );
      // The script contains the port of the proxy, so a cached copy of an earlier run would connect to the wrong one.
      expect(res.headers['cache-control'], 'no-store');
      expect(res.headers, isNot(contains('etag')));
      expect(entrypointRequests.single.headers, isNot(contains('if-none-match')));
      expect(entrypointRequests.single.headers, isNot(contains('if-modified-since')));
    });

    test('leaves the entrypoint script alone without the flag', () async {
      await startProxy(statusIndicator: false);

      final res = await client.get(uri('main.client.dart.js'), headers: {'if-none-match': 'abc'});
      expect(res.body, entrypoint);
      expect(res.headers['etag'], 'abc');
      expect(entrypointRequests.single.headers['if-none-match'], 'abc');

      final status = await client.get(uri(r'$jasprStatus'));
      expect(status.statusCode, 404);
    });

    test('sends the status to a page and again whenever it changes', () async {
      await startProxy(statusIndicator: true);
      final messages = await connect();

      expect(
        await messages.next,
        allOf(containsPair('build', 0), containsPair('building', false), containsPair('connected', false)),
      );

      status.buildStarted();
      expect(await messages.next, containsPair('building', true));

      status.buildSucceeded();
      expect(await messages.next, allOf(containsPair('building', false), containsPair('build', 1)));

      // A change that a page can't see isn't sent again.
      status.notify();
      status.buildFailed();
      expect(await messages.next, allOf(containsPair('failed', true), containsPair('build', 1)));
    });

    test('sends each page the state of its own client', () async {
      await startProxy(statusIndicator: true);
      final behind = addClient('behind', isUnresponsive: true);
      status.buildSucceeded();

      final behindPage = await connect('behind');
      final otherPage = await connect('other');
      expect(
        await behindPage.next,
        allOf(containsPair('connected', true), containsPair('applied', 0), containsPair('unresponsive', true)),
      );
      expect(await otherPage.next, allOf(containsPair('connected', false), isNot(contains('applied'))));

      // The client caught up.
      when(() => behind.appliedBuild).thenReturn(1);
      when(() => behind.isUnresponsive).thenReturn(false);
      status.notify();
      expect(await behindPage.next, allOf(containsPair('applied', 1), containsPair('unresponsive', false)));
    });

    test('finds the client of a page once the page knows the id of its app', () async {
      await startProxy(statusIndicator: true);
      addClient('app');
      final messages = await connect();
      expect(await messages.next, containsPair('connected', false));

      // The debug client sets the id after the status script has connected.
      sockets.single.add(jsonEncode({'type': 'page', 'app': 'app', 'title': 'Home', 'path': '/', 'hidden': false}));
      expect(await messages.next, allOf(containsPair('connected', true), containsPair('applied', 0)));
    });

    test('answers a page that asks again, so a tab from the background is not left with an old state', () async {
      await startProxy(statusIndicator: true);
      final messages = await connect();
      final first = await messages.next;

      sockets.single.add(jsonEncode({'type': 'page', 'title': 'Home', 'path': '/', 'hidden': false}));
      expect(await messages.next, first);
    });

    test('tells a page which tab its client waits for, from what the tabs report', () async {
      await startProxy(statusIndicator: true);
      addClient('app', isUnresponsive: true);
      final home = await connect('app');
      final about = await connect('app');
      await home.next;
      await about.next;

      sockets[0].add(jsonEncode({'type': 'page', 'app': 'app', 'title': 'Home', 'path': '/', 'operations': true}));
      sockets[1].add(
        jsonEncode({
          'type': 'page',
          'app': 'app',
          'title': 'About',
          'path': '/about',
          'hidden': true,
          'operations': true,
        }),
      );
      await home.next;
      await about.next;

      final update = Completer<void>();
      final updating = status.runUpdate(() => update.future);
      sockets[0].add(jsonEncode({'type': 'operation', 'name': 'hotReload', 'done': false}));
      sockets[0].add(jsonEncode({'type': 'operation', 'name': 'hotReload', 'done': true}));
      // Something the proxy doesn't know must not close the connection.
      sockets[0].add('not json');
      sockets[0].add(jsonEncode({'type': 'unknown'}));
      // Wait until the proxy has read the reports of the tab. It answers a
      // page message even if nothing changed, which is the only way a
      // message is repeated.
      sockets[0].add(jsonEncode({'type': 'page', 'app': 'app', 'title': 'Home', 'path': '/', 'operations': true}));
      var previous = await home.next;
      while (true) {
        final message = await home.next.timeout(const Duration(seconds: 5));
        if (jsonEncode(message) == jsonEncode(previous)) break;
        previous = message;
      }
      status.clientStalled('app');

      Future<Object?> waitingFor(StreamQueue<Map<String, Object?>> messages) async {
        while (true) {
          final message = await messages.next.timeout(const Duration(seconds: 5));
          if (message.containsKey('waitingFor')) return message['waitingFor'];
        }
      }

      expect(await waitingFor(home), [
        {'title': 'About', 'path': '/about', 'hidden': true, 'self': false},
      ]);
      expect(await waitingFor(about), [
        {'title': 'About', 'path': '/about', 'hidden': true, 'self': true},
      ]);

      update.complete();
      await updating;
    });

    test('forgets a tab that closes its connection', () async {
      await startProxy(statusIndicator: true);
      addClient('app', isUnresponsive: true);
      final home = await connect('app');
      await connect('app');
      await home.next;

      final update = Completer<void>();
      final updating = status.runUpdate(() => update.future);
      // The only tab left is the one the client waits for.
      await sockets[1].close();
      await pumpEventQueue();
      status.clientStalled('app');
      update.complete();
      await updating;

      expect(status.toJson(clients.getConnection('app'))['waitingFor'], [containsPair('self', false)]);
    });

    test('forgets a tab that breaks the web socket protocol', () async {
      await startProxy(statusIndicator: true);
      addClient('app', isUnresponsive: true);
      final home = await connect('app');
      await home.next;

      // A second tab that speaks the web socket protocol by hand, to break it.
      final broken = await Socket.connect('localhost', server.port);
      addTearDown(broken.destroy);
      final received = StreamQueue(broken);
      broken.write(
        'GET /\$jasprStatus?app=app HTTP/1.1\r\n'
        'Host: localhost\r\n'
        'Connection: Upgrade\r\n'
        'Upgrade: websocket\r\n'
        'Sec-WebSocket-Version: 13\r\n'
        'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n'
        '\r\n',
      );
      expect(latin1.decode(await received.next), startsWith('HTTP/1.1 101'));

      // A frame of a client has to be masked, this one isn't.
      broken.add([0x81, 0x02, 0x68, 0x69]);
      await broken.flush();
      // The proxy gives up the connection.
      await received.rest.drain<void>().timeout(const Duration(seconds: 5));
      await pumpEventQueue();

      // The tab that is left is the only one of the app, so it is the one the client waits for.
      final update = Completer<void>();
      final updating = status.runUpdate(() => update.future);
      status.clientStalled('app');
      update.complete();
      await updating;
      expect(status.toJson(clients.getConnection('app'))['waitingFor'], [containsPair('title', '')]);
    });

    test('closes the connection of a page when the workflow shuts down', () async {
      await startProxy(statusIndicator: true);
      final messages = await connect();
      await messages.next;

      await status.close();
      expect(await messages.hasNext.timeout(const Duration(seconds: 5)), isFalse);
    });
  });
}
