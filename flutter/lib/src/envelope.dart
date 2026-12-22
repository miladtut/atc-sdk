import 'dart:convert';

import 'types.dart';

/// Practical LiveKit limits: a reliable data packet should stay under ~15 KB, a lossy one under the MTU (~1.3 KB).
const maxReliableBytes = 15000;
const maxLossyBytes = 1300;

/// Messages travel as `{"atc":1,"d":<your JSON>}` (UTF-8). The web SDK, your backend (`POST /v1/messages`) and this SDK
/// all use the same envelope, so they can talk to each other.
List<int> encodeEnvelope(Object? data) => utf8.encode(jsonEncode({'atc': 1, 'd': data}));

/// Undoes [encodeEnvelope]. Anything that is not an ATC envelope is handed over as the plain text it is.
Object? decodeEnvelope(List<int> bytes) {
  final text = utf8.decode(bytes, allowMalformed: true);
  try {
    final j = jsonDecode(text);
    if (j is Map && j['atc'] == 1 && j.containsKey('d')) return j['d'];
  } catch (_) {
    // not JSON: fall through and hand over the text
  }
  return text;
}

/// The bytes to send for [data], or an [AtcException] saying why it cannot be sent.
List<int> prepareMessage(String topic, Object? data, {required bool reliable}) {
  if (topic.isEmpty || topic.length > 128) throw const AtcException('topic must be 1-128 characters');
  if (topic.startsWith('lk.')) throw const AtcException('topics starting with "lk." are reserved');
  final List<int> bytes;
  try {
    bytes = encodeEnvelope(data);
  } on JsonUnsupportedObjectError {
    throw const AtcException('message data must be JSON: null, bool, number, String, List or Map with String keys');
  }
  final max = reliable ? maxReliableBytes : maxLossyBytes;
  if (bytes.length > max) {
    throw AtcException('message is ${bytes.length} bytes; the limit is $max for ${reliable ? 'reliable' : 'lossy'} messages');
  }
  return bytes;
}

/// Decodes RPC payloads the way the web SDK does: empty is null, JSON when it parses, otherwise the raw text.
Object? parsePayload(String text) {
  if (text.isEmpty) return null;
  try {
    return jsonDecode(text);
  } catch (_) {
    return text;
  }
}
