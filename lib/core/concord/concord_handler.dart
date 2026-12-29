import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:path/path.dart' as p;

import '../desktop/model.dart';
import '../event.dart';
import '../interface.dart';
import '../method.dart';
import 'core_api.dart';
import 'core_client.dart';
import 'dto.dart';
import 'errors.dart' as concord;
import 'rpc_core_api.dart';

/// What a platform does to bring its Core up and down; the handler only talks
/// to a Core that is up.
final class ConcordLifecycle {
  final Future<CoreLifecycleResult> Function() start;
  final Future<CoreLifecycleResult> Function() restart;
  final Future<CoreLifecycleResult> Function() stop;
  final Future<CoreLifecycleResult> Function() close;

  const ConcordLifecycle({
    required this.start,
    required this.restart,
    required this.stop,
    required this.close,
  });
}

/// The FlClashYF [CoreInterface] over the concord JSON-RPC API.
///
/// The UI, models and providers keep calling the methods they always called;
/// each one is answered here from concord methods, shaped the way the Go core
/// answered it. Pushes the Go core made (logs, requests, DNS, delays, provider
/// and geo updates) come from concord watches and reach [coreEventManager] as
/// the same [CoreEvent]s.
///
/// Calls FlClashYF needs that concord does not have go to `yf.*` methods of the
/// concord-yf core (see evidence/api-map.md).
class ConcordCoreHandler extends CoreHandlerInterface {
  final CoreClient client;
  final CoreApi api;
  final ConcordLifecycle _lifecycle;

  String? _home;
  bool _initialized = false;
  LogLevel _logLevel = LogLevel.info;

  final Map<bool, _TrafficTap> _traffic = {};
  final Map<String, NodeTraffic> _nodeTraffic = {};
  Map<String, String> _nodeProviders = const {};
  final Map<int, bool> _ruleDisabled = {};

  StreamSubscription<List<CoreEventDto>>? _events;
  StreamSubscription<List<LogEntry>>? _logs;
  StreamSubscription<ConnectionUpdate>? _requests;
  StreamSubscription<({List<DnsEntry> entries, int dropped})>? _dns;
  int _tempSeq = 0;

  ConcordCoreHandler({
    required this.client,
    required ConcordLifecycle lifecycle,
    CoreApi? api,
  }) : api = api ?? RpcCoreApi(client),
       _lifecycle = lifecycle;

  // ---------------------------------------------------------------- plumbing

  /// Concord's errors as the app's: the UI keys on the app's codes, and treats
  /// a Core it cannot reach as transient.
  Future<T> _guard<T>(Future<T> Function() call) async {
    try {
      return await call();
    } on concord.CoreMethodException catch (error) {
      throw CoreMethodException(
        code: switch (error.code) {
          'core_unavailable' || 'session_superseded' => 'transport_disconnected',
          final code => code,
        },
        message: error.rejection,
        details: error.details,
      );
    }
  }

  Future<T> _call<T>(
    String method,
    T Function(Object? result) decode, {
    Object? params,
    Duration? timeout,
  }) => _guard(
    () => client.call<T>(
      method,
      params: params,
      decode: decode,
      timeout: timeout,
    ),
  );

  /// The Go core answered many calls with an error string, empty for success.
  Future<String> _message(Future<void> Function() call) async {
    try {
      await _guard(call);
      return '';
    } on CoreMethodException catch (error) {
      return error.message.isEmpty ? error.code : error.message;
    }
  }

  static JsonMap _map(Object? value) => Map<String, Object?>.from(value as Map);

  String get _homeDir {
    final home = _home;
    if (home == null) {
      throw const CoreMethodException(
        code: 'not_initialized',
        message: 'not initialized',
      );
    }
    return home;
  }

  /// Text the Go core took inline goes to a file in the Core's home, which is
  /// how concord reads profiles; it is removed as soon as the call returns.
  Future<T> _withTempProfile<T>(
    String text,
    Future<T> Function(String path) call,
  ) async {
    final name = '.yf-inline-${pid}_${++_tempSeq}.yaml';
    final file = File(p.join(_homeDir, name));
    await file.writeAsString(text, flush: true);
    try {
      // Absolute: a core that is not elevated opens these paths as given,
      // relative to its working directory rather than its home.
      return await call(file.path);
    } finally {
      try {
        await file.delete();
      } catch (_) {}
    }
  }

