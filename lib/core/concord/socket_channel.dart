import 'dart:async';
import 'dart:typed_data';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';

import '../desktop/transport.dart';
import 'frame_channel.dart';

/// The concord frame channel over the app's desktop IPC transport. The
/// transport delivers frames only from a Core that proved its session token.
final class SocketFrameChannel implements TargetedFrameChannel {
  final DesktopCoreTransport transport;
  final StreamController<ChannelEvent> _events =
      StreamController<ChannelEvent>.broadcast();
  late final StreamSubscription<DesktopTransportEvent> _subscription;

  /// The connection the events announced last, which can trail the
  /// transport's own.
  int? _connected;

  SocketFrameChannel(this.transport) {
    _subscription = transport.events.listen(_onTransportEvent);
  }

  @override
  Stream<Uint8List> get frames => transport.frames;

  @override
  Stream<ChannelEvent> get events => _events.stream;

  @override
  int? get generation => transport.connection?.generation;

  void _onTransportEvent(DesktopTransportEvent event) {
    switch (event) {
      case TransportConnected(:final generation):
        _connected = generation;
        _events.add(ChannelConnected(generation));
      case TransportDisconnected(:final generation, :final error):
        _connected = null;
        _events.add(ChannelDisconnected(generation, error: error));
      case TransportFailed(:final error):
        final generation = _connected;
        _connected = null;
        if (generation != null) {
          _events.add(ChannelDisconnected(generation, error: error));
        }
      case TransportReady():
        break;
    }
  }

  @override
  Future<int> waitUntilConnected(Duration timeout) async {
    final connected = await transport.waitUntilConnected(timeout);
    return connected.generation;
  }

  @override
  void send(List<int> frame) => _write(frame);

  @override
  bool sendTo(List<int> frame, int generation) {
    if (transport.connection?.generation != generation) {
      return false;
    }
    _write(frame);
    return true;
  }

  /// A failed write ends in a disconnect, which fails the calls in flight.
  void _write(List<int> frame) {
    transport.sendBytes(frame).catchError((Object error) {
      commonPrint.log(
        'Core frame write failed: $error',
        logLevel: LogLevel.debug,
      );
    });
  }

  @override
  Future<void> close() async {
    await _subscription.cancel();
    await _events.close();
  }
}
