import 'dart:async';
import 'dart:convert';

import 'package:atc_sdk/atc_sdk.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

/// Where YOUR backend hands out tokens. In production this is your own server (it holds the project secret and calls
/// `POST /v1/token`); never put the secret in the app. For the demo: `flutter run --dart-define=TOKEN_URL=https://...`.
const tokenUrl = String.fromEnvironment('TOKEN_URL', defaultValue: 'http://localhost:5273/api/token');

Future<TokenResponse> fetchToken(String room, String identity, String? name, Role role) async {
  final r = await http.post(
    Uri.parse(tokenUrl),
    headers: {'content-type': 'application/json'},
    body: jsonEncode({'room': room, 'identity': identity, 'name': name, 'role': role.wire}),
  );
  final body = jsonDecode(r.body);
  if (r.statusCode != 200) throw AtcException((body is Map ? body['error'] : null)?.toString() ?? 'token request failed (${r.statusCode})');
  return TokenResponse.fromJson(body as Map<String, dynamic>);
}

void main() => runApp(const MaterialApp(debugShowCheckedModeBanner: false, home: CallApp()));

class CallApp extends StatefulWidget {
  const CallApp({super.key});

  @override
  State<CallApp> createState() => _CallAppState();
}

class _CallAppState extends State<CallApp> {
  final client = AtcClient(getToken: fetchToken);
  final room = TextEditingController(text: 'lobby');
  final name = TextEditingController(text: 'user-${DateTime.now().millisecondsSinceEpoch % 10000}');
  final text = TextEditingController();
  final log = <String>[];
  final subs = <StreamSubscription<Object?>>[];
  Role role = Role.publisher;
  bool inCall = false;
  String? notice;

  @override
  void initState() {
    super.initState();
    void refresh(Object? _) {
      if (mounted) setState(() {});
    }

    subs.addAll([
      client.onPresence.listen((e) {
        if (e is PeerJoined) say('${e.peer.name} joined');
        if (e is PeerLeft) say('${e.peer.name} left');
        refresh(e);
      }),
      client.onTrack.listen(refresh),
      client.onTrackRemoved.listen(refresh),
      client.onActiveSpeakers.listen(refresh),
      client.onAudioBlocked.listen(refresh),
      client.onState.listen(refresh),
      client.onPermissionsChanged.listen((p) {
        say(p.microphone ? 'You can now speak.' : 'You can no longer speak.');
        refresh(p);
      }),
      // Being sent away is not the same as leaving: say why, and only suggest joining again when that makes sense.
      client.onDisconnected.listen((why) {
        if (why == LeaveReason.left) return;
        setState(() {
          inCall = false;
          log.clear();
          notice = switch (why) {
            LeaveReason.removed => 'You were removed from the call.',
            LeaveReason.roomEnded => 'The call was ended.',
            LeaveReason.duplicateIdentity => 'You joined from somewhere else, so this session was closed.',
            LeaveReason.serverShutdown => 'The server is restarting. Please join again in a moment.',
            _ => 'The connection was lost. Please join again.',
          };
        });
      }),
      client.messages().listen((m) {
        say('${m.from ?? 'server'}: ${m.data is String ? m.data : jsonEncode(m.data)}');
        refresh(m);
      }),
    ]);
  }

  @override
  void dispose() {
    for (final s in subs) {
      s.cancel();
    }
    unawaited(client.dispose());
    super.dispose();
  }

  void say(String line) => log.add(line);

  Future<void> join() async {
    setState(() => notice = null);
    try {
      await client.join(JoinOptions(
        room: room.text,
        identity: '${name.text}-${DateTime.now().millisecondsSinceEpoch % 100000}',
        name: name.text,
        role: role,
        // Joining still works when the camera or microphone cannot start; tell the person why.
        onMediaError: (kind, err) => setState(() => notice = '${kind.name}: ${err.message}. You can still listen and chat.'),
      ));
      setState(() => inCall = true);
    } catch (e) {
      setState(() => notice = e.toString());
    }
  }

  Future<void> toggle(MediaKind kind) async {
    final on = switch (kind) {
      MediaKind.microphone => client.media.microphone,
      MediaKind.camera => client.media.camera,
      MediaKind.screenShare => client.media.screenShare,
    };
    try {
      switch (kind) {
        case MediaKind.microphone:
          await client.setMicrophone(!on);
        case MediaKind.camera:
          await client.setCamera(!on);
        case MediaKind.screenShare:
          await client.setScreenShare(!on);
      }
      setState(() => notice = null);
    } on AtcException catch (e) {
      setState(() => notice = e.message);
    }
  }