  static Future<bool> _isBlank(String path) async {
    final file = File(path);
    if (!await file.exists()) return true;
    return (await file.readAsString()).trim().isEmpty;
  }

  void _emit(List<CoreEvent> events) {
    if (events.isNotEmpty) {
      coreEventManager.sendEvents(events);
    }
  }

  @override
  Future<T?> invokeMethod<T>({
    required CoreMethod method,
    Object? arguments,
    Duration? timeout,
  }) {
    throw CoreMethodException(
      code: 'unsupported',
      message: 'The concord core has no legacy method ${method.name}',
    );
  }

  // --------------------------------------------------------------- lifecycle

  @override
  Future<CoreLifecycleResult> start() => _lifecycle.start();

  @override
  Future<CoreLifecycleResult> restart() {
    _resetSession();
    return _lifecycle.restart();
  }

  @override
  Future<CoreLifecycleResult> stop() {
    _resetSession();
    return _lifecycle.stop();
  }

  @override
  Future<CoreLifecycleResult> close() async {
    _resetSession();
    try {
      return await _lifecycle.close();
    } finally {
      await client.close();
    }
  }

  void _resetSession() {
    _initialized = false;
    unawaited(_events?.cancel());
    _events = null;
    for (final tap in _traffic.values) {
      tap.close();
    }
    _traffic.clear();
  }

  @override
  Future<bool> init(InitParams params) async {
    await _guard(() => api.init(home: params.homeDir, sdkInt: params.version));
    _home = params.homeDir;
    _initialized = true;
    return true;
  }

  /// Takes over a Core another process initialized in [home].
  void adopt(String home) {
    _home = home;
    _initialized = true;
    _ensureEvents();
  }

  /// `config.apply` from a source the app's own setup does not build.
  Future<void> applyRaw(Map<String, Object?> source) async {
    await _call<void>('config.apply', (_) {}, params: {'source': source});
    _ensureEvents();
  }

  @override
  Future<bool> get isInit async => _initialized && client.session != null;

  @override
  Future<bool> forceGc() async {
    await _guard(api.releaseMemory);
    return true;
  }

  @override
  Future<bool?> startListener() async {
    await _guard(api.startEngine);
    return true;
  }

  @override
  Future<bool?> stopListener() async {
    await _guard(api.stopEngine);
    return true;
  }

  @override
  Future<bool> crash() async {
    await _guard(api.debugCrash);
    return true;
  }

  @override
  Future<String> getCoreVersion() async {
    final hello = client.session ?? await _guard(() => client.ready());
    return hello?.version ?? '';
  }

  // ------------------------------------------------------------------ config

  @override
  Future<String> setupConfig(SetupParams setupParams) async {
    // The app writes the profile it built to config.yaml in the home, which is
    // where the Go core read it from too.
    final path = p.join(_homeDir, 'config.yaml');
    final setup = {
      'selection': setupParams.selectedMap,
      'options': {'testUrl': setupParams.testUrl},
    };
    // With no profile selected the app writes an empty config.yaml. The Go
    // core parsed that as the built-in default and answered success; concord
    // rejects an empty profile ("the profile is empty"), so ask for its
    // built-in default directly.
    final source = await _isBlank(path)
        ? {
            'fallback': {'reason': 'no profile is selected', ...setup},
          }
        : {
            'whole': {'path': path, ...setup},
          };
    final error = await _message(() async {
      final result = await _call(
        'config.apply',
        (r) => ConfigApplyResult.fromJson(_map(r)),
        params: {'source': source},
      );
      for (final warning in result.warnings) {
        final where = [
          warning.path,
          ?warning.key,
        ].where((part) => part.isNotEmpty).join(' ');
        commonPrint.log(
          'Core config warning: ${warning.message}'
          '${where.isEmpty ? '' : ' ($where)'}',
          logLevel: LogLevel.warning,
        );
      }
    });
    if (error.isEmpty) {
      _ensureEvents();
    }
    return error;
  }

