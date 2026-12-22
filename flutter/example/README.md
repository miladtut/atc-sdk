# atc_sdk example

A small call app: lobby, tiles with video and a speaking highlight, microphone / camera / screen-share buttons, chat (`@name message` for a private one),
and clear messages when you are removed or the call is ended.

```
flutter create --platforms=android,ios .     # once, to add the mobile folders (see "Platform setup" in ../README.md)
flutter run --dart-define=TOKEN_URL=https://your-backend.example.com/atc-token
```
`TOKEN_URL` must be YOUR backend (it holds the project secret and calls `POST /v1/token`). In the ATC platform repository the dev server of `demo/` plays that role
(`http://localhost:5273/api/token`, the default), which is why the app works out of the box next to `npm run dev:demo`.

`lib/selftest.dart` is not an example: it is the end-to-end test harness (see "What has been tested" in ../README.md). It calls server APIs with a test project's secret, never do that in an app.
