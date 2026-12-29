// Typed, borrowed libmpv nodes. Never retain a node across an event poll.
import 'dart:ffi';

import 'package:media_kit/ffi/ffi.dart';
import 'package:media_kit/generated/libmpv/bindings.dart' as mpv;

String? nativeText(Pointer<Int8> value) {
  if (value == nullptr) return null;
  try {
    return value.cast<Utf8>().toDartString();
  } on FormatException {
    return null;
  }
}

/// Inspect the tag before looking at the union. Empty collections may have
/// no buffers. Reject nonsensical lengths before any index arithmetic.
mpv.mpv_node_list? nodeList(mpv.mpv_node node, {required bool map}) {
  final format = map
      ? mpv.mpv_format.MPV_FORMAT_NODE_MAP
      : mpv.mpv_format.MPV_FORMAT_NODE_ARRAY;
  if (node.format != format || node.u.list == nullptr) return null;
  final list = node.u.list.ref;
  if (list.num < 0 || list.num > 65536) return null;
  if (list.num > 0 &&
      (list.values == nullptr || (map && list.keys == nullptr))) {
    return null;
  }
  return list;
}

/// Decode scalar fields by their actual C type. A name alone says nothing
/// about which union member is safe to read.
Map<String, Object>? scalarFields(mpv.mpv_node node) {
  final list = nodeList(node, map: true);
  if (list == null) return null;
  final fields = <String, Object>{};
  for (int i = 0; i < list.num; i++) {
    final name = nativeText(list.keys[i]);
    if (name == null) continue;
    final value = list.values[i];
    switch (value.format) {
      case mpv.mpv_format.MPV_FORMAT_INT64:
        fields[name] = value.u.int64;
        break;
      case mpv.mpv_format.MPV_FORMAT_DOUBLE:
        if (value.u.double_.isFinite) fields[name] = value.u.double_;
        break;
      case mpv.mpv_format.MPV_FORMAT_STRING:
        final text = nativeText(value.u.string);
        if (text != null) fields[name] = text;
        break;
      case mpv.mpv_format.MPV_FORMAT_FLAG:
        final flag = value.u.flag;
        if (flag == 0 || flag == 1) fields[name] = flag == 1;
        break;
    }
  }
  return fields;
}

extension NativeFields on Map<String, Object> {
  T? field<T>(String key) {
    final value = this[key];
    return value is T ? value : null;
  }
}
