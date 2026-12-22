# ATC SDK

Client libraries for **ATC**, a real-time communication platform: voice calls, video calls, chat, presence and
request/response, on top of [LiveKit](https://livekit.io). You build the screens; ATC carries the audio, the video and the
messages, and tells your server what happened.

| Folder | Package | For |
|---|---|---|
| [`js/`](js) | `@atc/sdk` | Web apps (TypeScript / JavaScript) |
| [`flutter/`](flutter) | `atc_sdk` | Flutter apps (Android, iOS, web, desktop) |

Both packages have the same concepts: roles (`listener`, `audio`, `publisher`), presence, attributes, chat, request/response,
call controls, and the moderation events a client can see (removed, banned, call ended, role changed). A Flutter app and a web
app can be in the same call and chat with each other.

## How an app connects
Your app never holds the project secret. Your own backend asks the ATC API for a short-lived **join token**
(`POST /v1/token` with `x-app-id` / `x-app-secret`), decides the identity and role from *its own* logged-in user, and hands the
token to the app. The app then joins the call with the SDK. The backend guide, the REST reference, webhooks and moderation are
documented under `/docs` on your ATC deployment's console.

## Status
Version 0.3.0. **Not yet published** on npm or pub.dev, so install from source:

```bash
# Web
cd js
npm install
npm run build
npm pack                      # creates atc-sdk-0.3.0.tgz
# in your app:  npm install /path/to/atc-sdk-0.3.0.tgz
```

```yaml
# Flutter (pubspec.yaml)
dependencies:
  atc_sdk:
    git:
      url: https://github.com/miladtut/atc-sdk.git
      path: flutter
```

Each folder has its own README with the full guide. Tested so far: the web SDK in real browsers and the Flutter package
(27 unit tests, and a 66-check end-to-end run as a Flutter web app) against a real LiveKit server. Not tested yet: Android,
iOS and desktop builds with real cameras and microphones.

## License
[Apache License 2.0](LICENSE). Copyright 2026 mss. See [NOTICE](NOTICE).

This repository contains the client libraries only. Using the ATC service needs an account and project keys from an ATC
deployment.
