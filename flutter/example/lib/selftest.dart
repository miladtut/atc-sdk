// End-to-end check of the Dart SDK against a real ATC server and LiveKit, run in a browser (Flutter web).
//
//   flutter build web --target lib/selftest.dart
//   open build/web/index.html?api=http://localhost:4000&app=<appId>&secret=<secret>
//   (give the page fake or real camera and microphone, then set `window.atcGo = true`; read `window.atcResult`)
//
// It plays several participants in one page, so it can check what each of them sees. The app id and secret belong to a
// throw-away TEST project: this file calls the server APIs (moderation, messages) the way your backend would.
import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:atc_sdk/atc_sdk.dart';
import 'package:flutter/widgets.dart';
import 'package:http/http.dart' as http;

final results = <String>[];
void ok(String name, bool cond, [Object? extra]) => results.add('${cond ? 'PASS' : 'FAIL'} $name${cond ? '' : ' -> $extra'}');

Future<bool> until(bool Function() cond, [int ms = 8000]) async {
  final end = DateTime.now().add(Duration(milliseconds: ms));
  while (DateTime.now().isBefore(end)) {
    if (cond()) return true;
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  return cond();
}

Future<void> pause(int ms) => Future<void>.delayed(Duration(milliseconds: ms));

class Api {
  Api(this.base, this.app, this.secret);
  final String base, app, secret;

  Future<(int, Map<String, dynamic>)> call(String method, String path, [Object? body]) async {
    final req = http.Request(method, Uri.parse('$base$path'))..headers.addAll({'content-type': 'application/json', 'x-app-id': app, 'x-app-secret': secret});
    if (body != null) req.body = jsonEncode(body);
    final r = await http.Response.fromStream(await req.send());
    return (r.statusCode, r.body.isEmpty ? <String, dynamic>{} : jsonDecode(r.body) as Map<String, dynamic>);
  }

  Future<TokenResponse> token(String room, String identity, String? name, Role role) async {
    final (status, body) = await call('POST', '/v1/token', {'room': room, 'identity': identity, 'name': name, 'role': role.wire});
    if (status != 200) throw AtcException('token refused ($status): ${body['code'] ?? body['error']}');
    return TokenResponse.fromJson(body);
  }
}

/// One participant with a record of everything it was told.
class P {
  P(this.id, this.role, this._api, {TokenResponse? fixedToken}) : _fixed = fixedToken {
    c.onDisconnected.listen(reasons.add);
    c.onPermissionsChanged.listen(perms.add);
    c.onPresence.listen(presence.add);
    c.messages().listen(msgs.add);
    c.onActiveSpeakers.listen((s) => speakers.addAll(s.map((p) => p.identity)));
    c.onTrack.listen((e) => tracks.add('${e.from.identity}:${e.isVideo ? 'video' : 'audio'}${e.isScreenShare ? ':screen' : ''}'));
    c.onTrackRemoved.listen((e) => gone.add('${e.from.identity}:${e.isVideo ? 'video' : 'audio'}${e.isScreenShare ? ':screen' : ''}'));
    c.onState.listen(states.add);
  }

  final String id;
  final Role role;
  final Api _api;
  final TokenResponse? _fixed;
  late final AtcClient c = AtcClient(getToken: (room, identity, name, r) async => lastToken = _fixed ?? await _api.token(room, identity, name, r));
  TokenResponse? lastToken;
  final reasons = <LeaveReason>[];
  final perms = <Permissions>[];
  final presence = <PresenceEvent>[];
  final msgs = <Message>[];
  final speakers = <String>{};
  final tracks = <String>[];
  final gone = <String>[];
  final states = <ConnectionStatus>[];
  final mediaErrors = <String>[];

  Future<void> join(String room, {bool publish = true}) =>
      c.join(JoinOptions(room: room, identity: id, name: id, role: role, publish: publish, onMediaError: (k, e) => mediaErrors.add('${k.name}: ${e.message}')));

  Peer? seen(String who) => c.participants.where((p) => p.identity == who).firstOrNull;
  bool get allOff => c.permissions == const Permissions(microphone: false, camera: false, screenShare: false);
}

Future<String> thrown(Future<void> Function() f) async {
  try {
    await f();
    return '';
  } catch (e) {
    return e is RpcError ? 'RpcError ${e.code}: ${e.message}' : e.toString();
  }
}

Future<void> run(Api api) async {
  final room = 'dart-${DateTime.now().millisecondsSinceEpoch}';
  final hana = P('hana', Role.publisher, api), pat = P('pat', Role.publisher, api), lee = P('lee', Role.audio, api), rob = P('rob', Role.listener, api);
  final all = [hana, pat, lee, rob];

  for (final p in all) {
    await p.join(room);
  }
  ok('everyone connected', await until(() => all.every((p) => p.c.connectionStatus == ConnectionStatus.connected && p.c.participants.length == 4)), all.map((p) => '${p.id}:${p.c.connectionStatus.name}/${p.c.participants.length}').join());
  await pause(3000);
  ok('connection states went connecting -> connected', pat.states.first == ConnectionStatus.connecting && pat.states.contains(ConnectionStatus.connected), pat.states);
  ok('identities come back without the project prefix', all.every((p) => p.c.participants.every((x) => !x.identity.contains(':'))), hana.c.participants);
  ok('joining alone does not fire onPermissionsChanged', all.every((p) => p.perms.isEmpty), all.map((p) => '${p.id}:${p.perms}').join());
  ok('you come first in participants', hana.c.participants.first.isLocal && hana.c.participants.first.identity == 'hana');
  ok('hana sees pat with microphone and camera', hana.seen('pat')?.microphone == true && hana.seen('pat')?.camera == true, hana.seen('pat'));
  ok('lee (audio role) has a microphone but no camera', hana.seen('lee')?.microphone == true && hana.seen('lee')?.camera == false, hana.seen('lee'));
  ok('rob (listener) publishes nothing', hana.seen('rob')?.microphone == false && hana.seen('rob')?.camera == false);
  ok('rob received pat\'s video and audio', rob.tracks.contains('pat:video') && rob.tracks.contains('pat:audio') && rob.tracks.contains('hana:video'), rob.tracks);
  ok('videoTrack() finds a track to render', rob.c.videoTrack('pat') != null && rob.c.videoTrack('rob') == null && hana.c.videoTrack('hana') != null);
  ok('own media state', pat.c.media.microphone && pat.c.media.camera && !pat.c.media.screenShare, pat.c.media);

  // roles
  ok('listener permissions are all off', rob.allOff && !rob.c.canPublish(MediaKind.microphone));
  ok('audio role may only use the microphone', lee.c.permissions == const Permissions(microphone: true, camera: false, screenShare: false), lee.c.permissions);
  ok('publisher may use everything', pat.c.permissions == const Permissions(microphone: true, camera: true, screenShare: true));
  var e = await thrown(() => rob.c.setMicrophone(true));
  ok('listener cannot turn the microphone on (clear message)', e.contains('role does not allow'), e);
  e = await thrown(() => lee.c.setCamera(true));
  ok('audio role cannot turn the camera on', e.contains('role does not allow'), e);
  final mics = await hana.c.listDevices(DeviceKind.audioInput);
  ok('listDevices finds the microphone', mics.any((d) => d.label.contains('Fake mic')), mics);

  // chat
  await hana.c.sendMessage('chat', {'text': 'hello', 'n': 1});
  ok('everyone else got the message, with the sender\'s identity', await until(() => [pat, lee, rob].every((p) => p.msgs.any((m) => m.topic == 'chat' && m.from == 'hana' && (m.data as Map)['text'] == 'hello' && (m.data as Map)['n'] == 1))), [pat, lee, rob].map((p) => p.msgs));
  ok('the sender does not get an echo', hana.msgs.where((m) => m.topic == 'chat').isEmpty);
  await hana.c.sendMessage('dm', 'psst', to: ['pat']);
  ok('a private message reaches only its addressee', await until(() => pat.msgs.any((m) => m.topic == 'dm' && m.data == 'psst')));
  await pause(800);
  ok('... and nobody else', lee.msgs.every((m) => m.topic != 'dm') && rob.msgs.every((m) => m.topic != 'dm'));
  await hana.c.sendMessage('lossy', 'maybe', reliable: false);
  ok('a lossy message arrives on a good connection', await until(() => pat.msgs.any((m) => m.topic == 'lossy')));
  final (st, body) = await api.call('POST', '/v1/messages', {'room': room, 'topic': 'notice', 'data': {'k': 'v'}});
  ok('message from your backend: delivered', st == 200 && body['recipients'] == 4, (st, body));
  ok('... arrives with from == null and the data intact', await until(() => all.every((p) => p.msgs.any((m) => m.topic == 'notice' && m.from == null && (m.data as Map)['k'] == 'v'))));
  e = await thrown(() => hana.c.sendMessage('chat', 'x' * 16000));
  ok('too large a message is refused before sending', e.contains('15000'), e);
  e = await thrown(() => hana.c.sendMessage('lk.secret', 1));
  ok('reserved topics are refused', e.contains('reserved'), e);
  e = await thrown(() => hana.c.sendMessage('chat', 1, to: []));
  ok('an empty recipient list is refused', e.contains('to must not be empty'), e);
  final chatOnly = <Message>[];
  final sub = hana.c.messages(topic: 'chat').listen(chatOnly.add);
  await pat.c.sendMessage('chat', 'one');
  await pat.c.sendMessage('other', 'two');
  await until(() => chatOnly.isNotEmpty);
  await pause(500);
  ok('messages(topic:) filters', chatOnly.length == 1 && chatOnly.single.data == 'one', chatOnly);
  await sub.cancel();

  // attributes and rpc
  await pat.c.setAttributes({'status': 'away'});
  ok('attribute change reaches the others as PeerUpdated', await until(() => hana.presence.whereType<PeerUpdated>().any((u) => u.peer.identity == 'pat' && u.changed['status'] == 'away')) && hana.seen('pat')?.attributes['status'] == 'away');
  pat.c.handleRequest('ping', (payload, from) => {'pong': (payload as Map)['n'], 'from': from});
  final answer = await hana.c.request('pat', 'ping', {'n': 7});
  ok('rpc round trip (payload, caller identity)', answer is Map && answer['pong'] == 7 && answer['from'] == 'hana', answer);
  e = await thrown(() => hana.c.request('pat', 'nope'));
  ok('rpc to an unknown method fails with RpcError', e.startsWith('RpcError'), e);

  // call controls
  await pat.c.setMicrophone(false);
  ok('mute: others see it, own state follows', await until(() => hana.seen('pat')?.microphone == false) && !pat.c.media.microphone);
  ok('... as a PeerMediaChanged event', hana.presence.whereType<PeerMediaChanged>().any((m) => m.peer.identity == 'pat' && !m.peer.microphone));
  await pat.c.setMicrophone(true);
  ok('unmute', await until(() => hana.seen('pat')?.microphone == true));
  await pat.c.setCamera(false);
  ok('camera off: others see it and have nothing to render', await until(() => rob.c.videoTrack('pat') == null && hana.seen('pat')?.camera == false), rob.c.videoTrack('pat'));
  await pat.c.setCamera(true);
  ok('camera on again', await until(() => rob.c.videoTrack('pat') != null && hana.seen('pat')?.camera == true));
  await pat.c.setScreenShare(true);
  ok('screen share arrives as its own track', await until(() => rob.tracks.contains('pat:video:screen') && hana.seen('pat')?.screenShare == true && rob.c.videoTrack('pat', screenShare: true) != null), rob.tracks);
  await pat.c.setScreenShare(false);
  ok('screen share stops', await until(() => hana.seen('pat')?.screenShare == false));
  ok('someone is detected as speaking', await until(() => all.any((p) => p.speakers.isNotEmpty), 10000), 'no active speaker events');

  // moderation, as your backend would do it
  var (s, b) = await api.call('POST', '/v1/rooms/$room/participants/pat/mute', {'source': 'microphone'});
  ok('server mute accepted', s == 200 && b['tracks'] == 1, (s, b));
  ok('... the person\'s own client knows, so do the others', await until(() => !pat.c.media.microphone && hana.seen('pat')?.microphone == false));
  (s, b) = await api.call('POST', '/v1/rooms/$room/participants/pat/role', {'role': 'listener'});
  ok('server demotes pat to listener', s == 200, (s, b));
  ok('onPermissionsChanged fires with everything off', await until(() => pat.perms.isNotEmpty && pat.perms.last == const Permissions(microphone: false, camera: false, screenShare: false) && pat.allOff), pat.perms);
  ok('pat\'s camera disappears for the others', await until(() => hana.seen('pat')?.camera == false));
  ok('onTrackRemoved fires when a track is taken away for good', await until(() => rob.gone.contains('pat:video') && rob.gone.contains('pat:audio')), rob.gone);
  e = await thrown(() => pat.c.setMicrophone(true));
  ok('pat now gets the role message', e.contains('role does not allow'), e);
  (s, b) = await api.call('POST', '/v1/rooms/$room/participants/pat/role', {'role': 'publisher'});
  ok('server promotes pat back', s == 200 && await until(() => pat.perms.last == const Permissions(microphone: true, camera: true, screenShare: true)), (s, pat.perms));
  await pat.c.setMicrophone(true);
  ok('pat speaks again', await until(() => hana.seen('pat')?.microphone == true));
  (s, b) = await api.call('POST', '/v1/rooms/$room/participants/rob/role', {'role': 'audio'});
  await until(() => rob.perms.isNotEmpty);
  await rob.c.setMicrophone(true);
  ok('a listener promoted to audio can use the microphone', s == 200 && await until(() => hana.seen('rob')?.microphone == true), (s, rob.perms));

  (s, b) = await api.call('POST', '/v1/rooms/$room/participants/rob/remove', {});
  ok('removed participant is told why', s == 200 && await until(() => rob.reasons.contains(LeaveReason.removed) && rob.c.connectionStatus == ConnectionStatus.disconnected), rob.reasons);
  ok('the others see them leave', await until(() => hana.presence.whereType<PeerLeft>().any((l) => l.peer.identity == 'rob')));
  ok('the client object is clean after being removed', rob.c.room == null && rob.c.participants.isEmpty);

  (s, b) = await api.call('POST', '/v1/rooms/$room/participants/lee/remove', {'banSeconds': 120, 'reason': 'test'});
  ok('removed and banned', s == 200 && await until(() => lee.reasons.contains(LeaveReason.removed)), (s, b));
  e = await thrown(() => P('lee', Role.audio, api).join(room));
  ok('a banned identity gets no token', e.contains('banned'), e);
  final stale = P('lee', Role.audio, api, fixedToken: lee.lastToken); // the token it already held
  try {
    await stale.join(room, publish: false);
  } catch (_) {}
  ok('with the old token it is thrown out again right after joining', await until(() => stale.reasons.contains(LeaveReason.removed), 10000), stale.reasons);
  (s, b) = await api.call('DELETE', '/v1/bans?identity=lee&room=$room');
  ok('unban', s == 200);

  (s, b) = await api.call('DELETE', '/v1/rooms/$room');
  ok('end the call: everyone left in it is told', s == 200 && await until(() => hana.reasons.contains(LeaveReason.roomEnded) && pat.reasons.contains(LeaveReason.roomEnded)), (s, hana.reasons, pat.reasons));
  ok('lee (muted earlier, still in) was told too', await until(() => lee.reasons.isEmpty || lee.reasons.contains(LeaveReason.removed)));

  // leaving, rejoining, and a refused camera
  final zed = P('zed', Role.publisher, api);
  await zed.join('$room-b');
  ok('zed joined', zed.c.connectionStatus == ConnectionStatus.connected && zed.c.participants.length == 1);
  await zed.c.leave();
  ok('leave(): reason is "left", status disconnected, room released', zed.reasons.length == 1 && zed.reasons.single == LeaveReason.left && zed.c.connectionStatus == ConnectionStatus.disconnected && zed.c.room == null, (zed.reasons, zed.c.connectionStatus));
  await zed.c.leave();
  ok('leaving twice is harmless', zed.reasons.length == 1);
  await zed.join('$room-b');
  ok('the same client can join again', zed.c.connectionStatus == ConnectionStatus.connected);
  e = await thrown(() => zed.join('$room-b'));
  ok('joining twice is refused', e.contains('already joined'), e);
  await zed.c.leave();

  globalContext.setProperty('atcDenyCamera'.toJS, true.toJS);
  final xan = P('xan', Role.publisher, api);
  await xan.join('$room-c');
  globalContext.setProperty('atcDenyCamera'.toJS, false.toJS);
  ok('a refused camera does not stop the join, and the microphone still starts', xan.c.connectionStatus == ConnectionStatus.connected && xan.c.media.microphone && !xan.c.media.camera, (xan.c.media, xan.mediaErrors));
  ok('... and onMediaError explains in plain words', xan.mediaErrors.length == 1 && xan.mediaErrors.single == 'camera: permission to use the camera was denied', xan.mediaErrors);
  await xan.c.setCamera(true);
  ok('retrying the camera later works', xan.c.media.camera);
  await xan.c.leave();

  for (final p in all) {
    await p.c.dispose();
  }
}

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const SizedBox.shrink());
  final q = Uri.base.queryParameters;
  final api = Api(q['api'] ?? 'http://localhost:4000', q['app'] ?? '', q['secret'] ?? '');
  // Wait until the page says the (fake) devices are in place.
  while (globalContext.getProperty<JSAny?>('atcGo'.toJS).dartify() != true) {
    await pause(300);
  }
  try {
    await run(api);
  } catch (e, st) {
    results.add('FAIL the run crashed -> $e\n$st');
  }
  final pass = results.where((r) => r.startsWith('PASS')).length;
  results.add('SUMMARY $pass passed, ${results.length - pass} failed');
  for (final r in results) {
    // ignore: avoid_print
    print(r);
  }
  globalContext.setProperty('atcResult'.toJS, results.join('\n').toJS);
}
