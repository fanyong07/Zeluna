// Test-only Windows overlay used by prepare_windows_direct_qa.py. Production
// imports never reference it. Use the selected adapter's address and DNS
// servers without altering the OS routing table, proxy, or VPN.
import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

final int interfaceIndex = int.parse(Platform.environment['ZELUNA_QA_IF']!);
final _source = InternetAddress(Platform.environment['ZELUNA_QA_ADDR']!);
final _servers = Platform.environment['ZELUNA_QA_DNS']!
    .split(',')
    .map(InternetAddress.new)
    .toList();
final _available = _validateAdapter();

Future<void> _validateAdapter() async {
  final matches = await NetworkInterface.list(type: InternetAddressType.IPv4);
  if (!Platform.isWindows ||
      _source.isLoopback ||
      !matches.any(
        (i) => i.index == interfaceIndex && i.addresses.contains(_source),
      )) {
    throw const SocketException('Physical test interface is unavailable');
  }
}

Future<ConnectionTask<Socket>> connect(
  InternetAddress address,
  int port,
) async {
  await _available;
  final a = address.rawAddress;
  if (address.type != InternetAddressType.IPv4 ||
      address.isLoopback ||
      (a[0] == 198 && (a[1] == 18 || a[1] == 19))) {
    throw const SocketException('Expected a public IPv4 destination');
  }
  return Socket.startConnect(address, port, sourceAddress: _source);
}

// Dart's client Socket.address may report the peer on Windows. Verify
// the actual established OS socket owned by this PID. Do not log addresses.
final _lib = DynamicLibrary.open('msvcrt.dll');
final _allocate = _lib
    .lookupFunction<
      Pointer<Uint32> Function(IntPtr),
      Pointer<Uint32> Function(int)
    >('malloc');
final _free = _lib
    .lookupFunction<
      Void Function(Pointer<Uint32>),
      void Function(Pointer<Uint32>)
    >('free');
final _table = DynamicLibrary.open('iphlpapi.dll')
    .lookupFunction<
      Uint32 Function(
        Pointer<Uint32>,
        Pointer<Uint32>,
        Int32,
        Uint32,
        Int32,
        Uint32,
      ),
      int Function(Pointer<Uint32>, Pointer<Uint32>, int, int, int, int)
    >('GetExtendedTcpTable');

bool _owns(Socket socket) {
  var capacity = 64 * 1024;
  for (
    var attempt = 0;
    attempt < 3 && capacity <= 16 * 1024 * 1024;
    ++attempt
  ) {
    final buffer = _allocate(capacity + 4);
    if (buffer == nullptr) return false;
    try {
      buffer.value = capacity;
      final table = buffer + 1;
      final error = _table(table, buffer, 0, 2, 5, 0);
      if (error == 122) {
        capacity = buffer.value + 4096;
        continue;
      }
      if (error != 0 || table.value * 24 + 4 > capacity) return false;
      final expected = ByteData.sublistView(
        _source.rawAddress,
      ).getUint32(0, Endian.host);
      final peer = ByteData.sublistView(
        socket.remoteAddress.rawAddress,
      ).getUint32(0, Endian.host);
      final port = socket.port;
      for (var i = 0; i < table.value; i++) {
        final row = table + (1 + 6 * i);
        if (row[5] != pid || row[3] != peer || row[0] != 5) continue;
        if (((row[2] & 255) * 256 + ((row[2] >> 8) & 255)) == port) {
          return row[1] == expected;
        }
      }
      return false;
    } finally {
      _free(buffer);
    }
  }
  return false;
}

void check(Socket socket, String service) {
  if (!_owns(socket)) {
    socket.destroy();
    throw const SocketException('Adapter mismatch');
  }
  // ignore: avoid_print
  print('ZELUNA_NIC tcp service=$service if=$interfaceIndex bound=true');
}

Future<List<InternetAddress>> lookup(String host) async {
  await _available;
  // The system resolver can return a tunnel-specific synthetic address.
  // Ask only the adapter's configured resolvers over its own socket.
  final id = Random.secure().nextInt(65536);
  final q = <int>[id >> 8, id & 255, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0];
  for (final label in host.replaceFirst(RegExp(r'\.$'), '').split('.')) {
    if (label.isEmpty ||
        label.length > 63 ||
        label.codeUnits.any((v) => v > 127)) {
      throw const SocketException('Invalid DNS name');
    }
    q.addAll([label.length, ...label.codeUnits]);
  }
  q.addAll(const [0, 0, 1, 0, 1]);
  for (final server in _servers) {
    final socket = await RawDatagramSocket.bind(_source, 0);
    try {
      socket.writeEventsEnabled = false;
      final reply = socket
          .where((e) => e == RawSocketEvent.read)
          .map((_) => socket.receive())
          .firstWhere((d) => d != null && d.port == 53 && d.address == server);
      socket.send(q, server, 53);
      final packet = (await reply.timeout(const Duration(seconds: 2)))!.data;
      final result = _answers(q, packet);
      if (result.isNotEmpty) return result;
    } on TimeoutException {
      continue;
    } on SocketException {
      continue;
    } on RangeError {
      continue;
    } finally {
      socket.close();
    }
  }
  throw const SocketException('No adapter DNS result');
}

List<InternetAddress> _answers(List<int> q, Uint8List reply) {
  if (reply.length < q.length ||
      reply[0] != q[0] ||
      reply[1] != q[1] ||
      reply[2] & 0xfa != 0x80 ||
      reply[3] & 0x0f != 0 ||
      reply[4] != 0 ||
      reply[5] != 1) {
    return [];
  }
  for (var i = 12; i < q.length; i++) {
    if (q[i] != reply[i]) return [];
  }
  final bytes = ByteData.sublistView(reply);
  final count = bytes.getUint16(6);
  var cursor = q.length;
  final result = <InternetAddress>{};
  for (var i = 0; i < count; i++) {
    while (reply[cursor] > 0 && reply[cursor] < 64) {
      cursor += 1 + reply[cursor];
    }
    if (reply[cursor] != 0 && reply[cursor] < 192) return [];
    cursor += reply[cursor] == 0 ? 1 : 2;
    final length = bytes.getUint16(cursor + 8);
    if (bytes.getUint16(cursor) == 1 &&
        bytes.getUint16(cursor + 2) == 1 &&
        length == 4) {
      result.add(
        InternetAddress.fromRawAddress(
          Uint8List.sublistView(reply, cursor + 10, cursor + 14),
        ),
      );
    }
    cursor += 10 + length;
  }
  return result.toList();
}