  @override
  Future<String> updateConfig(UpdateParams updateParams) async {
    _logLevel = updateParams.logLevel;
    final tun = updateParams.tun;
    return _message(
      () => _call<void>(
        'config.patch',
        (_) {},
        params: {
          'tun': {
            'enable': tun.enable,
            'device': tun.device,
            'autoRoute': tun.autoRoute,
          },
          'allowLan': updateParams.allowLan,
          'mixedPort': updateParams.mixedPort,
          'findProcessMode': updateParams.findProcessMode.name,
          'mode': updateParams.mode.name,
          'logLevel': updateParams.logLevel.name,
          'ipv6': updateParams.ipv6,
          'tcpConcurrent': updateParams.tcpConcurrent,
          'externalController': updateParams.externalController,
          'secret': updateParams.secret,
          'unifiedDelay': updateParams.unifiedDelay,
          'authentication': updateParams.authentication,
          'geoAutoUpdate': updateParams.geoAutoUpdate,
          'geoUpdateInterval': updateParams.geoUpdateInterval,
        },
      ),
    );
  }

  @override
  Future<String> validateConfig(String data) async {
    try {
      return await _withTempProfile(data, (path) async {
        final issues = await _call(
          'config.validate',
          (r) => [
            for (final issue in _map(r)['issues'] as List)
              _map(issue)['message'] as String,
          ],
          params: {
            'profile': {'path': path},
          },
        );
        return issues.join('\n');
      });
    } on CoreMethodException catch (error) {
      return error.message;
    }
  }

  @override
  Future<String> decryptAgeConfig(String data, String ageSecretKey) async {
    try {
      return await _withTempProfile(data, (path) async {
        return _call(
          'config.decrypt',
          (r) => _map(r)['text'] as String? ?? '',
          params: {
            'profile': {'path': path},
            'key': ageSecretKey,
          },
        );
      });
    } on CoreMethodException {
      // As the Go core: a key that does not open the profile answers nothing.
      return '';
    }
  }

  @override
  Future<Map<String, dynamic>> getProfileConfig(int profileId) async {
    if (profileId <= 0) {
      throw CoreMethodException(
        code: 'invalid_argument',
        message: 'invalid profile id: $profileId',
      );
    }
    final config = await _call(
      'profile.inspect',
      (r) => _map(r)['config'],
      params: {
        'profile': {'path': p.join(_homeDir, 'profiles', '$profileId.yaml')},
        // The app rebuilds config.yaml from this answer, nodes and groups included.
        'full': true,
      },
    );
    if (config is! Map) {
      throw const CoreMethodException(
        code: 'empty_result',
        message: 'Core returned an empty config result',
      );
    }
    return Map<String, dynamic>.from(config);
  }

  @override
  Future<List<Map<String, dynamic>>> convertUriSubscription(String data) async {
    if (data.length > 8 << 20) {
      throw const CoreMethodException(
        code: 'invalid_argument',
        message: 'URI subscription exceeds 8 MiB',
      );
    }
    final lines = _subscriptionLines(data);
    final decoded = await _guard(() => api.decodeLinks(lines));
    final proxies = [
      for (final line in decoded)
        for (final proxy in line) Map<String, dynamic>.from(proxy),
    ];
    if (proxies.isEmpty) {
      throw const CoreMethodException(
        code: 'invalid_response',
        message: 'no supported proxy links found',
      );
    }
    if (proxies.length > 4096) {
      throw const CoreMethodException(
        code: 'invalid_response',
        message: 'URI subscription exceeds 4096 proxies',
      );
    }
    return proxies;
  }

  /// A subscription is links one per line, or the same base64 encoded.
  static List<String> _subscriptionLines(String data) {
    var text = data.trim();
    if (!text.contains('://')) {
      final compact = text.replaceAll(RegExp(r'\s'), '');
      for (final codec in [base64, base64Url]) {
        try {
          text = utf8.decode(codec.decode(base64.normalize(compact)));
          break;
        } catch (_) {}
      }
    }
    return [
      for (final line in const LineSplitter().convert(text))
        if (line.trim().isNotEmpty) line.trim(),
    ];
  }

  @override
  Future<Map<String, String>> generateAgeKeyPair() async {
    final pair = await _call('yf.ageKeygen', _map);
    return {
      'secret-key': pair['secretKey'] as String? ?? '',
      'public-key': pair['publicKey'] as String? ?? '',
    };
  }

