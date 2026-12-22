## 0.3.0

First release, at feature parity with the web package `@atc/sdk` 0.3.0:

* `AtcClient.join` / `leave` with roles (`listener`, `audio`, `publisher`); a refused camera or microphone does not stop the join (`onMediaError`).
* Call controls: `setMicrophone`, `setCamera`, `setScreenShare`, `media`, `permissions` / `canPublish`, device lists and switching, `audioBlocked` / `startAudio`.
* Presence (`onPresence`, `participants`, `onActiveSpeakers`), attributes, chat messages (`sendMessage`, `messages()`), request / response (`handleRequest`, `request`).
* Moderation as seen by the client: `onDisconnected` (why you are out: removed, call ended, ...) and `onPermissionsChanged` (role changed by your backend).
* Identity prefix handling (`identityPrefix` from the token response) and the `{"atc":1,"d":...}` message envelope, compatible with the web SDK and `POST /v1/messages`.
