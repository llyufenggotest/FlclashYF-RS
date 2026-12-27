import 'dart:async';

import 'package:fl_clash/common/constant.dart';
import 'package:fl_clash/common/system.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/core.dart';
import 'package:flutter/foundation.dart';

import 'concord/concord_handler.dart';
import 'concord/core_client.dart';
import 'concord/socket_channel.dart';
import 'desktop/helper_client.dart';
import 'desktop/launcher.dart';
import 'desktop/lifecycle.dart';
import 'desktop/model.dart';
import 'desktop/rpc_client.dart';
import 'desktop/transport.dart';
import 'event.dart';
import 'interface.dart';
import 'method.dart';

class CoreService extends CoreHandlerInterface {
  static CoreService? _instance;

  final DesktopCoreLifecycleController _lifecycle;
  final CoreRpcChannel _rpcClient;
  late final StreamSubscription<DesktopCoreFailure> _crashSubscription;
  Future<CoreLifecycleResult>? _closeOperation;

  factory CoreService() {
    return _instance ??= CoreService._create();
  }

  @visibleForTesting
  static Future<void> resetInstance() async {
    final instance = _instance;
    _instance = null;
    if (instance != null) {
      await instance.close();
    }
  }

  factory CoreService._create() {
    final address = system.isWindows ? windowsPipeName : unixSocketPath;
    final directLauncher = DirectCoreLauncher();

    final lifecycle = DesktopCoreLifecycle(
      transportFactory: () => IPCCoreTransport(address: address),
      launcherResolver: HelperLauncherResolver(
        hasHelper: system.hasHelperService,
        directLauncher: directLauncher,
        helperLauncher: HelperLauncher(helperClient),
        helperReady: () => helperClient.readiness(),
      ),
      verifyPeerPid: system.isWindows,
    );
    return CoreService._(
      lifecycle: lifecycle,
      rpcClient: CoreRpcClient(lifecycle.transport),
    );
  }

  @visibleForTesting
  factory CoreService.forTesting({
    required DesktopCoreLifecycleController lifecycle,
    required CoreRpcChannel rpcClient,
    bool installAsSingleton = false,
  }) {
    if (installAsSingleton && _instance != null) {
      throw StateError(
        'Await resetInstance before installing a test singleton',
      );
    }
    final service = CoreService._(lifecycle: lifecycle, rpcClient: rpcClient);
    if (installAsSingleton) {
      _instance = service;
    }
    return service;
  }

  CoreService._({
    required DesktopCoreLifecycleController lifecycle,
    required CoreRpcChannel rpcClient,
  }) : _lifecycle = lifecycle,
       _rpcClient = rpcClient {
    _crashSubscription = _lifecycle.crashEvents.listen((failure) {
      coreEventManager.sendEvent(
        CoreEvent(
          type: CoreEventType.crash,
          data: failure.cause?.toString() ?? 'core done',
        ),
      );
    });
  }

  @override
  Future<CoreLifecycleResult> start() => _lifecycle.start();

  @override
  Future<CoreLifecycleResult> restart() => _lifecycle.restart();

  @override
  Future<CoreLifecycleResult> stop() => _lifecycle.stop();

  @override
  Future<CoreLifecycleResult> close() {
    return _closeOperation ??= _close();
  }

  Future<CoreLifecycleResult> _close() async {
    _rpcClient.beginShutdown();
    try {
      return await _lifecycle.close();
    } finally {
      await _rpcClient.close();
      await _crashSubscription.cancel();
    }
  }

  @override
  Future<T?> invokeMethod<T>({
    required CoreMethod method,
    Object? arguments,
    Duration? timeout,
  }) {
    return _rpcClient.invoke<T>(
      method: method,
      arguments: arguments,
      timeout: timeout,
    );
  }
}

/// Desktop runs the concord (Rust) core. The Go [CoreService] path stays in
/// the tree, selectable with `--dart-define=FLCLASH_GO_CORE=true`, until the
/// Rust core has passed on devices.
const useConcordCore = !bool.fromEnvironment('FLCLASH_GO_CORE');

/// The desktop concord core: the same lifecycle, launchers and helper as the Go
/// core, with the Core proving its session token over the IPC transport.
CoreHandlerInterface createConcordDesktopCore() {
  final address = system.isWindows ? windowsPipeName : unixSocketPath;
  final lifecycle = DesktopCoreLifecycle(
    transportFactory: () => IPCCoreTransport(address: address),
    launcherResolver: HelperLauncherResolver(
      hasHelper: system.hasHelperService,
      directLauncher: DirectCoreLauncher(),
      helperLauncher: HelperLauncher(helperClient),
      helperReady: () => helperClient.readiness(),
    ),
    verifyPeerPid: system.isWindows,
    authenticateSession: true,
  );
  final handler = ConcordCoreHandler(
    client: CoreClient(SocketFrameChannel(lifecycle.transport)),
    lifecycle: ConcordLifecycle(
      start: lifecycle.start,
      restart: lifecycle.restart,
      stop: lifecycle.stop,
      close: lifecycle.close,
    ),
  );
  lifecycle.crashEvents.listen((failure) {
    coreEventManager.sendEvent(
      CoreEvent(
        type: CoreEventType.crash,
        data: failure.cause?.toString() ?? 'core done',
      ),
    );
  });
  return handler;
}

final CoreHandlerInterface? coreService = system.isDesktop
    ? (useConcordCore ? createConcordDesktopCore() : CoreService())
    : null;