  @override
  Future<String> convertAgeSecretKeyToPublicKey(String secretKey) {
    return _call(
      'yf.agePublicKey',
      (r) => _map(r)['publicKey'] as String,
      params: {'secretKey': secretKey},
    );
  }

  /// Host-owned: concord no longer deletes profile side files (548cf72).
  @override
  Future<String> clearEffect(int profileId) async {
    if (profileId <= 0) {
      return 'invalid profile id';
    }
    return deleteManagedPath(
      DeleteManagedPathParams(
        scope: ManagedPathScope.providers,
        relativePath: '$profileId',
      ),
    );
  }

  @override
  Future<String> deleteManagedPath(DeleteManagedPathParams params) async {
    final home = _home;
    if (home == null) {
      return 'not initialized';
    }
    final relative = params.relativePath;
    final clean = p.normalize(relative);
    if (relative.isEmpty ||
        clean == '.' ||
        p.isAbsolute(clean) ||
        p.split(clean).contains('..')) {
      return 'invalid managed relative path: $relative';
    }
    final root = switch (params.scope) {
      ManagedPathScope.profiles => p.join(home, 'profiles'),
      ManagedPathScope.providers => p.join(home, 'profiles', 'providers'),
      ManagedPathScope.scripts => p.join(home, 'scripts'),
    };
    final target = p.join(root, clean);
    if (!p.isWithin(root, target)) {
      return 'invalid managed relative path: $relative';
    }
    try {
      final type = await FileSystemEntity.type(target, followLinks: false);
      if (type == FileSystemEntityType.notFound) {
        return '';
      }
      await (type == FileSystemEntityType.directory
              ? Directory(target)
              : File(target))
          .delete(recursive: true);
      return '';
    } catch (error) {
      return '$error';
    }
  }

  // ----------------------------------------------------------------- proxies

  @override
  Future<ProxiesData> getProxies() async {
    final groups = await _call(
      'proxy.groups',
      (r) => ProxyGroupsDto.fromJson(_map(r)),
    );
    final states = await _call(
      'proxy.states',
      (r) => {
        for (final state in _map(r)['proxies'] as List)
          _map(state)['name'] as String: _map(state),
      },
    );
    _nodeProviders = {
      for (final node in groups.nodes) node.name: ?node.provider,
    };
    final proxies = <String, dynamic>{};
    for (final node in groups.nodes) {
      proxies[node.name] = {
        'name': node.name,
        'type': node.type,
        'udp': states[node.name]?['udp'] ?? false,
        'provider-name': node.provider ?? '',
      };
    }
    final groupNames = <String>[];
    for (final group in groups.groups) {
      groupNames.add(group.name);
      proxies[group.name] = {
        'name': group.name,
        'type': _groupType(group.type),
        'now': ?group.now,
        'all': group.all ?? const <String>[],
        'hidden': group.hidden,
        'testUrl': group.testUrl,
        'icon': group.icon,
        'udp': states[group.name]?['udp'] ?? false,
      };
    }
    final order = [
      for (final name in groups.order)
        if (proxies.containsKey(name)) name,
    ];
    return ProxiesData(
      proxies: proxies,
      all: order.isEmpty ? groupNames : order,
    );
  }

  /// The app knows mihomo's group kinds; concord's smart group picks a member
  /// by itself as url-test does.
  static String _groupType(String type) => switch (type) {
    'Smart' => 'URLTest',
    final type => type,
  };

  @override
  Future<String> changeProxy(
    ChangeProxyParams changeProxyParams, {
    bool closeConnections = false,
  }) {
    return _message(() async {
      await api.selectProxy(
        changeProxyParams.groupName,
        changeProxyParams.proxyName,
      );
      if (closeConnections) {
        final group = changeProxyParams.groupName;
        final snapshot = await client.snapshot(
          'connection.watch',
          params: {'counters': false},
          decode: (r) => ConnectionSnapshot.fromJson(_map(r)),
        );
        final ids = [
          for (final connection in snapshot.connections)
            if (connection.chains.contains(group)) connection.id,
        ];
        if (ids.isNotEmpty) {
          await api.closeConnections(ids: ids);
        }
      }
    });
  }

