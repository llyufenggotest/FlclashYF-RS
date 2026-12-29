import 'dart:async';
import 'dart:ffi' show DynamicLibrary;

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/plugins/service.dart';

import '../desktop/model.dart';
import '../event.dart';
import 'concord_handler.dart';
import 'core_client.dart';
import 'ffi_channel.dart';
import 'frame_channel.dart';

/// Whether this APK carries the concord Core. An `android_core: concord`
/// build packs libconcord.so and no Go libclash; a Go build packs no
/// libconcord.so, so the answer always matches the native side.
bool androidHasConcordCore() {
  try {
    DynamicLibrary.open('libconcord.so');
    return true;
  } catch (_) {
    return false;
  }
}

/// Whether this iOS app links the concord Core (libconcord_ios.a, `ios_core: concord`).
bool iosHasConcordCore() {
  try {
    return DynamicLibrary.process().providesSymbol('concord_open');
  } catch (_) {
    return false;
  }
}

typedef SessionFramesFactory =
    SessionFrameChannel Function(void Function(int session) onSession);

/// The Android session with the concord Core, after upstream FlClash's
/// CoreLib: the platform loads the Core on `init`, Dart opens its own FFI
/// session, and the platform learns the session so it ends with the engine.
final class AndroidConcordSession {
  final Service _service;
  final SessionFrameChannel frames;
  final SharedState Function() _sharedState;
  late final StreamSubscription<ChannelEvent> _events;
  bool _connected = false;
  bool _closed = false;
  int _revision = 0;
  Future<void> _last = Future<void>.value();

  AndroidConcordSession(
    this._service, {
    required SessionFramesFactory frames,
    required SharedState Function() sharedState,
  }) : frames = frames(_service.attachSession),
       _sharedState = sharedState {
    _events = this.frames.events.listen(_onChannelEvent);
  }

  bool get connected => _connected;

  void _onChannelEvent(ChannelEvent event) {
    if (event is! ChannelDisconnected || !_connected || _closed) {
      return;
    }
    _connected = false;
    commonPrint.log(
      'Core session lost (generation ${event.generation}): ${event.error}',
      logLevel: LogLevel.warning,
    );
    coreEventManager.sendEvent(
      CoreEvent(
        type: CoreEventType.crash,
        data: event.error?.toString() ?? 'core done',
      ),
    );
  }

  /// One transition at a time, so a stop waits for a start in flight.
  Future<CoreLifecycleResult> _enqueue(
    Future<CoreLifecycleResult> Function(int revision) transition,
  ) {
    final revision = ++_revision;
    final result = _last.then((_) => transition(revision));
    _last = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<CoreLifecycleResult> start() {
    if (_closed) {
      return Future.error(StateError('Core lifecycle is closed'));
    }
    return _enqueue(_start);
  }

  Future<CoreLifecycleResult> _start(int revision) async {
    if (_connected) {
      return _result(revision, CoreLifecycleOutcome.coalesced);
    }
    if (_closed) {
      return _result(revision, CoreLifecycleOutcome.superseded);
    }
    final initializationError = await _service.init();
    if (initializationError.isNotEmpty) {
      throw StateError(initializationError);
    }
    if (_closed) {
      return _result(revision, CoreLifecycleOutcome.superseded);
    }
    frames.connect();
    _connected = true;
    final String syncError;
    try {
      syncError = await _service.syncState(_sharedState());
    } catch (_) {
      _disconnect();
      rethrow;
    }
    if (syncError.isNotEmpty) {
      _disconnect();
      throw StateError(syncError);
    }
    if (_closed) {
      return _result(revision, CoreLifecycleOutcome.superseded);
    }
    return _result(revision, CoreLifecycleOutcome.applied);
  }

  void _disconnect() {
    _connected = false;
    frames.disconnect();
  }

  Future<CoreLifecycleResult> stop() {
    if (_closed) {
      return Future.error(StateError('Core lifecycle is closed'));
    }
    return _enqueue(_stop);
  }

  Future<CoreLifecycleResult> _stop(int revision) async {
    if (!_connected) {
      return _result(revision, CoreLifecycleOutcome.coalesced);
    }
    _disconnect();
    return _result(revision, CoreLifecycleOutcome.applied);
  }

  Future<CoreLifecycleResult> restart() {
    if (_closed) {
      return Future.error(StateError('Core lifecycle is closed'));
    }
    return _enqueue((revision) async {
      await _stop(revision);
      return _start(revision);
    });
  }

  Future<CoreLifecycleResult>? _closing;

  Future<CoreLifecycleResult> close() => _closing ??= _close();

  Future<CoreLifecycleResult> _close() async {
    _closed = true;
    try {
      return await _enqueue(_stop);
    } finally {
      await _events.cancel();
    }
  }

  static CoreLifecycleResult _result(
    int revision,
    CoreLifecycleOutcome outcome,
  ) => CoreLifecycleResult(revision: revision, outcome: outcome);
}

/// The FlClashYF Core on Android with the concord core: RPC over the FFI
/// session, while the platform service (VpnService, keep-alive) starts and
/// stops the engine's listeners exactly as it did for the Go core.
class AndroidConcordCore extends ConcordCoreHandler {
  final Service _service;
  final SharedState Function() _sharedState;
  final AndroidConcordSession session;

  AndroidConcordCore._(this._service, this._sharedState, this.session)
    : super(
        client: CoreClient(session.frames),
        lifecycle: ConcordLifecycle(
          start: session.start,
          restart: session.restart,
          stop: session.stop,
          close: session.close,
        ),
      );

  factory AndroidConcordCore(
    Service service, {
    required SharedState Function() sharedState,
    SessionFramesFactory? frames,
  }) {
    final session = AndroidConcordSession(
      service,
      frames: frames ?? (onSession) => FfiFrameChannel(onSession: onSession),
      sharedState: sharedState,
    );
    return AndroidConcordCore._(service, sharedState, session);
  }

  /// The platform service binds VpnService/ProxyService and then starts the
  /// engine (AppCore.startListener), as the Go build did.
  @override
  Future<bool?> startListener() => _service.start(_sharedState());

  @override
  Future<bool?> stopListener() => _service.stop();
}
