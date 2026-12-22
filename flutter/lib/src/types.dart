import 'package:livekit_client/livekit_client.dart' show DisconnectReason;

/// What a participant may publish. Billing follows what a participant *receives* (Agora's model), but the role picks the
/// rate card:
///  * [listener]: subscribe only, billed at the cheaper broadcast-audience ratios
///  * [audio]: may publish a microphone
///  * [publisher]: may also publish a camera and a screen share (default)
enum Role {
  listener,
  audio,
  publisher;

  /// The value your backend sends to `POST /v1/token` as `role`.
  String get wire => name;
}

/// What can be switched on and off during a call.
enum MediaKind { microphone, camera, screenShare }

enum DeviceKind { audioInput, videoInput, audioOutput }

/// A camera, microphone or speaker on this device.
class DeviceInfo {
  const DeviceInfo(this.deviceId, this.label);
  final String deviceId;
  final String label;

  @override
  String toString() => 'DeviceInfo($deviceId, $label)';
}

/// The control plane's answer to `POST /v1/token`; return it from your backend as it is.
class TokenResponse {
  const TokenResponse({required this.token, required this.url, this.identityPrefix});

  final String token;
  final String url;

  /// `"<projectId>:"`. Every identity and room name in LiveKit starts with it; the SDK strips it for you.
  final String? identityPrefix;

  factory TokenResponse.fromJson(Map<String, dynamic> json) {
    final token = json['token'], url = json['url'], prefix = json['identityPrefix'];
    if (token is! String || url is! String) {
      throw const AtcException('the token response needs "token" and "url" (return what POST /v1/token answered)');
    }
    return TokenResponse(token: token, url: url, identityPrefix: prefix is String ? prefix : null);
  }
}

/// Fetches a join token from YOUR backend, which calls `POST /v1/token` with the project secret and forwards [role].
/// Never put the secret in the app.
typedef GetToken = Future<TokenResponse> Function(String room, String identity, String? name, Role role);

/// Anything this SDK refuses or cannot do, with a sentence an app can show.
class AtcException implements Exception {
  const AtcException(this.message, {this.cause});
  final String message;
  final Object? cause;

  @override
  String toString() => message;
}

/// Which of the media controls the client may use right now. It changes when your backend changes your role.
class Permissions {
  const Permissions({required this.microphone, required this.camera, required this.screenShare});

  final bool microphone;
  final bool camera;
  final bool screenShare;

  bool operator [](MediaKind kind) => switch (kind) {
        MediaKind.microphone => microphone,
        MediaKind.camera => camera,
        MediaKind.screenShare => screenShare,
      };

  @override
  bool operator ==(Object other) => other is Permissions && other.microphone == microphone && other.camera == camera && other.screenShare == screenShare;

  @override
  int get hashCode => Object.hash(microphone, camera, screenShare);

  @override
  String toString() => 'Permissions(microphone: $microphone, camera: $camera, screenShare: $screenShare)';
}

// LiveKit's TrackSource numbers (the same as the web SDK's SOURCE_ID).
const _sourceCamera = 1, _sourceMicrophone = 2, _sourceScreenShare = 3;

/// What a participant's LiveKit permission allows. `canPublishSources` empty means every source (when `canPublish` is true).
Permissions permissionsFrom({required bool canPublish, required Iterable<int> sources}) {
  if (!canPublish) return const Permissions(microphone: false, camera: false, screenShare: false);
  final only = sources.toList();
  bool allows(int s) => only.isEmpty || only.contains(s);
  return Permissions(microphone: allows(_sourceMicrophone), camera: allows(_sourceCamera), screenShare: allows(_sourceScreenShare));
}

/// A participant of the room, as the rest of the room sees them. Attributes are set by the participant themselves:
/// never trust them for authorisation.
class Peer {
  const Peer({
    required this.identity,
    required this.name,
    required this.attributes,
    required this.isLocal,
    required this.microphone,
    required this.camera,
    required this.screenShare,
    required this.speaking,
  });

  final String identity;
  final String name;
  final Map<String, String> attributes;
  final bool isLocal;

  /// Microphone published and not muted.
  final bool microphone;

  /// Camera published and not muted.
  final bool camera;
  final bool screenShare;

  /// Is talking right now (see [AtcClient.onActiveSpeakers]).
  final bool speaking;

  @override
  String toString() => 'Peer($identity, mic: $microphone, camera: $camera, screen: $screenShare)';
}

/// A message received in the room.
class Message {
  const Message({required this.from, required this.topic, required this.data, required this.at});

  /// The sender's identity, set by the server so it cannot be forged; null when it came from your backend.
  final String? from;
  final String topic;

  /// What the sender passed to `sendMessage` (any JSON value). A [String] if the sender was not using an ATC SDK.
  final Object? data;

  /// When it arrived here (local clock).
  final DateTime at;

  @override
  String toString() => 'Message($from, $topic, $data)';
}

sealed class PresenceEvent {
  const PresenceEvent(this.peer);
  final Peer peer;
}

class PeerJoined extends PresenceEvent {
  const PeerJoined(super.peer);
}

class PeerLeft extends PresenceEvent {
  const PeerLeft(super.peer);
}

/// Their name or attributes changed ([changed] has the new values).
class PeerUpdated extends PresenceEvent {
  const PeerUpdated(super.peer, this.changed);
  final Map<String, String> changed;
}

/// Their microphone / camera / screen share was turned on or off, muted or unmuted.
class PeerMediaChanged extends PresenceEvent {
  const PeerMediaChanged(super.peer);
}

enum ConnectionStatus { connecting, connected, reconnecting, disconnected }

/// Why you are no longer in the call (see [AtcClient.onDisconnected]):
///  * [left]: you called `leave()`
///  * [removed]: your backend (or a moderator) removed you; a banned person who rejoins is removed again
///  * [roomEnded]: your backend ended the call for everyone
///  * [duplicateIdentity]: the same identity joined from somewhere else
///  * [serverShutdown]: the media server is going away
///  * [connectionLost]: anything else, usually the network; joining again is reasonable
enum LeaveReason { left, removed, roomEnded, duplicateIdentity, serverShutdown, connectionLost }

LeaveReason leaveReasonFrom(DisconnectReason? reason) => switch (reason) {
      DisconnectReason.clientInitiated => LeaveReason.left,
      DisconnectReason.participantRemoved => LeaveReason.removed,
      DisconnectReason.roomDeleted => LeaveReason.roomEnded,
      DisconnectReason.duplicateIdentity => LeaveReason.duplicateIdentity,
      DisconnectReason.serverShutdown => LeaveReason.serverShutdown,
      _ => LeaveReason.connectionLost,
    };

/// What you are publishing right now.
class MediaState {
  const MediaState({required this.microphone, required this.camera, required this.screenShare});
  final bool microphone;
  final bool camera;
  final bool screenShare;

  @override
  String toString() => 'MediaState(microphone: $microphone, camera: $camera, screenShare: $screenShare)';
}