  @override
  Future<Delay?> asyncTestDelay(String url, String proxyName) async {
    final result = await _guard(
      () => client.call(
        'delay.test',
        params: {
          'proxy': proxyName,
          if (url.isNotEmpty) 'url': url,
          'timeout': delayTestTimeoutDuration.inMilliseconds,
        },
        decode: (r) => DelayResult.fromJson(_map(r)),
        timeout: delayTestGuardDuration,
      ),
    );
    return Delay(
      name: result.name,
      url: result.url,
      // The Go core reported every failure as -1.
      value: result.value < 0 ? -1 : result.value,
    );
  }

  // --------------------------------------------------------------- providers

  @override
  Future<List<ExternalProvider>> getExternalProviders() async {
    final providers = await _guard(api.providers);
    return providers.map(_provider).toList();
  }

  @override
  Future<ExternalProvider?> getExternalProvider(
    String externalProviderName,
  ) async {
    final provider = await _guard(() => api.provider(externalProviderName));
    return provider == null ? null : _provider(provider);
  }

  static ExternalProvider _provider(ProviderInfo info) => ExternalProvider(
    name: info.name,
    type: switch (info.type) {
      ProviderKindDto.proxy => 'Proxy',
      ProviderKindDto.rule => 'Rule',
    },
    path: info.path,
    count: info.count,
    vehicleType: info.vehicleType,
    updateAt: DateTime.fromMillisecondsSinceEpoch(info.updatedAt ?? 0),
    subscriptionInfo: switch (info.subscriptionInfo) {
      final info? => SubscriptionInfo(
        upload: info.upload,
        download: info.download,
        total: info.total,
        expire: info.expire,
      ),
      null => null,
    },
  );

  @override
  Future<String> updateExternalProvider(String providerName) =>
      _message(() => api.updateProvider(providerName));

  @override
  Future<String> sideLoadExternalProvider({
    required String providerName,
    required String data,
  }) => _message(() => api.sideLoadProvider(providerName, data));

  @override
  Future<String> updateGeoData(String type) =>
      _message(() => api.updateGeo(type));

  // ----------------------------------------------------------------- overlay

  @override
  Future<List<OverlayNetworkStatus>> getOverlayNetworkStatus(
    GetOverlayNetworkStatusParams params,
  ) async {
    final statuses = <OverlayNetworkStatus>[];
    for (final target in params.targets) {
      statuses.add(switch (target.kind) {
        OverlayNetworkKind.tailscale => _tailnet(
          target.name,
          await _guard(api.tailnetStatus),
          details: target.level == OverlayNetworkDetailLevel.details,
        ),
        _ => OverlayNetworkStatus.fromJson(
          await _call('yf.overlay.status', _map, params: target.toJson()),
        ),
      });
    }
    return statuses;
  }

  @override
  Future<OverlayNetworkStatus> activateOverlayNetwork(
    String name,
    OverlayNetworkKind kind,
  ) async {
    if (kind == OverlayNetworkKind.tailscale) {
      await _guard(api.loginTailnet);
      return _tailnet(name, await _guard(api.tailnetStatus), details: false);
    }
    return OverlayNetworkStatus.fromJson(
      await _call(
        'yf.overlay.activate',
        _map,
        params: {'name': name, 'kind': kind.name},
      ),
    );
  }

  /// Concord runs one tailnet; every Tailscale entry of a profile sees it.
  static OverlayNetworkStatus _tailnet(
    String name,
    MeshStatus status, {
    required bool details,
  }) {
    String time(int ms) => ms <= 0
        ? ''
        : DateTime.fromMillisecondsSinceEpoch(ms).toUtc().toIso8601String();
    JsonMap node(MeshPeer peer, {required bool self}) => {
      'id': peer.id,
      'hostname': peer.name,
      'dns-name': peer.dnsName,
      'os': peer.os,
      'ips': peer.addrs,
      'primary-routes': peer.routes,
      'rx-bytes': peer.rx,
      'tx-bytes': peer.tx,
      'online': peer.online,
      'self': self,
      'exit-node': peer.id == status.exitNode,
      'exit-node-option': peer.exitOption,
      'last-seen': time(peer.lastSeen),
      'key-expiry': time(peer.keyExpiry),
    };
    return OverlayNetworkStatus.fromJson({
      'name': name,
      'kind': 'tailscale',
      'state': switch (status.state) {
        MeshState.running => 'connected',
        MeshState.needsLogin => 'needs-login',
        MeshState.needsApproval => 'needs-approval',
        MeshState.starting => 'starting',
        MeshState.stopped => 'stopped',
        MeshState.failed => 'error',
      },
      'raw-state': status.state.name,
      'network-name': status.name,
      'auth-url': status.loginUrl,
      'error': [
        status.error,
        status.loginError,
      ].where((e) => e.isNotEmpty).join('; '),
      if (details)
        'details': {
          'nodes': [
            if (status.own case final own?) node(own, self: true),
            for (final peer in status.peers) node(peer, self: false),
          ],
        },
    });
  }

