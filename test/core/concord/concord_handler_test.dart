import 'dart:io';

import 'package:fl_clash/core/concord/concord_handler.dart';
import 'package:fl_clash/core/concord/core_client.dart';
import 'package:fl_clash/core/concord/dto.dart';
import 'package:fl_clash/core/desktop/model.dart';
import 'package:fl_clash/core/method.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'fake_channel.dart';

/// The FlClashYF CoreInterface over concord JSON-RPC: each app method sends the
/// concord request the schema names and shapes the answer as the Go core did.
void main() {
  late FakeFrameChannel channel;
  late ConcordCoreHandler handler;
  late Directory home;
  final answers = <String, Object? Function(Map<String, Object?> params)>{};

  setUp(() async {
    home = await Directory.systemTemp.createTemp('yf-concord-handler');
    answers.clear();
    channel = FakeFrameChannel();
    channel.sentListener = (message) {
      final method = message['method'] as String?;
      final id = message['id'];
      if (method == null || id == null) return;
      if (method == 'core.hello') {
        channel.answerHello();
        return;
      }
      final answer = answers[method];
      if (answer == null) {
        channel.fail(id, {
          'code': -32601,
          'message': 'no $method',
          'data': {'kind': 'method_not_found'},
        });
        return;
      }
      final params = message['params'];
      try {
        channel.answer(
          id,
          answer(params is Map ? Map<String, Object?>.from(params) : {}),
        );
      } on _CoreError catch (error) {
        channel.fail(id, error.body);
      }
    };
    channel.connect();
    final client = CoreClient(channel);
    const done = CoreLifecycleResult(
      revision: 1,
      outcome: CoreLifecycleOutcome.applied,
    );
    handler = ConcordCoreHandler(
      client: client,
      lifecycle: ConcordLifecycle(
        start: () async => done,
        restart: () async => done,
        stop: () async => done,
        close: () async => done,
      ),
    );
    answers['core.init'] = (_) => {};
    await handler.init(InitParams(homeDir: home.path, version: 33));
  });

  tearDown(() async {
    await home.delete(recursive: true);
  });

  test('init sends the home and SDK level', () async {
    expect(channel.lastCall('core.init')['params'], {
      'home': home.path,
      'sdkInt': 33,
    });
    expect(await handler.isInit, isTrue);
  });

  test('with no profile (an empty config.yaml) setupConfig asks for the '
      'built-in default and succeeds, as the Go core did', () async {
    File(p.join(home.path, 'config.yaml')).writeAsStringSync('');
    answers['config.apply'] = (_) => {'warnings': <Object?>[]};
    answers['events.watch'] = (_) => {'sub': 1};
    final error = await handler.setupConfig(
      const SetupParams(selectedMap: {}, testUrl: 'u'),
    );
    expect(error, isEmpty);
    expect(channel.lastCall('config.apply')['params'], {
      'source': {
        'fallback': {
          'reason': 'no profile is selected',
          'selection': <String, String>{},
          'options': {'testUrl': 'u'},
        },
      },
    });
  });

  test('setupConfig applies config.yaml in the home with the selection and '
      'test URL', () async {
    File(p.join(home.path, 'config.yaml')).writeAsStringSync('mode: rule\n');
    answers['config.apply'] = (_) => {'warnings': <Object?>[]};
    answers['events.watch'] = (_) => {'sub': 1};
    final error = await handler.setupConfig(
      const SetupParams(
        selectedMap: {'Proxy': 'HK-1'},
        testUrl: 'https://www.gstatic.com/generate_204',
      ),
    );
    expect(error, isEmpty);
    expect(channel.lastCall('config.apply')['params'], {
      'source': {
        'whole': {
          'path': p.join(home.path, 'config.yaml'),
          'selection': {'Proxy': 'HK-1'},
          'options': {'testUrl': 'https://www.gstatic.com/generate_204'},
        },
      },
    });
  });

  test('a rejected apply comes back as its message, as the Go core '
      'answered', () async {
    File(p.join(home.path, 'config.yaml')).writeAsStringSync('mode: x\n');
    answers['config.apply'] = (_) => throw _CoreError({
      'code': -32000,
      'message': 'proxies[0]: unknown type',
      'data': {'kind': 'invalid_params'},
    });
    final error = await handler.setupConfig(
      const SetupParams(selectedMap: {}, testUrl: ''),
    );
    expect(error, 'proxies[0]: unknown type');
  });

  test('getProxies builds the Go shape from proxy.groups and '
      'proxy.states', () async {
    answers['proxy.groups'] = (_) => {
      'order': ['GLOBAL', 'Proxy'],
      'groups': [
        {
          'name': 'GLOBAL',
          'type': 'Selector',
          'now': 'Proxy',
          'all': ['Proxy', 'DIRECT'],
          'testUrl': '',
          'hidden': false,
          'icon': '',
          'emptyFallback': '',
        },
        {
          'name': 'Proxy',
          'type': 'Smart',
          'now': 'HK-1',
          'all': ['HK-1'],
          'testUrl': 'https://t',
          'hidden': false,
          'icon': 'i',
          'emptyFallback': '',
        },
      ],
      'nodes': [
        {'name': 'HK-1', 'type': 'Snell', 'provider': 'sub'},
        {'name': 'DIRECT', 'type': 'Direct'},
      ],
    };
    answers['proxy.states'] = (_) => {
      'proxies': [
        {
          'name': 'HK-1',
          'udp': true,
          'alive': true,
          'history': <Object?>[],
          'extra': <Object?>[],
        },
      ],
    };
    final data = await handler.getProxies();
    expect(data.all, ['GLOBAL', 'Proxy']);
    expect(data.proxies['Proxy'], {
      'name': 'Proxy',
      'type': 'URLTest',
      'now': 'HK-1',
      'all': ['HK-1'],
      'hidden': false,
      'testUrl': 'https://t',
      'icon': 'i',
      'udp': false,
    });
    expect(data.proxies['HK-1'], {
      'name': 'HK-1',
      'type': 'Snell',
      'udp': true,
      'provider-name': 'sub',
    });
    final group = Group.fromJson({
      ...data.proxies['Proxy'] as Map<String, dynamic>,
      'all': [data.proxies['HK-1']],
    });
    expect(group.type, GroupType.URLTest);
    expect(group.all.single.name, 'HK-1');
  });

  test('changeProxy selects and closes only the group connections', () async {
    answers['proxy.select'] = (_) => {'changed': true, 'seq': 3};
    answers['connection.watch'] = (_) => {
      'sub': 4,
      'snapshot': {
        'connections': [
          _connection(1, ['HK-1', 'Proxy']),
          _connection(2, ['DIRECT']),
        ],
      },
    };
    answers['connection.close'] = (_) => {};
    final error = await handler.changeProxy(
      const ChangeProxyParams(groupName: 'Proxy', proxyName: 'HK-1'),
      closeConnections: true,
    );
    expect(error, isEmpty);
    expect(channel.lastCall('proxy.select')['params'], {
      'group': 'Proxy',
      'proxy': 'HK-1',
    });
    expect(channel.lastCall('connection.close')['params'], {
      'ids': [1],
    });
  });

  test('getProfileConfig inspects the absolute profile path', () async {
    answers['profile.inspect'] = (params) => {
      'config': {'mode': 'rule'},
      'digest': '',
      'matchRules': <Object?>[],
      'proxies': 0,
      'proxyGroups': 0,
      'rules': 0,
    };
    expect(await handler.getProfileConfig(3), {'mode': 'rule'});
    expect(channel.lastCall('profile.inspect')['params'], {
      'profile': {'path': p.join(home.path, 'profiles', '3.yaml')},
      'full': true,
    });
  });

  test('a delay failure reads -1, as the Go core reported it', () async {
    answers['delay.test'] = (_) => {'name': 'HK-1', 'url': 'u', 'value': -2};
    final delay = await handler.asyncTestDelay('u', 'HK-1');
    expect(delay, const Delay(name: 'HK-1', url: 'u', value: -1));
    expect(channel.lastCall('delay.test')['params'], {
      'proxy': 'HK-1',
      'url': 'u',
      'timeout': 8000,
    });
  });

  test('validateConfig and decryptAgeConfig read inline text through a home '
      'file that is gone afterwards', () async {
    String? seen;
    answers['config.validate'] = (params) {
      final path = (params['profile'] as Map)['path'] as String;
      // The core opens the path as given, so it must be absolute and inside
      // the home (a relative one failed on device: "open .yf-inline-…").
      expect(p.isAbsolute(path), isTrue);
      expect(p.isWithin(home.path, path), isTrue);
      seen = File(path).readAsStringSync();
      return {
        'issues': [
          {'message': 'bad key'},
        ],
      };
    };
    expect(await handler.validateConfig('mode: x'), 'bad key');
    expect(seen, 'mode: x');
    answers['config.decrypt'] = (_) => throw _CoreError({
      'code': -32000,
      'message': 'no identity matched',
      'data': {'kind': 'invalid_params'},
    });
    expect(await handler.decryptAgeConfig('age', 'AGE-SECRET-KEY-1'), '');
    expect(
      home.listSync().where((e) => p.basename(e.path).startsWith('.yf-')),
      isEmpty,
    );
  });

  test('convertUriSubscription decodes base64 lines with '
      'convert.decodeLinks', () async {
    answers['convert.decodeLinks'] = (params) => {
      'results': [
        for (final line in params['lines'] as List)
          [
            {'name': line, 'type': 'ss'},
          ],
      ],
    };
    final proxies = await handler.convertUriSubscription(
      'c3M6Ly9hQGI6MSNBCnNzOi8vY0BkOjIjQg==',
    );
    expect(channel.lastCall('convert.decodeLinks')['params'], {
      'lines': ['ss://a@b:1#A', 'ss://c@d:2#B'],
    });
    expect(proxies.map((e) => e['name']), ['ss://a@b:1#A', 'ss://c@d:2#B']);
  });

  test('getRules numbers concord rules in match order', () async {
    answers['rule.list'] = (_) => {
      'rules': [
        {'type': 'DOMAIN', 'payload': 'a.com', 'target': 'Proxy'},
        {'type': 'MATCH', 'payload': '', 'target': 'DIRECT'},
      ],
    };
    final rules = await handler.getRules();
    expect(rules.map((r) => (r.index, r.type, r.proxy)), [
      (0, 'DOMAIN', 'Proxy'),
      (1, 'MATCH', 'DIRECT'),
    ]);
  });

  test('getNodeTraffic sums usage by node and acks each batch', () async {
    var batches = [
      {
        'id': 5,
        'entries': [
          _usage('HK-1', 10, 20),
          _usage('HK-1', 1, 2),
          _usage('', 9, 9),
        ],
      },
      {'id': 6, 'entries': <Object?>[]},
    ];
    answers['usage.take'] = (_) => batches.removeAt(0);
    answers['usage.ack'] = (_) => {};
    final first = await handler.getNodeTraffic();
    expect(first.single, const NodeTraffic(name: 'HK-1', up: 11, down: 22));
    expect(channel.lastCall('usage.ack')['params'], {'id': 5});
    final second = await handler.getNodeTraffic();
    expect(second.single.up, 11);
    expect(channel.calls('usage.ack'), hasLength(1));
    batches = [];
  });

  test('deleteManagedPath stays inside its scope', () async {
    final providers = Directory(p.join(home.path, 'profiles', 'providers', '7'))
      ..createSync(recursive: true);
    File(p.join(providers.path, 'a.yaml')).writeAsStringSync('x');
    expect(await handler.clearEffect(7), isEmpty);
    expect(providers.existsSync(), isFalse);
    final escape = await handler.deleteManagedPath(
      const DeleteManagedPathParams(
        scope: ManagedPathScope.profiles,
        relativePath: '../outside',
      ),
    );
    expect(escape, startsWith('invalid managed relative path'));
  });

  test('FlClashYF extensions call the yf methods', () async {
    answers['yf.ageKeygen'] = (_) => {
      'secretKey': 'AGE-SECRET-KEY-1X',
      'publicKey': 'age1y',
    };
    expect(await handler.generateAgeKeyPair(), {
      'secret-key': 'AGE-SECRET-KEY-1X',
      'public-key': 'age1y',
    });
  });

  test('a method concord does not know fails as an exception, not as '
      'success', () async {
    await expectLater(
      handler.queryRule(const RuleQueryParams(target: 'a.com')),
      throwsA(isA<CoreMethodException>()),
    );
  });

  test('pushed delays and provider updates reach the app as Go '
      'events', () {
    final delay = ConcordCoreHandler.coreEvent(
      const DelayEvent(DelayResult(name: 'HK-1', url: 'u', value: -2)),
    )!;
    expect(delay.type, CoreEventType.delay);
    expect(delay.data, {'name': 'HK-1', 'url': 'u', 'value': -1});
    final loaded = ConcordCoreHandler.coreEvent(
      const ResourceUpdateEvent(
        kind: ResourceKind.proxyProvider,
        name: 'sub',
        phase: ResourcePhase.updated,
      ),
    )!;
    expect((loaded.type, loaded.data), (CoreEventType.loaded, 'sub'));
    final geo = ConcordCoreHandler.coreEvent(
      const ResourceUpdateEvent(
        kind: ResourceKind.geo,
        name: 'GeoIP',
        phase: ResourcePhase.failed,
        error: 'offline',
      ),
    )!;
    expect(geo.data, {
      'type': 'GeoIP',
      'updating': false,
      'skipped': false,
      'error': 'offline',
    });
    expect(
      ConcordCoreHandler.coreEvent(const DialerLoopEvent('x')),
      isNull,
    );
  });
}

Map<String, Object?> _connection(int id, List<String> chains) => {
  'id': id,
  'start': 1766736000000,
  'network': 'tcp',
  'sourceIp': '10.0.0.2',
  'sourcePort': 50000,
  'destinationPort': 443,
  'inboundType': 'Tun',
  'chains': chains,
  'rule': 'Match',
  'upload': 0,
  'download': 0,
};

Map<String, Object?> _usage(String node, int up, int down) => {
  'slot': 0,
  'app': '',
  'domain': 'a.com',
  'host': 'a.com',
  'node': node,
  'direct': false,
  'up': up,
  'down': down,
};

/// A JSON-RPC error the fake Core answers with.
final class _CoreError implements Exception {
  final Map<String, Object?> body;

  const _CoreError(this.body);
}
