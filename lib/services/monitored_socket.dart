import 'dart:async';
import 'dart:typed_data';
import 'package:dartssh2/dartssh2.dart';

/// Passes everything through to [_inner] and remembers when data last arrived.
class MonitoredSocket implements SSHSocket {
  final SSHSocket _inner;
  MonitoredSocket(this._inner);

  /// Runs since the last received bytes.
  final Stopwatch sinceReceived = Stopwatch()..start();

  @override
  late final Stream<Uint8List> stream = _inner.stream.map((data) {
    sinceReceived.reset();
    return data;
  });

  @override
  StreamSink<List<int>> get sink => _inner.sink;

  @override
  Future<void> get done => _inner.done;

  @override
  Future<void> close() => _inner.close();

  @override
  void destroy() => _inner.destroy();
}
