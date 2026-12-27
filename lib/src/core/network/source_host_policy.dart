final RegExp _numericOrHexHostPattern = RegExp(r'^(?:0x[0-9a-f]+|\d+)$');
final RegExp _decimalOnlyPattern = RegExp(r'^\d+$');
final RegExp _decimalOrHexOctetPattern = RegExp(r'^(?:\d+|0x[0-9a-f]+)$');
final RegExp _hexGroupPattern = RegExp(r'^[0-9a-f]+$');
final RegExp _decimalOctetPattern = RegExp(r'^\d{1,3}$');

/// Classifies the normalized host for imported source and rule URLs.
/// Callers still apply their own origin and allow-list requirements.
bool isBlockedSourceHost(String host) {
  if (host == 'localhost' ||
      host.endsWith('.localhost') ||
      host.endsWith('.local') ||
      host.endsWith('.internal') ||
      host.endsWith('.lan') ||
      host.endsWith('.home')) {
    return true;
  }
  if (host.contains('%')) return true;
  if (host.contains(':')) {
    final bytes = _parseIpv6Bytes(host);
    return bytes == null || _isBlockedIpv6(bytes);
  }
  if (_numericOrHexHostPattern.hasMatch(host)) return true;

  final pieces = host.split('.');
  final allNumeric = pieces.every(_decimalOnlyPattern.hasMatch);
  final allNumericLike = pieces.every(_decimalOrHexOctetPattern.hasMatch);
  if (allNumericLike && !allNumeric) return true;
  if (allNumeric && pieces.length != 4) return true;
  if (pieces.length != 4 || !allNumeric) return false;
  if (pieces.any((piece) => piece.length > 1 && piece.startsWith('0'))) {
    return true;
  }
  final values = pieces.map(int.tryParse).toList(growable: false);
  if (values.any((value) => value == null || value < 0 || value > 255)) {
    return true;
  }
  final first = values[0]!;
  final second = values[1]!;
  final third = values[2]!;
  if (first == 0 || first == 10 || first == 127 || first >= 224) return true;
  if (first == 100 && second >= 64 && second <= 127) return true;
  if (first == 169 && second == 254) return true;
  if (first == 172 && second >= 16 && second <= 31) return true;
  if (first == 192 && second == 168) return true;
  if (first == 192 && second == 0 && third == 0) return true;
  if (first == 192 && second == 0 && third == 2) return true;
  if (first == 198 && (second == 18 || second == 19)) return true;
  if (first == 198 && second == 51 && third == 100) return true;
  if (first == 203 && second == 0 && third == 113) return true;
  return false;
}

List<int>? _parseIpv6Bytes(String host) {
  var value = host.trim().toLowerCase();
  if (value.startsWith('[') && value.endsWith(']')) {
    value = value.substring(1, value.length - 1);
  }
  if (value.isEmpty || value.contains('%')) return null;
  final compressionIndex = value.indexOf('::');
  if (compressionIndex >= 0 && value.indexOf('::', compressionIndex + 2) >= 0) {
    return null;
  }

  final hasCompression = compressionIndex >= 0;
  final leftText = hasCompression
      ? value.substring(0, compressionIndex)
      : value;
  final rightText = hasCompression ? value.substring(compressionIndex + 2) : '';
  final left = _parseIpv6Groups(leftText);
  final right = _parseIpv6Groups(rightText);
  if (left == null || right == null) return null;

  final missing = 8 - left.length - right.length;
  if ((hasCompression && missing < 1) || (!hasCompression && missing != 0)) {
    return null;
  }
  final groups = <int>[
    ...left,
    if (hasCompression) ...List<int>.filled(missing, 0),
    ...right,
  ];
  if (groups.length != 8) return null;
  return [
    for (final group in groups) ...[(group >> 8) & 0xff, group & 0xff],
  ];
}

List<int>? _parseIpv6Groups(String text) {
  if (text.isEmpty) return const [];
  final tokens = text.split(':');
  final groups = <int>[];
  for (var index = 0; index < tokens.length; index++) {
    final token = tokens[index];
    if (token.isEmpty) return null;
    if (token.contains('.')) {
      if (index != tokens.length - 1) return null;
      final ipv4 = _parseIpv4Bytes(token);
      if (ipv4 == null) return null;
      groups
        ..add((ipv4[0] << 8) | ipv4[1])
        ..add((ipv4[2] << 8) | ipv4[3]);
      continue;
    }
    if (token.length > 4 || !_hexGroupPattern.hasMatch(token)) {
      return null;
    }
    final value = int.tryParse(token, radix: 16);
    if (value == null || value < 0 || value > 0xffff) return null;
    groups.add(value);
  }
  return groups;
}

List<int>? _parseIpv4Bytes(String host) {
  final pieces = host.split('.');
  if (pieces.length != 4) return null;
  final values = <int>[];
  for (final piece in pieces) {
    if (!_decimalOctetPattern.hasMatch(piece)) return null;
    final value = int.tryParse(piece);
    if (value == null || value < 0 || value > 255) return null;
    values.add(value);
  }
  return values;
}

bool _isBlockedIpv6(List<int> bytes) {
  if (bytes.length != 16) return true;
  final allZero = bytes.every((value) => value == 0);
  if (allZero) return true;
  final loopback =
      bytes.take(15).every((value) => value == 0) && bytes[15] == 1;
  if (loopback) return true;

  // Unique local fc00::/7.
  if ((bytes[0] & 0xfe) == 0xfc) return true;
  // Link-local fe80::/10 and deprecated site-local fec0::/10.
  if (bytes[0] == 0xfe && (bytes[1] & 0xc0) >= 0x80) return true;
  // Multicast ff00::/8.
  if (bytes[0] == 0xff) return true;
  // IPv4-compatible and IPv4-mapped forms, including ::ffff:a.b.c.d.
  if (bytes.take(12).every((value) => value == 0) ||
      (bytes.take(10).every((value) => value == 0) &&
          bytes[10] == 0xff &&
          bytes[11] == 0xff)) {
    return true;
  }
  return false;
}
