import 'dart:async';
import 'dart:typed_data';

import 'package:fl_clash/core/concord/android_core.dart';
import 'package:fl_clash/core/concord/frame_channel.dart';
import 'package:fl_clash/core/desktop/model.dart';
import 'package:fl_clash/core/event.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/plugins/service.dart';
import 'package:flutter_test/flutter_test.dart';

const _state = SharedState(
  stopTip: 'stop',
  startTip: 'start',
  currentProfileName: 'p',
  stopText: 's',
  onlyStatisticsProxy: false,
);

class _FakeService implements Service {
  final calls = <String>[];
  final sessions = <int>[];
  String initError = '';
  String syncError = '';
  Completer<String>? initGate;

  @override
  Future<String> init() async {
    calls.add('init');
    final gate = initGate;
    if (gate != null) {
      return gate.future;
    }
    return initError;
  }

  @override
  Future<String> syncState(SharedState state) async {
    calls.add('syncState');
    return syncError;
  }

  @override
  void attachSession(int session) => sessions.add(session);

  @override
  Future<bool?> start(SharedState state) async {
    calls.add('start');
    return true;
  }

  @override
  Future<bool?> stop() async {
    calls.add('stop');
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeSessionChannel implements SessionFrameChannel {
  final void Function(int session) onSession;
  final _frames = StreamController<Uint8List>.broadcast(sync: true);
  final _events = StreamController<ChannelEvent>.broadcast(sync: true);
  final log = <String>[];
  int _session = 0;
  int _next = 0;

  _FakeSessionChannel(this.onSession);

  @override
  Stream<Uint8List> get frames => _frames.stream;

  @override
  Stream<ChannelEvent> get events => _events.stream;

  @override
  int? get generation => _session == 0 ? null : _session;

  @override
  void connect() {
    if (_session != 0) return;
    _session = ++_next;
    log.add('connect $_session');
    _events.add(ChannelConnected(_session));
    onSession(_session);
  }

  @override
  void disconnect([Object? error]) {
    final session = _session;
    if (session == 0) return;
    _session = 0;
    log.add('disconnect $session');
    _events.add(ChannelDisconnected(session, error: error));
    onSession(0);
  }

  @override
  Future<int> waitUntilConnected(Duration timeout) async => _session;

  @override
  void send(List<int> frame) {}

  @override
  Future<void> close() async {
    await _frames.close();
    await _events.close();
  }
}

class _Crashes with CoreEventListener {
  final messages = <String>[];

  @override
  void onCrash(String message) => messages.add(message);
}

void main() {
  late _FakeService service;
  late _FakeSessionChannel channel;
  late AndroidConcordCore core;

  setUp(() {
    service = _FakeService();
    core = AndroidConcordCore(
      service,
      sharedState: () => _state,
      frames: (onSession) => channel = _FakeSessionChannel(onSession),
    );
  });

  test('start loads the Core, opens the session, reports it and syncs '
      'state', () async {
    final result = await core.start();
    expect(result.outcome, CoreLifecycleOutcome.applied);
    expect(service.calls, ['init', 'syncState']);
    expect(channel.log, ['connect 1']);
    expect(service.sessions, [1]);
    expect(core.session.connected, isTrue);
    final again = await core.start();
    expect(again.outcome, CoreLifecycleOutcome.coalesced);
    expect(channel.log, ['connect 1']);
  });

  test('a load failure opens no session', () async {
    service.initError = 'libconcord.so missing';
    await expectLater(core.start(), throwsA(isA<StateError>()));
    expect(channel.log, isEmpty);
    expect(service.sessions, isEmpty);
  });

  test('a sync failure closes the session it opened', () async {
    service.syncError = 'bad state';
    await expectLater(core.start(), throwsA(isA<StateError>()));
    expect(channel.log, ['connect 1', 'disconnect 1']);
    expect(service.sessions, [1, 0]);
    expect(core.session.connected, isFalse);
  });

  test('stop and restart close and reopen the session', () async {
    await core.start();
    final stopped = await core.stop();
    expect(stopped.outcome, CoreLifecycleOutcome.applied);
    final idle = await core.stop();
    expect(idle.outcome, CoreLifecycleOutcome.coalesced);
    await core.start();
    await core.restart();
    expect(channel.log, [
      'connect 1',
      'disconnect 1',
      'connect 2',
      'disconnect 2',
      'connect 3',
    ]);
    expect(service.sessions, [1, 0, 2, 0, 3]);
  });

  test('a stop waits for a start in flight', () async {
    service.initGate = Completer<String>();
    final starting = core.start();
    final stopping = core.stop();
    service.initGate!.complete('');
    expect((await starting).outcome, CoreLifecycleOutcome.applied);
    expect((await stopping).outcome, CoreLifecycleOutcome.applied);
    expect(channel.log, ['connect 1', 'disconnect 1']);
  });

  test('close ends the session and refuses later starts', () async {
    await core.start();
    await core.session.close();
    expect(channel.log, ['connect 1', 'disconnect 1']);
    await expectLater(core.start(), throwsA(isA<StateError>()));
  });

  test('a session the Core ends reaches the app as a crash event', () async {
    final crashes = _Crashes();
    coreEventManager.addListener(crashes);
    addTearDown(() => coreEventManager.removeListener(crashes));
    await core.start();
    channel.disconnect(StateError('The Core ended the session'));
    await pumpEventQueue();
    expect(crashes.messages, hasLength(1));
    expect(crashes.messages.single, contains('The Core ended the session'));
    expect(core.session.connected, isFalse);
    await core.stop();
    await pumpEventQueue();
    expect(crashes.messages, hasLength(1));
  });

  test('listeners start and stop through the platform service, as the Go '
      'build did', () async {
    expect(await core.startListener(), isTrue);
    expect(await core.stopListener(), isTrue);
    expect(service.calls, ['start', 'stop']);
  });

  test('a host without libconcord.so keeps the Go core', () {
    expect(androidHasConcordCore(), isFalse);
  });
}