  @override
  Future<TailscalePingResult> pingTailscaleNode(String name, String ip) async {
    final result = await _guard(
      () => api.pingPeer(ip, timeout: const Duration(seconds: 5)),
    );
    return TailscalePingResult(latencyMs: result.latency.inMilliseconds);
  }

  @override
  Future<bool> logoutTailscale(String name) async {
    await _guard(api.logoutTailnet);
    return true;
  }

  // ----------------------------------------------------------------- traffic

  _TrafficTap _tap(bool onlyProxy) => _traffic.putIfAbsent(
    onlyProxy,
    () => _TrafficTap(api.watchTraffic(intervalMs: 1000, onlyProxy: onlyProxy)),
  );

  Future<TrafficSample?> _sample(bool onlyProxy) async {
    final tap = _tap(onlyProxy);
    final sample = await tap.latest();
    if (tap.failed) {
      _traffic.remove(onlyProxy)?.close();
    }
    return sample;
  }

  @override
  Future<Traffic> getTraffic(bool onlyStatisticsProxy) async {
    final sample = await _sample(onlyStatisticsProxy);
    return sample == null
        ? const Traffic()
        : Traffic(up: sample.up, down: sample.down);
  }

  @override
  Future<Traffic> getTotalTraffic(bool onlyStatisticsProxy) async {
    final sample = await _sample(onlyStatisticsProxy);
    return sample == null
        ? const Traffic()
        : Traffic(up: sample.totalUp, down: sample.totalDown);
  }

  /// Per node totals since the last reset, from the Core's usage batches.
  @override
  Future<List<NodeTraffic>> getNodeTraffic() async {
    final batch = await _guard(api.takeUsage);
    for (final entry in batch.entries) {
      if (entry.node.isEmpty) continue;
      final previous = _nodeTraffic[entry.node];
      _nodeTraffic[entry.node] = NodeTraffic(
        name: entry.node,
        provider: _nodeProviders[entry.node] ?? previous?.provider ?? '',
        up: (previous?.up ?? 0) + entry.up,
        down: (previous?.down ?? 0) + entry.down,
      );
    }
    if (batch.entries.isNotEmpty) {
      await _guard(() => api.ackUsage(batch.id));
    }
    return _nodeTraffic.values.toList();
  }

  @override
  Future<void> resetTraffic() async {
    _nodeTraffic.clear();
    await _guard(api.resetTraffic);
  }

  @override
  Future<CoreMemoryInfo> getMemory() async {
    final stats = await _guard(api.stats);
    return CoreMemoryInfo(
      sys: stats.rss,
      footprint: stats.physicalFootprintBytes ?? stats.rss,
    );
  }

  /// No goroutines in a Rust core: the runtime's live tasks stand in.
  @override
  Future<int> getGoroutineCount() async {
    final stats = await _guard(api.stats);
    return stats.runtime?.aliveTasks ?? 0;
  }

  // ------------------------------------------------------------- connections

  @override
  Future<List<TrackerInfo>> getConnections() async {
    final snapshot = await _guard(
      () => client.snapshot(
        'connection.watch',
        decode: (r) => ConnectionSnapshot.fromJson(_map(r)),
      ),
    );
    return snapshot.connections.map(trackerInfo).toList();
  }

  @override
  Future<int> getConnectionsCount() async {
    final stats = await _guard(api.stats);
    return stats.connections?.open ?? 0;
  }

  @override
  Future<bool> closeConnection(String id) async {
    final parsed = int.tryParse(id);
    if (parsed == null) return false;
    await _guard(() => api.closeConnections(ids: [parsed]));
    return true;
  }

