# @atc/sdk

Web SDK for ATC: voice and video calls, text messages, presence and request/response, on top of LiveKit.
Everything below has been exercised in real browsers against a real LiveKit server (a complete call screen takes about 200 lines).

## 1. Install
```bash
npm install @atc/sdk                      # once published; until then: npm install ./atc-sdk-<version>.tgz (the file you were given, or `npm pack` of this folder)
```

## 2. Your backend hands out join tokens
The project secret never leaves your server. **Decide the identity and the role on the server from your own logged-in user**; never take them from the request body, or anyone could join as someone else.
```js
// Node / Express
app.post("/api/token", requireLogin, async (req, res) => {
  const r = await fetch("https://api.example.com/v1/token", {
    method: "POST",
    headers: { "content-type": "application/json", "x-app-id": process.env.ATC_APP_ID, "x-app-secret": process.env.ATC_APP_SECRET },
    body: JSON.stringify({
      room: req.body.room,                 // check that this user may join this room
      identity: req.user.id,               // who they are
      name: req.user.displayName,
      role: req.user.canPublish ? "publisher" : "listener",   // "publisher" | "audio" | "listener"
    }),
  });
  res.status(r.status).json(await r.json());   // { token, url, identityPrefix } or an error
});
```
Errors you may get: `401` bad credentials, `402 quota_exceeded` (free minutes used up), `403 account_suspended`, `403 banned` (that identity was banned from the room), `429` slow down.

## 3. Your web app
```ts
import { AtcClient, Track } from "@atc/sdk";

const client = new AtcClient({
  getToken: async (room, identity, name, role) =>
    (await fetch("/api/token", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ room }) })).json(),
});

// everything you want to react to (register before or after joining)
client.onPresence((e) => render(client.participants));        // join / leave / update / media (mic, camera, screen changes)
client.onActiveSpeakers((peers) => highlight(peers));
client.onMessage("chat", (m) => showChat(m.from, m.data));
client.onState((s) => showStatus(s));                          // connecting | connected | reconnecting | disconnected
client.onDisconnected((why) => showEnded(why));                // you are out: "left" | "removed" | "room_ended" | "duplicate_identity" | "server_shutdown" | "connection_lost"
client.onPermissionsChanged((can) => updateButtons(can));      // your backend changed your role: { microphone, camera, screenShare }
client.onAudioBlocked((blocked) => unlockButton.hidden = !blocked);   // browsers block sound until a click: call client.startAudio() from that click

await client.join({
  room: "lobby", identity: "alice", role: "publisher",         // identity/role must match what your backend allowed
  onMediaError: (kind, err) => toast(`${kind}: ${err.message}`), // camera or mic refused / missing: you are still in the call
  onTrack: (track, from) => {                                   // someone's audio or video arrived
    const el = track.attach();                                  // <audio> or <video> element
    place(el, from.identity, track.source);                     // Track.Source.Camera or Track.Source.ScreenShare for video
  },
  onTrackRemoved: (track) => track.detach().forEach((e) => e.remove()),
});

// controls
await client.setMicrophone(false);        // mute (unpublishes and releases the device)
await client.setCamera(true);
await client.setScreenShare(true);
client.media;                             // { microphone, camera, screenShare } as you are publishing now
client.canPublish("camera");              // false for "audio" and "listener" tokens: disable that button
client.permissions;                       // all three at once; follows role changes made from your backend during the call
await client.listDevices("audioinput");   // also "videoinput", "audiooutput"
await client.selectDevice("videoinput", id);

// people and chat
client.participants;                      // [{ identity, name, microphone, camera, screenShare, speaking, attributes, isLocal }]
await client.sendMessage("chat", { text: "hi" });                // to everyone
await client.sendMessage("dm", "psst", { to: "bob" });           // to one person
await client.setAttributes({ status: "away" });                  // visible to the whole room (not trustworthy: display only)
await client.request("bob", "ping", { n: 1 });                   // request / response, answered by bob's client.handleRequest("ping", fn)

await client.leave();
```
- `join` never fails just because a camera is missing or permission was refused; `onMediaError` says which device and why (`permission to use the camera was denied`, `no camera was found`, ...). Retry later with `setCamera(true)`.
- Being sent away: `onDisconnected` says why. `removed` (kicked or banned) and `room_ended` should not auto-rejoin; `connection_lost` and `server_shutdown` can. If your backend moves someone between `listener`, `audio` and `publisher` (see Moderation in the ATC documentation), `onPermissionsChanged` fires and tracks they may no longer publish stop. A host mute stops the track; the person can unmute themselves.
- Mute buttons: a muted microphone is *unpublished* (no sound, no device in use). Others see `microphone: false` through `onPresence` (`type: "media"`).
- Messages are not stored and not sent to people who are offline; your backend keeps history if you need it. Limits: ~15 KB reliable / ~1.3 KB lossy.

## 4. iOS, Android, Flutter, React Native, Unity
This package is for the web. Native apps use LiveKit's official open-source SDKs with the same token: connect to the `url` from the token response using the `token`. Two things to know:
- **Identities carry a prefix.** The token response includes `identityPrefix` (`"<projectId>:"`); every participant identity and room name you see in a native SDK starts with it. Strip it to get your own identities back, and add it when you address someone (data messages, RPC).
- **Messages use a small envelope.** This SDK sends `{"atc":1,"d":<your JSON>}` (UTF-8) on a topic. Send and parse the same thing from native code to talk to web clients.
Roles behave the same: `listener` cannot publish, `audio` only the microphone.
- **Moderation shows up as standard LiveKit events.** Being kicked or banned is a disconnect with reason *participant removed*, a call ended by your backend is *room deleted*, a role change is the local participant's *permissions changed* event, and a host mute is your own track becoming muted. Map them to the same messages as `onDisconnected` / `onPermissionsChanged` above.
- **Flutter:** use [`atc_sdk`](https://github.com/miladtut/atc-sdk/tree/main/flutter), the Dart twin of this package (same roles, presence, chat, RPC, call controls and moderation events, on top of `livekit_client`). It handles the identity prefix and the message envelope for you.

## 5. From your backend
`POST /v1/messages` (send into a room), `GET /v1/rooms/:room/participants` (who is online), `GET /v1/rooms/:room/participants/:identity` (is this user online), and the moderation calls (remove / ban / mute / role / end room) use the same `x-app-id` / `x-app-secret`. Your server can also receive signed webhook events (joined, left, tracks, room started / finished): register an endpoint in the console. See the ATC documentation (`/docs` on your console).

## 6. What is billed
Connected minutes, converted to "standard minutes" (audio ×1, video from ×4 by the resolution a person *receives*; `listener` tokens get the cheaper audience ratios). Free: 10,000 standard minutes per month. The prices are set by the platform owner in the console.

## 7. License
Apache License 2.0, see [LICENSE](LICENSE) and [NOTICE](NOTICE). Copyright 2026 mss.
