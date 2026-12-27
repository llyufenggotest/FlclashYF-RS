import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:fl_clash/core/concord/frame_channel.dart';
import 'package:fl_clash/core/concord/socket_channel.dart';
import 'package:fl_clash/core/desktop/ipc_auth.dart';
import 'package:fl_clash/core/desktop/transport.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ipc_peer.dart';

const _token = '0123456789abcdef0123456789abcdef';

Uint8List _frame(int type, [List<int> payload = const []]) =>
    Uint8List.fromList([type, ...payload]);

Uint8List _pid(int value) =>
    Uint8List(4)..buffer.asByteData().setUint32(0, value, Endian.little);

void main() {
  late StreamController<Uint8List> raw;
  late List<List<int>> sent;
  late IPCCoreTransport transport;

  setUp(() async {
    raw = StreamController<Uint8List>();
    sent = [];
    transport = IPCCoreTransport(
      address: 'test-address',
      handshakeTimeout: const Duration(milliseconds: 200),
      startServer: (_) => raw.stream,
      sendMessage: (data) async => sent.add(List.of(data)),
      stopServer: () async {},
    );
    final open = transport.open();
    raw.add(_frame(0x00));
    await open;
  });

  tearDown(() async {
    await transport.close();
    if (!raw.isClosed) await raw.close();
  });

  test('a Core with the session token connects after its proof', () async {
    transport.expectSession(_token);
    final frames = <Uint8List>[];
    final sub = transport.frames.listen(frames.add);
    final connected = transport.waitUntilConnected(const Duration(seconds: 1));
    final core = CoreHandshakePeer(_token);

    raw.add(_frame(0x01, _pid(77)));
    raw.add(_frame(0x03, core.opening()));
    await pumpEventQueue();
    expect(transport.connection, isNull);
    expect(sent, hasLength(1));
    expect(frames, isEmpty, reason: 'handshake frames are not RPC frames');

    raw.add(_frame(0x03, core.answer(sent.single)));
    final connection = await connected;
    expect(connection.pid, 77);
    expect(transport.state, DesktopTransportState.connected);

    raw.add(_frame(0x03, utf8.encode('{"id":1}')));
    await pumpEventQueue();
    expect(frames.map(utf8.decode), ['{"id":1}']);
    await sub.cancel();
  });

  test('a Core without the token fails the transport and never connects',
      () async {
    transport.expectSession(_token);
    final connected = transport.waitUntilConnected(const Duration(seconds: 1));
    final core = CoreHandshakePeer('fedcba9876543210fedcba9876543210');

    raw.add(_frame(0x01, _pid(5)));
    raw.add(_frame(0x03, core.opening()));
    await pumpEventQueue();
    expect(() => core.answer(sent.single), throwsStateError);
    raw.add(_frame(0x03, Uint8List(32)));

    await expectLater(connected, throwsA(isA<IpcAuthException>()));
    expect(transport.connection, isNull);
    expect(transport.state, DesktopTransportState.failed);
  });

  test('an RPC frame before the proof is refused, not delivered', () async {
    transport.expectSession(_token);
    final frames = <Uint8List>[];
    final sub = transport.frames.listen(frames.add);
    final connected = transport.waitUntilConnected(const Duration(seconds: 1));

    raw.add(_frame(0x01, _pid(5)));
    raw.add(_frame(0x03, utf8.encode('{"method":"core.hello"}')));

    await expectLater(connected, throwsA(isA<IpcAuthException>()));
    expect(frames, isEmpty);
    await sub.cancel();
  });

  test('a silent peer is dropped after the handshake timeout', () async {
    transport.expectSession(_token);
    final connected = transport.waitUntilConnected(const Duration(seconds: 2));
    raw.add(_frame(0x01, _pid(5)));
    await expectLater(connected, throwsA(isA<IpcAuthException>()));
  });

  test('without an expected session the Go core connects as before', () async {
    raw.add(_frame(0x01, _pid(9)));
    final connection = await transport.waitUntilConnected(
      const Duration(seconds: 1),
    );
    expect(connection.pid, 9);
  });

  test('the socket channel maps events and only writes to its generation',
      () async {
    final channel = SocketFrameChannel(transport);
    final events = <ChannelEvent>[];
    final sub = channel.events.listen(events.add);
    transport.expectSession(_token);
    final core = CoreHandshakePeer(_token);
    raw.add(_frame(0x01, _pid(3)));
    raw.add(_frame(0x03, core.opening()));
    await pumpEventQueue();
    raw.add(_frame(0x03, core.answer(sent.single)));
    final generation = await channel.waitUntilConnected(
      const Duration(seconds: 1),
    );
    expect(channel.generation, generation);

    expect(channel.sendTo(utf8.encode('a'), generation + 1), isFalse);
    expect(channel.sendTo(utf8.encode('b'), generation), isTrue);
    channel.send(utf8.encode('c'));
    await pumpEventQueue();
    expect(sent.skip(1).map(utf8.decode), ['b', 'c']);

    raw.add(_frame(0x02));
    await pumpEventQueue();
    expect(events.first, isA<ChannelConnected>());
    expect(
      events.last,
      isA<ChannelDisconnected>().having(
        (e) => e.generation,
        'generation',
        generation,
      ),
    );
    await sub.cancel();
    await channel.close();
  });
}