  @override
  Future<bool> closeConnections() async {
    await _guard(() => api.closeConnections());
    return true;
  }

  @override
  Future<bool> resetConnections() async {
    await _guard(api.resetNetwork);
    return true;
  }

  static TrackerInfo trackerInfo(ConnectionInfo c) => TrackerInfo(
    id: '${c.id}',
    upload: c.upload,
    download: c.download,
    start: DateTime.fromMillisecondsSinceEpoch(c.start),
    metadata: Metadata(
      uid: c.uid ?? 0,
      network: c.network,
      sourceIP: c.sourceIp,
      sourcePort: '${c.sourcePort}',
      destinationIP: c.destinationIp ?? '',
      destinationPort: '${c.destinationPort}',
      host: c.host ?? c.sniffHost ?? '',
      dnsMode: DnsMode.values.where((m) => m.value == c.dnsMode).firstOrNull,
      process: c.process ?? '',
      processPath: c.processPath ?? '',
      remoteDestination: c.remoteDestination ?? '',
      sourceGeoIP: c.sourceGeoIp ?? const [],
      destinationGeoIP: c.destinationGeoIp ?? const [],
      sourceIPASN: c.sourceAsn ?? '',
      destinationIPASN: c.destinationAsn ?? '',
      specialRules: c.specialRules ?? '',
      specialProxy: c.specialProxy ?? '',
    ),
    chains: c.chains,
    rule: c.rule,
    rulePayload: c.rulePayload,
  );

  // ------------------------------------------------------------------- rules

  @override
  Future<List<CoreRule>> getRules() async {
    final rules = await _call(
      'rule.list',
      (r) => [for (final rule in _map(r)['rules'] as List) _map(rule)],
    );
    return [
      for (final (index, rule) in rules.indexed)
        CoreRule(
          index: index,
          type: rule['type'] as String,
          payload: rule['payload'] as String,
          proxy: rule['target'] as String,
          disabled: _ruleDisabled[index] ?? false,
        ),
    ];
  }

  @override
  Future<bool> setRuleDisabled(SetRuleDisabledParams params) async {
    final done = await _call(
      'yf.rule.setDisabled',
      (r) => _map(r)['ok'] as bool? ?? true,
      params: params.toJson(),
    );
    if (done) {
      _ruleDisabled[params.index] = params.disabled;
    }
    return done;
  }

  @override
  Future<RuleQuery> queryRule(RuleQueryParams params) async {
    return RuleQuery.fromJson(
      await _call('yf.rule.match', _map, params: params.toJson()),
    );
  }

  // --------------------------------------------------------------------- dns

  @override
  Future<DnsQuery> queryDns(String domain, String type) async {
    final started = DateTime.now();
    final result = await _call(
      'dns.query',
      _map,
      params: {'name': domain, 'qtype': type},
    );
    return DnsQuery(
      domain: domain,
      type: type,
      initiator: DnsQueryInitiator.manual,
      answers: [
        for (final record in result['answers'] as List? ?? const [])
          _map(record)['data'] as String,
      ],
      rcode: _rcode(result['rcode'] as int? ?? 0),
      delay: DateTime.now().difference(started).inMilliseconds,
      time: started,
    );
  }

  static String _rcode(int code) => switch (code) {
    0 => 'NOERROR',
    1 => 'FORMERR',
    2 => 'SERVFAIL',
    3 => 'NXDOMAIN',
    4 => 'NOTIMP',
    5 => 'REFUSED',
    _ => 'RCODE$code',
  };

  @override
  Future<bool> clearDnsCache() async {
    await _guard(api.clearDnsCache);
    return true;
  }

  static DnsQuery dnsQuery(DnsEntry e) => DnsQuery(
    domain: e.domain,
    type: e.type,
    initiator: DnsQueryInitiator.values.asNameMap()[e.initiator],
    upstream: e.upstream,
    cached: e.cached,
    answers: e.answers,
    rcode: e.rcode,
    error: e.error,
    delay: e.delay,
    time: DateTime.fromMillisecondsSinceEpoch(e.time),
  );

  // ------------------------------------------------------------ notifications

  /// Delays and provider/geo updates, which the Go core pushed unasked.
  void _ensureEvents() {
    _events ??= api
        .watchEvents(delays: true)
        .listen(
          (events) => _emit([for (final e in events) ?coreEvent(e)]),
          onError: (_) => _events = null,
          onDone: () => _events = null,
          cancelOnError: true,
        );
  }

