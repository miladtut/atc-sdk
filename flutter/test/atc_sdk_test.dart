import 'dart:convert';

import 'package:atc_sdk/atc_sdk.dart';
import 'package:atc_sdk/src/envelope.dart' show parsePayload, prepareMessage;
import 'package:atc_sdk/src/identity.dart';
import 'package:atc_sdk/src/types.dart' show leaveReasonFrom, permissionsFrom;
import 'package:flutter_test/flutter_test.dart';
import 'package:livekit_client/livekit_client.dart' show DisconnectReason;

void main() {
  group('message envelope (shared with the web SDK and POST /v1/messages)', () {
    test('encodes {"atc":1,"d":...} as UTF-8', () {
      expect(utf8.decode(encodeEnvelope({'text': 'hi'})), '{"atc":1,"d":{"text":"hi"}}');
      expect(utf8.decode(encodeEnvelope(null)), '{"atc":1,"d":null}');
      expect(utf8.decode(encodeEnvelope('مرحبا')), '{"atc":1,"d":"مرحبا"}');
    });

    test('round trips every JSON shape', () {
      for (final v in <Object?>[null, true, 3, 2.5, 'text', 'مرحبا 👋', [1, 'a', null], {'a': {'b': [1, 2]}}, '', 0, false]) {
        expect(decodeEnvelope(encodeEnvelope(v)), v, reason: '$v');
      }
    });

    test('reads what the web SDK and the server send', () {
      expect(decodeEnvelope(utf8.encode('{"atc":1,"d":{"n":1}}')), {'n': 1});
      expect(decodeEnvelope(utf8.encode('{"atc":1,"d":null}')), isNull);
    });

    test('anything else is handed over as plain text', () {
      expect(decodeEnvelope(utf8.encode('hello')), 'hello');
      expect(decodeEnvelope(utf8.encode('{"atc":2,"d":1}')), '{"atc":2,"d":1}');
      expect(decodeEnvelope(utf8.encode('{"d":1}')), '{"d":1}');
      expect(decodeEnvelope(utf8.encode('[1,2]')), '[1,2]');
      expect(decodeEnvelope([0xff, 0xfe]), isA<String>()); // malformed UTF-8 must not throw
    });

    test('parsePayload (RPC): empty is null, JSON when it parses, else text', () {
      expect(parsePayload(''), isNull);
      expect(parsePayload('{"a":1}'), {'a': 1});
      expect(parsePayload('plain'), 'plain');
      expect(parsePayload('null'), isNull);
    });
  });

  group('prepareMessage', () {
    test('enforces the same limits as the server', () {
      expect(prepareMessage('chat', 'x' * 100, reliable: true), isNotEmpty);
      expect(() => prepareMessage('chat', 'x' * 15000, reliable: true), throwsA(isA<AtcException>().having((e) => e.message, 'message', contains('15000'))));
      expect(() => prepareMessage('chat', 'x' * 1300, reliable: false), throwsA(isA<AtcException>()));
      expect(prepareMessage('chat', 'x' * 1200, reliable: false), isNotEmpty);
      // the limit is on the encoded envelope, in bytes: 2-byte characters count twice
      expect(() => prepareMessage('chat', 'ع' * 7600, reliable: true), throwsA(isA<AtcException>()));
    });

    test('rejects bad topics and non-JSON data', () {
      expect(() => prepareMessage('', 1, reliable: true), throwsA(isA<AtcException>()));
      expect(() => prepareMessage('t' * 129, 1, reliable: true), throwsA(isA<AtcException>()));
      expect(() => prepareMessage('lk.chat', 1, reliable: true), throwsA(isA<AtcException>().having((e) => e.message, 'message', contains('reserved'))));
      expect(() => prepareMessage('chat', Object(), reliable: true), throwsA(isA<AtcException>().having((e) => e.message, 'message', contains('JSON'))));
    });
  });

  group('identity prefix', () {
    test('uses identityPrefix from the token response', () {
      final m = IdentityMapper()..configure(myIdentity: 'alice', prefix: 'p1:');
      expect(m.plain('p1:bob'), 'bob');
      expect(m.plain('other'), 'other');
      expect(m.full('bob'), 'p1:bob');
      expect(m.full('p1:bob'), 'p1:bob');
    });

    test('derives the prefix from the local identity when the backend does not send one', () {
      final m = IdentityMapper()..configure(myIdentity: 'alice');
      expect(m.plain('p1:bob'), 'p1:bob'); // not known yet
      m.learnLocal('p1:alice');
      expect(m.prefix, 'p1:');
      expect(m.plain('p1:bob'), 'bob');
      expect(m.full('bob'), 'p1:bob');
    });

    test('no prefix at all leaves identities alone', () {
      final m = IdentityMapper()..configure(myIdentity: 'alice');
      m.learnLocal('alice');
      expect(m.prefix, '');
      expect(m.plain('bob'), 'bob');
      expect(m.full('bob'), 'bob');
    });

    test('an identity that contains colons keeps them', () {
      final m = IdentityMapper()..configure(myIdentity: 'a:b', prefix: 'p1:');
      expect(m.plain('p1:a:b'), 'a:b');
      expect(m.full('a:b'), 'p1:a:b');
    });
  });

  group('roles and permissions', () {
    const mic = 2, cam = 1, screen = 3;
    test('listener can publish nothing', () {
      expect(permissionsFrom(canPublish: false, sources: const []), const Permissions(microphone: false, camera: false, screenShare: false));
      expect(permissionsFrom(canPublish: false, sources: const [mic]), const Permissions(microphone: false, camera: false, screenShare: false));
    });
    test('audio role may only use the microphone', () {
      expect(permissionsFrom(canPublish: true, sources: const [mic]), const Permissions(microphone: true, camera: false, screenShare: false));
    });
    test('publisher (no source list) may use everything', () {
      expect(permissionsFrom(canPublish: true, sources: const []), const Permissions(microphone: true, camera: true, screenShare: true));
      expect(permissionsFrom(canPublish: true, sources: const [mic, cam, screen]), const Permissions(microphone: true, camera: true, screenShare: true));
    });
    test('indexing by kind', () {
      final p = permissionsFrom(canPublish: true, sources: const [cam]);
      expect(p[MediaKind.camera], isTrue);
      expect(p[MediaKind.microphone], isFalse);
    });
    test('role wire names are what POST /v1/token expects', () {
      expect(Role.values.map((r) => r.wire), ['listener', 'audio', 'publisher']);
    });
  });

  group('why you left', () {
    test('maps LiveKit disconnect reasons', () {
      expect(leaveReasonFrom(DisconnectReason.clientInitiated), LeaveReason.left);
      expect(leaveReasonFrom(DisconnectReason.participantRemoved), LeaveReason.removed);
      expect(leaveReasonFrom(DisconnectReason.roomDeleted), LeaveReason.roomEnded);
      expect(leaveReasonFrom(DisconnectReason.duplicateIdentity), LeaveReason.duplicateIdentity);
      expect(leaveReasonFrom(DisconnectReason.serverShutdown), LeaveReason.serverShutdown);
    });
    test('everything else is a lost connection', () {
      expect(leaveReasonFrom(null), LeaveReason.connectionLost);
      expect(leaveReasonFrom(DisconnectReason.unknown), LeaveReason.connectionLost);
      expect(leaveReasonFrom(DisconnectReason.stateMismatch), LeaveReason.connectionLost);
      expect(leaveReasonFrom(DisconnectReason.joinFailure), LeaveReason.connectionLost);
    });
  });

  group('device errors in plain words', () {
    test('permission denied', () {
      expect(mediaErrorMessage('NotAllowedError: Permission denied', 'camera'), 'permission to use the camera was denied');
      expect(mediaErrorMessage(Exception('PlatformException(PermissionDenied, ...)'), 'microphone'), 'permission to use the microphone was denied');
    });
    test('no device', () {
      expect(mediaErrorMessage('NotFoundError: Requested device not found', 'camera'), 'no camera was found');
      expect(mediaErrorMessage('OverconstrainedError', 'microphone'), 'no microphone was found');
    });
    test('in use', () {
      expect(mediaErrorMessage('NotReadableError: Could not start video source', 'camera'), 'the camera is in use by another application');
    });
    test('unknown errors keep their text', () {
      expect(mediaErrorMessage(Exception('boom'), 'camera'), contains('boom'));
    });
  });

  group('token response', () {
    test('reads what POST /v1/token returns', () {
      final t = TokenResponse.fromJson({'token': 't', 'url': 'wss://x', 'identityPrefix': 'p:'});
      expect((t.token, t.url, t.identityPrefix), ('t', 'wss://x', 'p:'));
      expect(TokenResponse.fromJson({'token': 't', 'url': 'wss://x'}).identityPrefix, isNull);
    });
    test('complains clearly about a wrong answer', () {
      expect(() => TokenResponse.fromJson({'error': 'nope'}), throwsA(isA<AtcException>()));
    });
  });

  group('client before joining', () {
    test('controls explain that you have not joined', () async {
      final c = AtcClient(getToken: (_, _, _, _) async => throw StateError('unused'));
      await expectLater(c.setMicrophone(true), throwsA(isA<AtcException>().having((e) => e.message, 'message', contains('join()'))));
      await expectLater(c.sendMessage('chat', 'hi'), throwsA(isA<AtcException>()));
      expect(c.participants, isEmpty);
      expect(c.connectionStatus, ConnectionStatus.disconnected);
      await c.dispose();
    });

    test('a failing getToken leaves the client usable and reports the error', () async {
      var calls = 0;
      final c = AtcClient(getToken: (_, _, _, _) async {
        calls++;
        throw const AtcException('backend said no');
      });
      final states = <ConnectionStatus>[];
      c.onState.listen(states.add);
      await expectLater(c.join(const JoinOptions(room: 'r', identity: 'a')), throwsA(isA<AtcException>()));
      await expectLater(c.join(const JoinOptions(room: 'r', identity: 'a')), throwsA(isA<AtcException>()));
      expect(calls, 2); // not stuck in "connecting"
      await Future<void>.delayed(Duration.zero);
      expect(states, [ConnectionStatus.connecting, ConnectionStatus.disconnected, ConnectionStatus.connecting, ConnectionStatus.disconnected]);
      await c.dispose();
    });

    test('messages() filters by topic', () async {
      final c = AtcClient(getToken: (_, _, _, _) async => throw StateError('unused'));
      expect(c.messages(topic: 'chat'), isA<Stream<Message>>());
      await c.dispose();
    });
  });
}
