import 'dart:io';

import 'package:fl_clash/core/concord/concord_handler.dart';
import 'package:fl_clash/core/concord/core_client.dart';
import 'package:fl_clash/core/concord/ios_core.dart';
import 'package:fl_clash/core/desktop/model.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/plugins/service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_channel.dart';

class _FakeService implements Service {
  final state = ValueNotifier(TunnelState.disconnected);
  DateTime? runTime;

  @override
  ValueListenable<TunnelState> get tunnelState => state;

  @override
  Future<DateTime?> getRunTime() async => runTime;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A Core that accepts everything.
FakeFrameChannel _core() {
  final channel = FakeFrameChannel();
  channel.sentListener = (message) {
    final id = message['id'];
    if (id == null) return;
    switch (message['method']) {
      case 'core.hello':
        channel.answer(id, helloBody);
      case 'config.apply':
        channel.answer(id, {'warnings': <Object?>[]});
      default:
        channel.answer(id, <String, Object?>{});
    }
  };
  channel.connect();
  return channel;
}

Future<CoreLifecycleResult> _applied() async => const CoreLifecycleResult(
  revision: 1,
  outcome: CoreLifecycleOutcome.applied,
);

List<Object?> _sources(FakeFrameChannel channel) => [
  for (final call in channel.calls('config.apply'))
    ((call['params'] as Map)['source'] as Map).keys.first,
];

void main() {
  late Directory home;
  late _FakeService service;
  late FakeFrameChannel app;
  late List<FakeFrameChannel> tunnels;
  late IosConcordCore core;
  late bool listening;

  SetupParams setup(String node) =>
      SetupParams(selectedMap: {'G': node}, testUrl: 'http://t');

  setUp(() async {
    home = await Directory.systemTemp.createTemp('ios_core_test');
    await File('${home.path}/config.yaml').writeAsString('mode: rule');
    service = _FakeService();
    app = _core();
    tunnels = [];
    listening = true;
    core = IosConcordCore(
      service,
      app: ConcordCoreHandler(
        client: CoreClient(app),
        lifecycle: const ConcordLifecycle(
          start: _applied,
          restart: _applied,
          stop: _applied,
          close: _applied,
        ),
      ),
      dial: () async {
        if (!listening) return null;
        final tunnel = _core();
        tunnels.add(tunnel);
        return tunnel;
      },
      retryDelay: Duration.zero,
    );
  });

  tearDown(() async {
    await core.close();
    await home.delete(recursive: true);
  });

  Future<void> init() => core.init(InitParams(homeDir: home.path, version: 0));

  Future<void> move(TunnelState state) async {
    service.state.value = state;
    await core.settled;
  }

  test(
    'live calls go to the tunnel while it runs, profiles to the app',
    () async {
      await init();
      await core.resetTraffic();
      expect(app.calls('traffic.reset'), hasLength(1));

      await move(TunnelState.connected);
      expect(core.onTunnel, isTrue);
      await core.resetTraffic();
      expect(app.calls('traffic.reset'), hasLength(1));
      expect(tunnels.single.calls('traffic.reset'), hasLength(1));
    },
  );

  test('the app core idles in a home of its own, then replays the shared '
      'one', () async {
    await init();
    await move(TunnelState.connected);
    final idle = app.lastCall('core.init')['params'] as Map;
    expect(idle['home'], isNot(home.path));
    expect(_sources(app), ['fallback']);
    // The tunnel's Core was set up by the extension.
    expect(tunnels.single.calls('core.init'), isEmpty);

    await move(TunnelState.disconnected);
    expect(core.onTunnel, isFalse);
    expect((app.lastCall('core.init')['params'] as Map)['home'], home.path);
    expect(_sources(app), ['fallback', 'replay']);
  });

  test('a setup goes to one core: the tunnel while it runs', () async {
    await init();
    expect(await core.setupConfig(setup('a')), '');
    expect(_sources(app), ['whole']);
    await move(TunnelState.connected);
    expect(await core.setupConfig(setup('b')), '');
    expect(_sources(tunnels.single), contains('whole'));
    expect(_sources(app), ['whole', 'fallback']);
  });

  test('a profile applied while the tunnel was starting reaches it', () async {
    await init();
    await core.setupConfig(setup('a'));
    expect(await core.startListener(), isTrue);
    await core.setupConfig(setup('b'));
    await move(TunnelState.connected);
    expect(_sources(tunnels.single), ['whole']);
  });

  test('a dropped socket is dialled again while the tunnel runs', () async {
    await init();
    await move(TunnelState.connected);
    tunnels.single.disconnect(error: 'suspended');
    await pumpEventQueue();
    await core.settled;
    expect(tunnels, hasLength(2));
    expect(core.onTunnel, isTrue);
  });

  test('a tunnel that does not listen leaves the app core serving', () async {
    listening = false;
    await init();
    await move(TunnelState.connected);
    expect(core.onTunnel, isFalse);
    expect(_sources(app), isEmpty);
    await core.resetTraffic();
    expect(app.calls('traffic.reset'), hasLength(1));
  });

  test('init joins a tunnel that already runs', () async {
    service.runTime = DateTime.now();
    await init();
    expect(core.onTunnel, isTrue);
  });
}
