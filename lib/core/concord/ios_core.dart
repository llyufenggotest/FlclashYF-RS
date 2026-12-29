import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/plugins/service.dart';
import 'package:flutter/foundation.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_foundation/path_provider_foundation.dart';

import '../desktop/model.dart';
import '../interface.dart';
import '../method.dart';
import 'android_core.dart';
import 'concord_handler.dart';
import 'core_client.dart';
import 'dial_channel.dart';
import 'errors.dart' as concord;
import 'frame_channel.dart';

typedef TunnelEndpoint = ({String path, String token});

/// Where the packet tunnel's Core listens: NECoreBridge.m writes both files at
/// the root of the App Group.
Future<TunnelEndpoint?> readTunnelEndpoint() async {
  final package = (await PackageInfo.fromPlatform()).packageName;
  final group = await PathProviderFoundation().getContainerPath(
    appGroupIdentifier: 'group.$package',
  );
  if (group == null || group.isEmpty) return null;
  final token = File(p.join(group, 'concord.token'));
  if (!await token.exists()) return null;
  return (
    path: p.join(group, 'concord.sock'),
    token: (await token.readAsString()).trim(),
  );
}

/// The dialled connection to the tunnel's Core as a frame channel.
final class TunnelFrameChannel implements TargetedFrameChannel {
  final DialedCore _core;
  final _events = StreamController<ChannelEvent>.broadcast();
  bool _open = true;

  TunnelFrameChannel(this._core) {
    unawaited(_core.closed.then(_end));
  }

  void _end(Object? error) {
    if (!_open) return;
    _open = false;
    _events.add(ChannelDisconnected(1, error: error));
  }

  @override
  Stream<Uint8List> get frames => _core.frames;

  @override
  Stream<ChannelEvent> get events => _events.stream;

  @override
  int? get generation => _open ? 1 : null;

  @override
  Future<int> waitUntilConnected(Duration timeout) async {
    if (_open) return 1;
    throw const concord.CoreMethodException(
      code: 'core_unavailable',
      message: 'The tunnel Core is gone',
    );
  }

  @override
  void send(List<int> frame) {
    if (!_open) {
      throw const concord.CoreMethodException(
        code: 'core_unavailable',
        message: 'The tunnel Core is gone',
      );
    }
    _core.send(frame);
  }

  @override
  bool sendTo(List<int> frame, int generation) {
    if (!_open || generation != 1) return false;
    send(frame);
    return true;
  }

  @override
  Future<void> close() async {
    _end(null);
    _core.close();
    await _events.close();
  }
}

/// Opens a session with the tunnel's Core; null while it does not listen.
typedef TunnelDial = Future<FrameChannel?> Function();

Future<FrameChannel?> dialTunnel() async {
  final endpoint = await readTunnelEndpoint();
  if (endpoint == null) return null;
  return TunnelFrameChannel(
    await DialedCore.connect(endpoint.path, endpoint.token),
  );
}

/// FlClashYF on iOS: the App's Core parses profiles and serves the UI while
/// the VPN is off; while it is on, whatever describes live traffic comes from
/// the packet tunnel's Core, as the Go build's CoreMessageRouter had it.
class IosConcordCore extends CoreHandlerInterface {
  final ConcordCoreHandler app;
  final Service _service;
  final TunnelDial _dial;
  final Duration _retryDelay;

  ConcordCoreHandler? _tunnel;
  StreamSubscription<ChannelEvent>? _tunnelEvents;
  InitParams? _init;
  bool _appIdle = false;
  bool _closed = false;

  /// What the App's Core applied last, and what the tunnel replays.
  String? _appApplied;
  String? _tunnelApplied;
  SetupParams? _setup;

  bool _logs = false;
  bool _requests = false;
  bool _dns = false;

  /// Applies, starts and moves run one at a time: a move never cuts an apply.
  Future<void> _last = Future.value();

  IosConcordCore(
    this._service, {
    required this.app,
    TunnelDial dial = dialTunnel,
    Duration retryDelay = const Duration(milliseconds: 500),
  }) : _dial = dial,
       _retryDelay = retryDelay {
    _service.tunnelState.addListener(_onTunnelState);
  }

