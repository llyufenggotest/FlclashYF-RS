import 'dart:async';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/plugins/service.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/state.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

import 'concord/android_core.dart';
import 'concord/ffi_channel.dart';
import 'desktop/model.dart';
import 'interface.dart';
import 'method.dart';

class CoreLib extends CoreHandlerInterface {
  static CoreLib? _instance;

  final Service? _service;
  final bool _listenerManagedByService;

  Completer<bool> _connectedCompleter = Completer<bool>();
  Future<CoreLifecycleResult>? _closeOperation;
  int _lifecycleRevision = 0;
  int _methodCallId = 0;
  bool _closed = false;

  CoreLib._internal()
    : _service = service,
      _listenerManagedByService = system.isIOS;

  @visibleForTesting
  CoreLib.scoped(Service this._service, {bool listenerManagedByService = false})
    : _listenerManagedByService = listenerManagedByService;

  @visibleForTesting
  static void resetInstance() {
    _instance = null;
  }

  factory CoreLib() {
    _instance ??= CoreLib._internal();
    return _instance!;
  }

  @override
  Future<CoreLifecycleResult> start() async {
    if (_closed) {
      throw StateError('Core lifecycle is closed');
    }
    final revision = ++_lifecycleRevision;
    if (_connectedCompleter.isCompleted) {
      return CoreLifecycleResult(
        revision: revision,
        outcome: CoreLifecycleOutcome.coalesced,
      );
    }
    final initializationError = await _service?.init() ?? '';
    if (initializationError.isNotEmpty) {
      throw StateError(initializationError);
    }
    _connectedCompleter.complete(true);
    final syncError =
        await _service?.syncState(
          globalState.container.read(sharedStateProvider),
        ) ??
        '';
    if (syncError.isNotEmpty) {
      _connectedCompleter = Completer<bool>();
      await _service?.shutdown();
      throw StateError(syncError);
    }
    return CoreLifecycleResult(
      revision: revision,
      outcome: CoreLifecycleOutcome.applied,
    );
  }

  @override
  Future<CoreLifecycleResult> restart() async {
    await stop();
    return start();
  }

  @override
  Future<CoreLifecycleResult> stop() => _stop();

  Future<CoreLifecycleResult> _stop({bool allowClosed = false}) async {
    if (_closed && !allowClosed) {
      throw StateError('Core lifecycle is closed');
    }
    final revision = ++_lifecycleRevision;
    if (!_connectedCompleter.isCompleted) {
      return CoreLifecycleResult(
        revision: revision,
        outcome: CoreLifecycleOutcome.coalesced,
      );
    }
    _connectedCompleter = Completer<bool>();
    final stopped = await _service?.shutdown() ?? true;
    if (!stopped) {
      throw StateError('Mobile Core service shutdown failed');
    }
    return CoreLifecycleResult(
      revision: revision,
      outcome: CoreLifecycleOutcome.applied,
    );
  }

  @override
  Future<CoreLifecycleResult> close() {
    return _closeOperation ??= _close();
  }

  Future<CoreLifecycleResult> _close() async {
    _closed = true;
    return _stop(allowClosed: true);
  }

  @override
  Future<bool?> startListener() async {
    if (_listenerManagedByService) {
      return _service?.start(globalState.container.read(sharedStateProvider));
    }
    final listenerStarted = await super.startListener();
    if (listenerStarted != true) {
      return listenerStarted;
    }
    final serviceStarted = await _service?.start(
      globalState.container.read(sharedStateProvider),
    );
    return serviceStarted == true ? true : null;
  }

  @override
  Future<bool?> stopListener() async {
    final serviceStopped = await _service?.stop();
    if (_listenerManagedByService || serviceStopped != true) {
      return serviceStopped;
    }
    final listenerStopped = await super.stopListener();
    return listenerStopped == true ? true : null;
  }

  @override
  Future<T?> invokeMethod<T>({
    required CoreMethod method,
    Object? arguments,
    Duration? timeout,
  }) {
    return _invokeMethod<T>(
      method: method,
      arguments: arguments,
    ).withTimeout(timeout: timeout, onTimeout: () => null);
  }

  Future<T?> _invokeMethod<T>({
    required CoreMethod method,
    Object? arguments,
  }) async {
    try {
      await _connectedCompleter.future.timeout(coreConnectionWaitDuration);
    } catch (error) {
      commonPrint.log(
        'Invoke method ${method.name} before connection timed out: $error',
        logLevel: coreFailureLogLevel(error),
      );
      return null;
    }
    final id = '${++_methodCallId}';
    final response = await _service?.invokeMethod(
      CoreMethodCall(id: id, method: method, arguments: arguments),
    );
    if (response == null) {
      return null;
    }
    return response.unwrap<T>();
  }
}

CoreHandlerInterface? _androidConcordCore;

/// The mobile Core. An Android APK built with `android_core: concord` carries
/// libconcord.so and no Go core, so Dart talks to concord over its FFI session;
/// a Go build (and iOS) keeps the Go [CoreLib].
CoreHandlerInterface? get coreLib {
  if (!system.isMobile) {
    return null;
  }
  if (system.isAndroid && androidHasConcordCore()) {
    return _androidConcordCore ??= AndroidConcordCore(
      service!,
      sharedState: () => globalState.container.read(sharedStateProvider),
    );
  }
  // iOS with `ios_core: concord`: Dart drives the App's in-process core over FFI
  // (DynamicLibrary.process()); the VPN extension runs its own core, which replays the
  // apply the App saved in the shared home, and the platform service starts/stops it.
  if (system.isIOS && iosHasConcordCore()) {
    return _androidConcordCore ??= AndroidConcordCore(
      service!,
      sharedState: () => globalState.container.read(sharedStateProvider),
      frames: (onSession) => FfiFrameChannel(
        library: NativeConcordLibrary.process,
        onSession: onSession,
      ),
    );
  }
  return CoreLib();
}