  static CoreEvent? coreEvent(CoreEventDto event) => switch (event) {
    DelayEvent(:final result) => CoreEvent(
      type: CoreEventType.delay,
      data: {
        'name': result.name,
        'url': result.url,
        'value': result.value < 0 ? -1 : result.value,
      },
    ),
    ResourceUpdateEvent(
      kind: ResourceKind.proxyProvider || ResourceKind.ruleProvider,
      phase: ResourcePhase.updated,
      :final name,
    ) =>
      CoreEvent(type: CoreEventType.loaded, data: name),
    ResourceUpdateEvent(kind: ResourceKind.geo, :final name, :final phase) =>
      CoreEvent(
        type: CoreEventType.geoUpdate,
        data: {
          'type': name,
          'updating': phase == ResourcePhase.updating,
          'skipped': phase == ResourcePhase.unchanged,
          if (phase == ResourcePhase.failed) 'error': event.error,
        },
      ),
    _ => null,
  };

  @override
  Future<List<Log>> startLogNotify() async {
    await _logs?.cancel();
    _logs = api
        .watchLogs(level: _logLevel)
        .listen(
          (entries) => _emit([
            for (final entry in entries)
              CoreEvent(
                type: CoreEventType.log,
                data: {'LogLevel': entry.level, 'Payload': entry.text},
              ),
          ]),
          onError: (_) => _logs = null,
          cancelOnError: true,
        );
    return const [];
  }

  @override
  Future<void> stopLogNotify() async {
    await _logs?.cancel();
    _logs = null;
  }

  @override
  Future<List<TrackerInfo>> startRequestNotify() async {
    await _requests?.cancel();
    final initial = Completer<List<TrackerInfo>>();
    _requests = api
        .watchConnections(counters: false)
        .listen(
          (update) {
            switch (update) {
              case ConnectionsReset(:final snapshot):
                if (!initial.isCompleted) {
                  initial.complete(
                    snapshot.connections.map(trackerInfo).toList(),
                  );
                }
              case ConnectionsChanged(:final delta):
                _emit([
                  for (final opened in delta.opened)
                    CoreEvent(
                      type: CoreEventType.request,
                      data: trackerInfo(opened).toJson(),
                    ),
                ]);
            }
          },
          onError: (Object error) {
            _requests = null;
            if (!initial.isCompleted) initial.complete(const []);
          },
          cancelOnError: true,
        );
    return initial.future.timeout(
      const Duration(seconds: 5),
      onTimeout: () => const [],
    );
  }

  @override
  Future<void> stopRequestNotify() async {
    await _requests?.cancel();
    _requests = null;
  }

  @override
  Future<List<DnsQuery>> startDnsNotify() async {
    await _dns?.cancel();
    _dns = api.watchDns().listen(
      (batch) => _emit([
        for (final entry in batch.entries)
          CoreEvent(type: CoreEventType.dns, data: dnsQuery(entry).toJson()),
      ]),
      onError: (_) => _dns = null,
      cancelOnError: true,
    );
    return const [];
  }

  @override
  Future<void> stopDnsNotify() async {
    await _dns?.cancel();
    _dns = null;
  }
}

/// One traffic watch kept open, read by polling as the Go core was.
final class _TrafficTap {
  late final StreamSubscription<TrafficSample> _subscription;
  TrafficSample? _latest;
  Completer<void>? _first = Completer<void>();
  bool failed = false;

  _TrafficTap(Stream<TrafficSample> samples) {
    _subscription = samples.listen(
      (sample) {
        _latest = sample;
        _settle();
      },
      onError: (_) {
        failed = true;
        _settle();
      },
      onDone: () {
        failed = true;
        _settle();
      },
      cancelOnError: true,
    );
  }

  void _settle() {
    final first = _first;
    if (first != null && !first.isCompleted) first.complete();
    _first = null;
  }

  Future<TrafficSample?> latest() async {
    final first = _first;
    if (first != null) {
      await first.future.timeout(const Duration(seconds: 2), onTimeout: () {});
    }
    return _latest;
  }

  void close() => unawaited(_subscription.cancel());
}
