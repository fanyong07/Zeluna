import 'dart:async';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

/// The caller checks the target and each redirect against its own policy.
Future<http.StreamedResponse> getWithoutRedirects(
  http.Client client,
  Uri uri,
  Map<String, String> headers,
  Duration timeout,
) async {
  if (timeout <= Duration.zero) throw TimeoutException('Request timed out.');
  final abort = Completer<void>.sync();
  final request = http.AbortableRequest('GET', uri, abortTrigger: abort.future)
    ..followRedirects = false
    ..maxRedirects = 0
    ..headers.addAll(headers);
  try {
    return await client.send(request).timeout(timeout);
  } on TimeoutException {
    abort.complete();
    rethrow;
  }
}

/// A deadline covers the whole body, including responses that keep trickling in.
Future<Uint8List> readBoundedBody(
  http.StreamedResponse response, {
  required Duration timeout,
  required int maxBytes,
  required Exception tooLarge,
}) async {
  final reader = StreamIterator(response.stream);
  Future<Uint8List> collect() async {
    final bytes = BytesBuilder(copy: false);
    while (await reader.moveNext()) {
      if (bytes.length + reader.current.length > maxBytes) throw tooLarge;
      bytes.add(reader.current);
    }
    return bytes.takeBytes();
  }

  try {
    return await collect().timeout(timeout);
  } finally {
    // A borrowed client may outlive the operation. Release only this response.
    reader.cancel().ignore();
  }
}