  factory IosConcordCore.platform(
    Service service, {
    required SharedState Function() sharedState,
    required SessionFramesFactory frames,
  }) => IosConcordCore(
    service,
    app: AndroidConcordCore(service, sharedState: sharedState, frames: frames),
  );

  bool get onTunnel => _tunnel != null;

  ConcordCoreHandler get _live => _tunnel ?? app;

  Future<T> _serial<T>(Future<T> Function() step) {
    final result = _last.then((_) => step());
    _last = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  void _log(String text) => commonPrint.log(text, logLevel: LogLevel.warning);

  // ------------------------------------------------------------------- moves

  void _onTunnelState() => unawaited(_serial(_follow));

  Future<void> _follow() async {
    if (_closed || _init == null) return;
    switch (_service.tunnelState.value) {
      case TunnelState.connected:
        if (_tunnel == null) await _join();
      case TunnelState.disconnected:
        if (_tunnel != null || _appIdle) await _leave();
      case TunnelState.pending:
        break;
    }
  }

  Future<void> _join({int attempts = 10}) async {
    for (var attempt = 1; !_closed; attempt++) {
      try {
        final channel = await _dial();
        if (channel != null) {
          await _attach(channel);
          return;
        }
      } catch (error) {
        if (attempt >= attempts) _log('The tunnel Core did not answer: $error');
      }
      if (attempt >= attempts ||
          _service.tunnelState.value == TunnelState.disconnected) {
        return;
      }
      await Future<void>.delayed(_retryDelay);
    }
  }

  Future<void> _attach(FrameChannel channel) async {
    final tunnel = ConcordCoreHandler(
      client: CoreClient(channel),
      lifecycle: const ConcordLifecycle(
        start: _noTransition,
        restart: _noTransition,
        stop: _noTransition,
        close: _noTransition,
      ),
    );
    try {
      await tunnel.client.ready();
    } catch (_) {
      await tunnel.close();
      rethrow;
    }
    tunnel.adopt(_init!.homeDir);
    _tunnel = tunnel;
    _tunnelEvents = channel.events.listen((event) {
      if (event is ChannelDisconnected) _onLost(tunnel);
    });
    // The App applied something else while the tunnel was starting.
    final setup = _setup;
    if (setup != null && _appApplied != _tunnelApplied) {
      final error = await tunnel.setupConfig(setup);
      if (error.isEmpty) {
        _tunnelApplied = _appApplied;
      } else {
        _log('The tunnel kept its profile: $error');
      }
    }
    await _moveNotifications(from: app, to: tunnel);
    await _idleApp();
  }

  static Future<CoreLifecycleResult> _noTransition() async =>
      const CoreLifecycleResult(
        revision: 0,
        outcome: CoreLifecycleOutcome.coalesced,
      );

  /// iOS ends the socket of a suspended app while the tunnel goes on.
  void _onLost(ConcordCoreHandler tunnel) {
    if (!identical(_tunnel, tunnel)) return;
    unawaited(
      _serial(() async {
        if (_closed || !identical(_tunnel, tunnel)) return;
        await _drop();
        if (_service.tunnelState.value == TunnelState.connected) {
          await _join();
        }
        if (_tunnel == null) await _leave();
      }),
    );
  }

  Future<void> _drop() async {
    final tunnel = _tunnel;
    _tunnel = null;
    await _tunnelEvents?.cancel();
    _tunnelEvents = null;
    await tunnel?.close();
  }

  Future<void> _leave() async {
    await _drop();
    if (_appIdle) await _wakeApp();
    await _moveNotifications(to: app);
  }

  /// In a home of its own first, so the empty profile is not what the tunnel
  /// replays next. The App then runs no checks of its own beside the tunnel's.
  Future<void> _idleApp() async {
    _appIdle = true;
    try {
      final idle = Directory(p.join(_init!.homeDir, 'idle'));
      await idle.create(recursive: true);
      await app.api.init(home: idle.path, sdkInt: _init!.version);
      await app.applyRaw({
        'fallback': {
          'reason': 'the tunnel runs the profile',
          'selection': <String, String>{},
          'options': {'testUrl': ''},
        },
      });
      await app.api.releaseMemory();
    } catch (error) {
      _log('The Core in the app keeps its profile: $error');
    }
  }

  /// Takes up what the tunnel saved: its last profile, settings and picks.
  Future<void> _wakeApp() async {
    try {
      await app.api.init(home: _init!.homeDir, sdkInt: _init!.version);
      _appIdle = false;
      await app.applyRaw({
        'replay': {'platform': <String, Object?>{}},
      });
    } catch (error) {
      _log('The Core in the app did not take the profile back: $error');
    }
  }

  Future<void> _moveNotifications({
    ConcordCoreHandler? from,
    required ConcordCoreHandler to,
  }) async {
    if (from != null) {
      await from.stopLogNotify();
      await from.stopRequestNotify();
      await from.stopDnsNotify();
    }
    if (_logs) await to.startLogNotify();
    if (_requests) await to.startRequestNotify();
    if (_dns) await to.startDnsNotify();
  }

  // --------------------------------------------------------------- lifecycle

  @override
  Future<CoreLifecycleResult> start() => app.start();

  @override
  Future<CoreLifecycleResult> restart() => _serial(() async {
    await _drop();
    _appIdle = false;
    _init = null;
    return app.restart();
  });

  @override
  Future<CoreLifecycleResult> stop() => _serial(() async {
    await _drop();
    _appIdle = false;
    _init = null;
    return app.stop();
  });

  @override
  Future<CoreLifecycleResult> close() async {
    _closed = true;
    _service.tunnelState.removeListener(_onTunnelState);
    await _last;
    await _drop();
    return app.close();
  }

  /// Joins a tunnel that already runs before the UI asks for its state.
  @override
  Future<bool> init(InitParams params) => _serial(() async {
    final done = await app.init(params);
    _init = params;
    if (await _service.getRunTime() != null) {
      await _join(attempts: 3);
    }
    return done;
  });

  @override
  Future<bool> get isInit => app.isInit;

  /// After an apply in flight, so the tunnel replays that one.
  @override
  Future<bool?> startListener() => _serial(() async {
    _tunnelApplied = _appApplied;
    return app.startListener();
  });

  @override
  Future<bool?> stopListener() => app.stopListener();

  @override
  Future<String> setupConfig(SetupParams setupParams) => _serial(() async {
    final applied = await _fingerprint(setupParams);
    final tunnel = _tunnel;
    final error = await (tunnel ?? app).setupConfig(setupParams);
    if (error.isEmpty) {
      _setup = setupParams;
      _appApplied = applied;
      if (tunnel != null) _tunnelApplied = applied;
    }
    return error;
  });

  Future<String> _fingerprint(SetupParams params) async {
    final file = File(p.join(_init?.homeDir ?? '', 'config.yaml'));
    final profile = await file.exists()
        ? sha256.convert(await file.readAsBytes()).toString()
        : '';
    final picks = params.selectedMap.entries.map((e) => '${e.key}=${e.value}');
    return '$profile|${params.testUrl}|${(picks.toList()..sort()).join('|')}';
  }

  @override
  Future<String> updateConfig(UpdateParams updateParams) =>
      _serial(() => _live.updateConfig(updateParams));

  @override
  Future<T?> invokeMethod<T>({
    required CoreMethod method,
    Object? arguments,
    Duration? timeout,
  }) => app.invokeMethod<T>(
    method: method,
    arguments: arguments,
    timeout: timeout,
  );

  // ---------------------------------- profiles and files: the App's memory

  @override
  Future<String> validateConfig(String data) => app.validateConfig(data);

  @override
  Future<String> decryptAgeConfig(String data, String ageSecretKey) =>
      app.decryptAgeConfig(data, ageSecretKey);

  @override
  Future<List<Map<String, dynamic>>> convertUriSubscription(String data) =>
      app.convertUriSubscription(data);

  @override
  Future<Map<String, dynamic>> getProfileConfig(int profileId) =>
      app.getProfileConfig(profileId);

  @override
  Future<Map<String, String>> generateAgeKeyPair() => app.generateAgeKeyPair();

  @override
  Future<String> convertAgeSecretKeyToPublicKey(String secretKey) =>
      app.convertAgeSecretKeyToPublicKey(secretKey);

  @override
  Future<String> clearEffect(int profileId) => app.clearEffect(profileId);

  @override
  Future<String> deleteManagedPath(DeleteManagedPathParams params) =>
      app.deleteManagedPath(params);

  @override
  Future<String> getCoreVersion() => app.getCoreVersion();

  // ------------------------------------------------- what the live Core runs

  @override
  Future<bool> forceGc() => _live.forceGc();

  @override
  Future<bool> crash() => _live.crash();

  @override
  Future<Delay?> asyncTestDelay(String url, String proxyName) =>
      _live.asyncTestDelay(url, proxyName);

  @override
  Future<ProxiesData> getProxies() => _live.getProxies();

  @override
  Future<String> changeProxy(
    ChangeProxyParams changeProxyParams, {
    bool closeConnections = false,
  }) =>
      _live.changeProxy(changeProxyParams, closeConnections: closeConnections);

  @override
  Future<List<ExternalProvider>> getExternalProviders() =>
      _live.getExternalProviders();

  @override
  Future<ExternalProvider?> getExternalProvider(String externalProviderName) =>
      _live.getExternalProvider(externalProviderName);

  @override
  Future<List<OverlayNetworkStatus>> getOverlayNetworkStatus(
    GetOverlayNetworkStatusParams params,
  ) => _live.getOverlayNetworkStatus(params);

  @override
  Future<OverlayNetworkStatus> activateOverlayNetwork(
    String name,
    OverlayNetworkKind kind,
  ) => _live.activateOverlayNetwork(name, kind);

  @override
  Future<TailscalePingResult> pingTailscaleNode(String name, String ip) =>
      _live.pingTailscaleNode(name, ip);

  @override
  Future<bool> logoutTailscale(String name) => _live.logoutTailscale(name);

  @override
  Future<String> updateGeoData(String type) => _live.updateGeoData(type);

  @override
  Future<String> sideLoadExternalProvider({
    required String providerName,
    required String data,
  }) => _live.sideLoadExternalProvider(providerName: providerName, data: data);

  @override
  Future<String> updateExternalProvider(String providerName) =>
      _live.updateExternalProvider(providerName);

  @override
  Future<Traffic> getTraffic(bool onlyStatisticsProxy) =>
      _live.getTraffic(onlyStatisticsProxy);

  @override
  Future<Traffic> getTotalTraffic(bool onlyStatisticsProxy) =>
      _live.getTotalTraffic(onlyStatisticsProxy);

  @override
  Future<List<NodeTraffic>> getNodeTraffic() => _live.getNodeTraffic();

  @override
  Future<CoreMemoryInfo> getMemory() => _live.getMemory();

  @override
  Future<int> getGoroutineCount() => _live.getGoroutineCount();

  @override
  Future<void> resetTraffic() => _live.resetTraffic();

  @override
  Future<List<Log>> startLogNotify() {
    _logs = true;
    return _live.startLogNotify();
  }

  @override
  Future<void> stopLogNotify() {
    _logs = false;
    return _live.stopLogNotify();
  }

  @override
  Future<List<TrackerInfo>> startRequestNotify() {
    _requests = true;
    return _live.startRequestNotify();
  }

  @override
  Future<void> stopRequestNotify() {
    _requests = false;
    return _live.stopRequestNotify();
  }

  @override
  Future<List<DnsQuery>> startDnsNotify() {
    _dns = true;
    return _live.startDnsNotify();
  }

  @override
  Future<void> stopDnsNotify() {
    _dns = false;
    return _live.stopDnsNotify();
  }

  @override
  Future<DnsQuery> queryDns(String domain, String type) =>
      _live.queryDns(domain, type);

  @override
  Future<bool> clearDnsCache() => _live.clearDnsCache();

  @override
  Future<RuleQuery> queryRule(RuleQueryParams params) =>
      _live.queryRule(params);

  @override
  Future<List<TrackerInfo>> getConnections() => _live.getConnections();

  @override
  Future<int> getConnectionsCount() => _live.getConnectionsCount();

  @override
  Future<bool> closeConnection(String id) => _live.closeConnection(id);

  @override
  Future<List<CoreRule>> getRules() => _live.getRules();

  @override
  Future<bool> setRuleDisabled(SetRuleDisabledParams params) =>
      _live.setRuleDisabled(params);

  @override
  Future<bool> closeConnections() => _live.closeConnections();

  @override
  Future<bool> resetConnections() => _live.resetConnections();

  @visibleForTesting
  Future<void> get settled => _last;
}
