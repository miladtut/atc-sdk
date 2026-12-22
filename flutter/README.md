# atc_sdk (Flutter)

Voice and video calls, presence, chat and request/response for Flutter apps, on top of [`livekit_client`](https://pub.dev/packages/livekit_client)
and the ATC control plane. It is the Dart twin of the web package `@atc/sdk`: same concepts, same roles, same message format, with
Dart streams instead of callbacks. A Flutter app and a web app can be in the same call and chat with each other.

Not published on pub.dev yet. Use it as a git dependency (or from a local path while developing):

```yaml
dependencies:
  atc_sdk:
    git:
      url: https://github.com/miladtut/atc-sdk.git
      path: flutter
    # or, from a local checkout:  path: ../atc-sdk/flutter
```

## 1. Your backend hands out join tokens
The app never holds the project secret. Your backend calls `POST /v1/token` with `x-app-id` / `x-app-secret` and the app asks *your*
backend (see the ATC documentation and [the web package's README](https://github.com/miladtut/atc-sdk/blob/main/js/README.md), section 2). Decide `identity` and `role` on your server from the signed-in user, not from
what the app sends. Return the control plane's answer as it is: `{ token, url, identityPrefix }`.

## 2. The app
```dart
import 'package:atc_sdk/atc_sdk.dart';

final client = AtcClient(
  getToken: (room, identity, name, role) async {
    final r = await http.post(Uri.parse('https://your-backend.example.com/atc-token'),
        headers: {'content-type': 'application/json'},
        body: jsonEncode({'room': room, 'name': name, 'role': role.wire}));   // identity comes from your own session
    return TokenResponse.fromJson(jsonDecode(r.body));
  },
);

// everything you want to react to (listen before or after joining; streams survive leave() / join())
client.onPresence.listen((e) => setState(() {}));          // PeerJoined / PeerLeft / PeerUpdated / PeerMediaChanged
client.onTrack.listen((t) => setState(() {}));             // a remote track is ready: render with VideoTrackRenderer
client.onActiveSpeakers.listen((peers) => highlight(peers));
client.messages(topic: 'chat').listen((m) => showChat(m.from, m.data));
client.onState.listen(showStatus);                         // connecting | connected | reconnecting | disconnected
client.onDisconnected.listen(showEnded);                   // left | removed | roomEnded | duplicateIdentity | serverShutdown | connectionLost
client.onPermissionsChanged.listen(updateButtons);         // your backend changed your role during the call

await client.join(JoinOptions(
  room: 'lobby', identity: 'alice', role: Role.publisher,  // identity/role must match what your backend allowed
  onMediaError: (kind, err) => toast('${kind.name}: ${err.message}'), // camera or mic refused / missing: you are still in the call
));

// controls
await client.setMicrophone(false);
await client.setCamera(true);
await client.setScreenShare(true);
client.media;                       // MediaState(microphone, camera, screenShare) as you are publishing now
client.canPublish(MediaKind.camera); // false for audio and listener roles: disable that button
await client.listDevices(DeviceKind.audioInput);
await client.selectDevice(DeviceKind.videoInput, id);

// people, video, chat
for (final p in client.participants) { /* Peer: identity, name, microphone, camera, screenShare, speaking, attributes */ }
final track = client.videoTrack('bob');                    // VideoTrack? -> VideoTrackRenderer(track)
await client.sendMessage('chat', {'text': 'hi'});          // everyone
await client.sendMessage('dm', 'psst', to: ['bob']);       // one person
await client.setAttributes({'status': 'away'});            // visible to the call (display only, not trustworthy)
client.handleRequest('ping', (payload, from) => {'pong': payload});
final answer = await client.request('bob', 'ping', {'n': 1});

await client.leave();
```
Remote audio plays by itself. A complete small app is in [`example/`](example/lib/main.dart).

## 3. Moderation, from the app's point of view
Your *backend* removes, bans, mutes and changes roles (see "Moderation" in the ATC documentation, `/docs` on your console). The app only needs to react:
* `onDisconnected` says why you are out. `removed` (kicked or banned) and `roomEnded` should not auto-rejoin; `connectionLost` and `serverShutdown` can.
* `onPermissionsChanged` fires when your role changes (a listener became a speaker or the opposite). Tracks you may no longer publish stop by themselves.
* A host mute turns your microphone off; `Peer.microphone` / `client.media` follow. You can unmute yourself unless your role was changed.

## 4. Platform setup (same as `livekit_client`)
* **Android:** permissions `CAMERA`, `RECORD_AUDIO`, `ACCESS_NETWORK_STATE`, `CHANGE_NETWORK_STATE`, `MODIFY_AUDIO_SETTINGS`, `BLUETOOTH` (max SDK 30), `BLUETOOTH_CONNECT`, `BLUETOOTH_ADMIN` (max SDK 30) in `AndroidManifest.xml`. Screen sharing needs a foreground service.
* **iOS:** `NSCameraUsageDescription` and `NSMicrophoneUsageDescription` in `Info.plist`; add `UIBackgroundModes: audio` to keep a call alive in the background; deployment target 12.1 or later. Screen sharing from other apps needs a broadcast extension.
* **Web:** nothing to do; browsers block sound until the person taps something (`client.audioBlocked`, `client.startAudio()`). The token backend must allow your app's origin (CORS).
* **Windows / macOS / Linux:** supported by `livekit_client`.
Details: the [livekit_client README](https://pub.dev/packages/livekit_client).

## 5. Differences from the web SDK
* Streams instead of callbacks: `onPresence`, `messages()`, `onState`, ... are broadcast streams.
* Rendering: `client.videoTrack(identity)` returns a track for `VideoTrackRenderer`; there is nothing to `attach()`.
* `Message` has no `reliable` flag (LiveKit's Dart SDK does not report how a packet arrived).
* A camera that was switched off keeps its track but is muted: `videoTrack()` returns null for it, and `Peer.camera` is false.
* `request` waits at least 8 seconds for an answer (a LiveKit Flutter limit).

## 6. What has been tested
* `flutter test`: 27 unit tests (message envelope, size limits, identity prefix, roles and permissions, disconnect reasons, device-error wording, token parsing, client state before joining).
* `example/lib/selftest.dart`, run as a Flutter **web** app in a browser against a real LiveKit server and the ATC API (synthetic camera, microphone and screen): 66 checks. Joining with each role, video and audio arriving, identities without the prefix,
  mute / unmute / camera / screen share seen by others, device lists, chat (everyone, private, lossy, from your backend), size and topic refusals,
  attributes, request/response (and an unknown method), server mute, role changes both ways with `onPermissionsChanged`, being removed, banned (also with an old token) and the call being ended,
  `leave()` and re-joining, a refused camera with `onMediaError`.
* **Not tested:** Android, iOS and desktop builds, real cameras and microphones, screen sharing on mobile, background audio, Bluetooth routing.
  Those parts are `livekit_client`'s and the platform's, but run the example on your devices before shipping.

Re-run the self-test: start the ATC server and LiveKit locally, create a throw-away project, then
```
cd example && flutter build web --target lib/selftest.dart
# serve build/web, open it with ?api=http://localhost:4000&app=<appId>&secret=<secret>,
# make fake or real devices available, set window.atcGo = true, read window.atcResult
```

## 7. License
Apache License 2.0, see [LICENSE](LICENSE) and [NOTICE](NOTICE). Copyright 2026 mss.