  Future<void> send() async {
    final t = text.text.trim();
    if (t.isEmpty) return;
    text.clear();
    final dm = RegExp(r'^@(\S+)\s+(.+)$').firstMatch(t);
    try {
      if (dm != null) {
        final target = client.participants.where((p) => !p.isLocal && p.name == dm.group(1)).firstOrNull;
        if (target == null) return setState(() => say('no participant named ${dm.group(1)}'));
        await client.sendMessage('dm', dm.group(2), to: [target.identity]);
        setState(() => say('(private to ${dm.group(1)}) ${dm.group(2)}'));
      } else {
        await client.sendMessage('chat', t);
        setState(() => say('you: $t')); // messages are not echoed back to the sender
      }
    } on AtcException catch (e) {
      setState(() => say(e.message));
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('ATC call'), actions: [Padding(padding: const EdgeInsets.all(16), child: Text(client.connectionStatus.name))]),
        body: inCall ? callView() : lobby(),
      );

  Widget lobby() => Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 360),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              TextField(controller: room, decoration: const InputDecoration(labelText: 'Room')),
              TextField(controller: name, decoration: const InputDecoration(labelText: 'Your name')),
              const SizedBox(height: 8),
              DropdownButton<Role>(
                value: role,
                isExpanded: true,
                items: const [
                  DropdownMenuItem(value: Role.publisher, child: Text('Camera + mic')),
                  DropdownMenuItem(value: Role.audio, child: Text('Mic only')),
                  DropdownMenuItem(value: Role.listener, child: Text('Listen only')),
                ],
                onChanged: (r) => setState(() => role = r!),
              ),
              const SizedBox(height: 8),
              FilledButton(onPressed: join, child: const Text('Join')),
              if (notice != null) Padding(padding: const EdgeInsets.only(top: 12), child: Text(notice!, style: const TextStyle(color: Colors.red))),
            ]),
          ),
        ),
      );

  Widget tile(String title, Peer? peer, VideoTrack? video) => Container(
        decoration: BoxDecoration(
          color: Colors.black87,
          border: Border.all(color: peer?.speaking == true ? Colors.greenAccent : Colors.transparent, width: 3),
        ),
        child: Stack(fit: StackFit.expand, children: [
          if (video != null) VideoTrackRenderer(video) else Center(child: Text(title.isEmpty ? '?' : title[0].toUpperCase(), style: const TextStyle(color: Colors.white, fontSize: 40))),
          Positioned(left: 6, bottom: 4, child: Text('$title${peer != null && !peer.microphone ? '  (mic off)' : ''}', style: const TextStyle(color: Colors.white))),
        ]),
      );

  Widget callView() {
    final people = client.participants;
    final tiles = <Widget>[
      for (final p in people) tile(p.isLocal ? '${p.name} (you)' : p.name, p, p.camera ? client.videoTrack(p.identity) : null),
      for (final p in people)
        if (p.screenShare) tile('${p.name} (screen)', null, client.videoTrack(p.identity, screenShare: true)),
    ];
    final perm = client.permissions;
    final m = client.media;
    Widget button(IconData on, IconData off, bool active, MediaKind kind) => IconButton.filledTonal(
          onPressed: perm[kind] ? () => toggle(kind) : null, // a listener can publish nothing, an audio-only role no camera
          icon: Icon(active ? on : off),
        );
    return Column(children: [
      Expanded(flex: 3, child: GridView.count(crossAxisCount: tiles.length > 2 ? 3 : 2, children: tiles)),
      if (notice != null) Padding(padding: const EdgeInsets.all(4), child: Text(notice!, style: const TextStyle(color: Colors.red))),
      Row(mainAxisAlignment: MainAxisAlignment.center, children: [
        button(Icons.mic, Icons.mic_off, m.microphone, MediaKind.microphone),
        button(Icons.videocam, Icons.videocam_off, m.camera, MediaKind.camera),
        button(Icons.stop_screen_share, Icons.screen_share, m.screenShare, MediaKind.screenShare),
        if (client.audioBlocked) TextButton(onPressed: client.startAudio, child: const Text('Tap to hear')),
        IconButton.filled(
          style: IconButton.styleFrom(backgroundColor: Colors.red),
          onPressed: () async {
            await client.leave();
            setState(() {
              inCall = false;
              log.clear();
            });
          },
          icon: const Icon(Icons.call_end),
        ),
      ]),
      Expanded(flex: 2, child: ListView(children: [for (final l in log) ListTile(dense: true, title: Text(l))])),
      Padding(
        padding: const EdgeInsets.all(8),
        child: Row(children: [
          Expanded(child: TextField(controller: text, onSubmitted: (_) => send(), decoration: const InputDecoration(hintText: 'Message, or @name message'))),
          IconButton(onPressed: send, icon: const Icon(Icons.send)),
        ]),
      ),
    ]);
  }
}
