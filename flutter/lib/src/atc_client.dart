import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:livekit_client/livekit_client.dart' as lk;

import 'envelope.dart';
import 'identity.dart';
import 'types.dart';

/// What [AtcClient.join] needs.
class JoinOptions {
  const JoinOptions({
    required this.room,
    required this.identity,
    this.name,
    this.role = Role.publisher,
    this.publish = true,
    this.microphoneDeviceId,
    this.cameraDeviceId,
    this.onMediaError,
  });

  final String room;

  /// Must match what your backend allowed when it asked for the token.
  final String identity;
  final String? name;

  /// Decides what the token allows and what is switched on after joining.
  final Role role;

  /// Set false to join without switching the camera / microphone on (messaging-only apps, or to enable them later).
  final bool publish;

  /// Start with these devices (ids from [AtcClient.listDevices]). Default: the platform's defaults.
  final String? microphoneDeviceId;
  final String? cameraDeviceId;

  /// Called when the microphone or camera could not be started while joining (permission denied, no device).
  /// Joining still succeeds, so the person can listen and chat; they can retry with `setMicrophone` / `setCamera`.
  final void Function(MediaKind kind, AtcException error)? onMediaError;
}

/// A remote audio or video track is ready ([AtcClient.onTrack]). Video: show it with `VideoTrackRenderer(track as VideoTrack)`.
/// Audio plays by itself.
class RemoteTrackEvent {
  const RemoteTrackEvent({required this.track, required this.publication, required this.from});
  final lk.Track track;
  final lk.RemoteTrackPublication publication;
  final Peer from;

  bool get isVideo => track is lk.VideoTrack;
  bool get isAudio => track is lk.AudioTrack;
  bool get isScreenShare => publication.source == lk.TrackSource.screenShareVideo || publication.source == lk.TrackSource.screenShareAudio;
}

/// Answers a request from [AtcClient.request]; the return value (any JSON value) goes back to the caller.
typedef RequestHandler = FutureOr<Object?> Function(Object? payload, String from);

const _label = {MediaKind.microphone: 'microphone', MediaKind.camera: 'camera', MediaKind.screenShare: 'screen share'};

/// ATC for Flutter: a call (microphone, camera, screen share), presence, chat and RPC on top of LiveKit's `livekit_client`.
///
/// It mirrors the web package `@atc/sdk`, with Dart streams instead of callbacks. Streams are broadcast and survive
/// `leave()` / `join()`, so they can be listened to before the first join.
class AtcClient {
  AtcClient({required this.getToken});

  final GetToken getToken;

  lk.Room? _room;
  Future<void> Function()? _cancelListen; // stops listening to the room's events
  final IdentityMapper _ids = IdentityMapper();
  bool _leaving = false;
  ConnectionStatus _status = ConnectionStatus.disconnected;
  Permissions? _lastPermissions; // what the app was last told, so joining itself does not look like a role change
  final Map<String, RequestHandler> _handlers = {};

  final _presence = StreamController<PresenceEvent>.broadcast();
  final _speakers = StreamController<List<Peer>>.broadcast();
  final _messages = StreamController<Message>.broadcast();
  final _state = StreamController<ConnectionStatus>.broadcast();
  final _left = StreamController<LeaveReason>.broadcast();
  final _permissions = StreamController<Permissions>.broadcast();
  final _audioBlocked = StreamController<bool>.broadcast();
  final _tracks = StreamController<RemoteTrackEvent>.broadcast();
  final _tracksGone = StreamController<RemoteTrackEvent>.broadcast();

  /// The underlying LiveKit room, for anything this SDK does not wrap. Null when not joined.
  lk.Room? get room => _room;

  // ---- join / leave --------------------------------------------------------------------------------------------------
  Future<void> join(JoinOptions j) async {
    if (_room != null || _status == ConnectionStatus.connecting) throw const AtcException('already joined: call leave() first');
    _leaving = false;
    _ids.configure(myIdentity: j.identity);
    _setStatus(ConnectionStatus.connecting);

    final TokenResponse t;
    try {
      t = await getToken(j.room, j.identity, j.name, j.role);
    } catch (_) {
      _setStatus(ConnectionStatus.disconnected);
      rethrow;
    }
    _ids.configure(myIdentity: j.identity, prefix: t.identityPrefix);

    final room = lk.Room(
      roomOptions: lk.RoomOptions(
        adaptiveStream: true,
        dynacast: true,
        defaultAudioCaptureOptions: lk.AudioCaptureOptions(deviceId: j.microphoneDeviceId),
        defaultCameraCaptureOptions: lk.CameraCaptureOptions(deviceId: j.cameraDeviceId),
      ),
    );
    // Listen before connecting so nothing that arrives right after the handshake is lost.
    _cancelListen = room.events.listen((e) => _onEvent(room, e));
    try {
      await room.connect(t.url, t.token);
    } catch (_) {
      await _cancelListen?.call();
      _cancelListen = null;
      _setStatus(ConnectionStatus.disconnected);
      await room.dispose();
      rethrow;
    }
    _room = room;
    _ids.learnLocal(room.localParticipant!.identity);
    _setStatus(ConnectionStatus.connected);
    _lastPermissions = permissions;
    for (final e in _handlers.entries) {
      _register(room, e.key, e.value);
    }

    // Switch on what the role allows. A missing camera or a refused permission must not undo the join:
    // the person can still listen, talk with whatever works, and chat.
    if (j.publish && j.role != Role.listener) {
      void report(MediaKind kind, Object e) {
        final err = AtcException(mediaErrorMessage(e, _label[kind]!), cause: e);
        if (j.onMediaError != null) {
          j.onMediaError!(kind, err);
        } else {
          debugPrint('[atc] could not start the ${_label[kind]}: ${err.message}');
        }
      }

      final lp = room.localParticipant!;
      try {
        await lp.setMicrophoneEnabled(true);
      } catch (e) {
        report(MediaKind.microphone, e);
      }
      if (j.role == Role.publisher) {
        try {
          await lp.setCameraEnabled(true);
        } catch (e) {
          report(MediaKind.camera, e);
        }
      }
    }
  }

  /// Leaves the call. [onDisconnected] reports [LeaveReason.left].
  Future<void> leave() async {
    final room = _room;
    if (room == null) return;
    _leaving = true;
    await room.disconnect();
    // The room's own "disconnected" event is delivered asynchronously, after we stop listening: report it here.
    await _finish(room, LeaveReason.left);
  }

  /// Releases everything. Call it when the client is no longer needed (for example in a widget's `dispose`).
  Future<void> dispose() async {
    await leave();
    for (final c in [_presence, _speakers, _messages, _state, _left, _permissions, _audioBlocked, _tracks, _tracksGone]) {
      await c.close();
    }
  }

  // ---- call controls -------------------------------------------------------------------------------------------------
  /// Turns your microphone on or off (off = unpublished, the device is released). Throws [AtcException] if your role cannot
  /// publish it or the platform refuses.
  Future<void> setMicrophone(bool enabled) => _setMedia(MediaKind.microphone, enabled);

  /// Turns your camera on or off.
  Future<void> setCamera(bool enabled) => _setMedia(MediaKind.camera, enabled);

  /// Starts or stops sharing your screen. On Android this needs a foreground service (see livekit_client's setup guide).
  Future<void> setScreenShare(bool enabled) => _setMedia(MediaKind.screenShare, enabled);

  /// What you are publishing right now.
  MediaState get media {
    final lp = _room?.localParticipant;
    return MediaState(microphone: lp?.isMicrophoneEnabled() ?? false, camera: lp?.isCameraEnabled() ?? false, screenShare: lp?.isScreenShareEnabled() ?? false);
  }

  /// What you may switch on right now: all false for a [Role.listener], only the microphone for [Role.audio].
  /// Your backend can change it during the call (see [onPermissionsChanged]).
  Permissions get permissions {
    final lp = _room?.localParticipant;
    if (lp == null) return const Permissions(microphone: true, camera: true, screenShare: true);
    return permissionsFrom(canPublish: lp.permissions.canPublish, sources: lp.permissions.canPublishSources.map((s) => s.value));
  }

  /// Whether your token allows publishing this: disable that button when it is false.
  bool canPublish(MediaKind kind) => permissions[kind];

  /// The cameras, microphones or speakers on this device. Labels may be empty until the app has been given the
  /// microphone / camera permission.
  Future<List<DeviceInfo>> listDevices(DeviceKind kind) async {
    final all = await lk.Hardware.instance.enumerateDevices();
    return [for (final d in all) if (d.kind == _kindName(kind)) DeviceInfo(d.deviceId, d.label.isEmpty ? _kindName(kind) : d.label)];
  }

  /// Switches the device in use during the call.
  Future<void> selectDevice(DeviceKind kind, String deviceId) async {
    final room = _requireRoom();
    final all = await lk.Hardware.instance.enumerateDevices();
    final device = all.where((d) => d.kind == _kindName(kind) && d.deviceId == deviceId).firstOrNull;
    if (device == null) throw AtcException('no such ${_kindName(kind)}: $deviceId');
    switch (kind) {
      case DeviceKind.audioInput:
        await room.setAudioInputDevice(device);
      case DeviceKind.videoInput:
        await room.setVideoInputDevice(device);
      case DeviceKind.audioOutput:
        await room.setAudioOutputDevice(device);
    }
  }

  /// The id of the device in use, if any.
  String? activeDevice(DeviceKind kind) {
    final room = _room;
    if (room == null) return null;
    return switch (kind) {
      DeviceKind.audioInput => room.selectedAudioInputDeviceId,
      DeviceKind.videoInput => room.selectedVideoInputDeviceId,
      DeviceKind.audioOutput => room.selectedAudioOutputDeviceId,
    };
  }

  /// Browsers block sound until the person taps something: while this is true, show a button that calls [startAudio].
  bool get audioBlocked => _room != null && !_room!.canPlaybackAudio;
  Future<void> startAudio() => _requireRoom().startAudio();

  // ---- who is here ---------------------------------------------------------------------------------------------------
  /// Everyone in the call, you first.
  List<Peer> get participants {
    final room = _room;
    if (room == null) return const [];
    return [if (room.localParticipant != null) _peer(room.localParticipant!), for (final p in room.remoteParticipants.values) _peer(p)];
  }

  /// A video track to put on screen with `VideoTrackRenderer`, or null when that person has none right now (no camera, or it is off).
  lk.VideoTrack? videoTrack(String identity, {bool screenShare = false}) {
    final room = _room;
    if (room == null) return null;
    final full = _ids.full(identity);
    final lp = room.localParticipant;
    final lk.Participant? p = lp != null && lp.identity == full ? lp : room.remoteParticipants[full];
    final pub = p?.getTrackPublicationBySource(screenShare ? lk.TrackSource.screenShareVideo : lk.TrackSource.camera);
    // A camera that was switched off is only muted (the track stays), but there is nothing to show: same as [Peer.camera].
    if (pub == null || pub.muted) return null;
    final track = pub.track;
    return track is lk.VideoTrack ? track : null;
  }

  /// People joining and leaving, name / attribute changes, and microphone / camera / screen-share changes.
  Stream<PresenceEvent> get onPresence => _presence.stream;

  /// Who is talking right now (changes as people speak).
  Stream<List<Peer>> get onActiveSpeakers => _speakers.stream;

  /// A remote audio or video track is ready / gone.
  Stream<RemoteTrackEvent> get onTrack => _tracks.stream;
  Stream<RemoteTrackEvent> get onTrackRemoved => _tracksGone.stream;

  // ---- messaging -----------------------------------------------------------------------------------------------------
  /// Sends [data] (any JSON value) on [topic] to everyone in the call, or only to the identities in [to].
  /// Messages are not stored and not sent to people who are offline. Limits: ~15 KB reliable / ~1.3 KB lossy.
  Future<void> sendMessage(String topic, Object? data, {List<String>? to, bool reliable = true}) async {
    final room = _requireRoom();
    if (to != null && to.isEmpty) throw const AtcException('to must not be empty; omit it to send to everyone');
    final bytes = prepareMessage(topic, data, reliable: reliable);
    await room.localParticipant!.publishData(bytes, reliable: reliable, destinationIdentities: to?.map(_ids.full).toList(), topic: topic);
  }

  /// Messages received in the call, from people or from your backend (`from` is null then). Optionally only one [topic].
  Stream<Message> messages({String? topic}) => topic == null ? _messages.stream : _messages.stream.where((m) => m.topic == topic);

  /// Visible to the whole call (display only: attributes are set by the participant, so never trust them).
  Future<void> setAttributes(Map<String, String> attributes) => _requireRoom().localParticipant!.setAttributes(attributes);

  /// Answers [request]s for [method] (survives `leave()` / `join()`).
  void handleRequest(String method, RequestHandler handler) {
    _handlers[method] = handler;
    final room = _room;
    if (room != null) _register(room, method, handler);
  }

  /// Asks [to] to run [method] and waits for the answer (default 10 s; LiveKit waits at least 8 s). Throws `RpcError`
  /// on a timeout, an unknown method, or a disconnect.
  Future<Object?> request(String to, String method, [Object? payload, Duration timeout = const Duration(seconds: 10)]) async {
    final lp = _requireRoom().localParticipant!;
    final answer = await lp.performRpc(lk.PerformRpcParams(destinationIdentity: _ids.full(to), method: method, payload: jsonEncode(payload), responseTimeoutMs: timeout));
    return parsePayload(answer);
  }

  // ---- connection ----------------------------------------------------------------------------------------------------
  ConnectionStatus get connectionStatus => _status;
  Stream<ConnectionStatus> get onState => _state.stream;

  /// You are out of the call, for whatever reason: [leave], being removed or banned, the call being ended, a lost
  /// connection. Show the right message and decide whether joining again makes sense ([LeaveReason.connectionLost] does,
  /// [LeaveReason.removed] does not).
  Stream<LeaveReason> get onDisconnected => _left.stream;

  /// Your backend changed what you are allowed to publish (a listener became a speaker, or the other way round). Tracks you
  /// can no longer publish are stopped for you.
  Stream<Permissions> get onPermissionsChanged => _permissions.stream;

  /// True when sound is blocked and the person has to tap something ([startAudio]).
  Stream<bool> get onAudioBlocked => _audioBlocked.stream;

  // ---- internals -----------------------------------------------------------------------------------------------------
  lk.Room _requireRoom() => _room ?? (throw const AtcException('not joined: call join() first'));

  static String _kindName(DeviceKind k) => switch (k) {
        DeviceKind.audioInput => 'audioinput',
        DeviceKind.videoInput => 'videoinput',
        DeviceKind.audioOutput => 'audiooutput',
      };

  Future<void> _setMedia(MediaKind kind, bool enabled) async {
    final lp = _requireRoom().localParticipant!;
    if (enabled && !canPublish(kind)) throw AtcException('your role does not allow publishing a ${_label[kind]}');
    try {
      switch (kind) {
        case MediaKind.microphone:
          await lp.setMicrophoneEnabled(enabled);
        case MediaKind.camera:
          await lp.setCameraEnabled(enabled);
        case MediaKind.screenShare:
          await lp.setScreenShareEnabled(enabled);
      }
    } on AtcException {
      rethrow;
    } catch (e) {
      throw AtcException(mediaErrorMessage(e, _label[kind]!), cause: e);
    }
  }

  void _setStatus(ConnectionStatus s) {
    if (s == _status) return;
    _status = s;
    if (!_state.isClosed) _state.add(s);
  }

  Peer _peer(lk.Participant p) => Peer(
        identity: _ids.plain(p.identity),
        name: p.name.isEmpty ? _ids.plain(p.identity) : p.name,
        attributes: Map.of(p.attributes),
        isLocal: p is lk.LocalParticipant,
        microphone: p.isMicrophoneEnabled(),
        camera: p.isCameraEnabled(),
        screenShare: p.isScreenShareEnabled(),
        speaking: p.isSpeaking,
      );

  void _emit<T>(StreamController<T> c, T v) {
    if (!c.isClosed) c.add(v);
  }

  void _onEvent(lk.Room room, lk.RoomEvent e) {
    if (e is lk.ParticipantConnectedEvent) {
      _emit(_presence, PeerJoined(_peer(e.participant)));
    } else if (e is lk.ParticipantDisconnectedEvent) {
      _emit(_presence, PeerLeft(_peer(e.participant)));
    } else if (e is lk.ParticipantAttributesChanged) {
      _emit(_presence, PeerUpdated(_peer(e.participant), Map.of(e.attributes)));
    } else if (e is lk.ParticipantNameUpdatedEvent) {
      _emit(_presence, PeerUpdated(_peer(e.participant), {'name': e.name}));
    } else if (e is lk.TrackMutedEvent) {
      _emit(_presence, PeerMediaChanged(_peer(e.participant)));
    } else if (e is lk.TrackUnmutedEvent) {
      _emit(_presence, PeerMediaChanged(_peer(e.participant)));
    } else if (e is lk.TrackPublishedEvent) {
      _emit(_presence, PeerMediaChanged(_peer(e.participant)));
    } else if (e is lk.TrackUnpublishedEvent) {
      _emit(_presence, PeerMediaChanged(_peer(e.participant)));
    } else if (e is lk.LocalTrackPublishedEvent) {
      _emit(_presence, PeerMediaChanged(_peer(e.participant)));
    } else if (e is lk.LocalTrackUnpublishedEvent) {
      _emit(_presence, PeerMediaChanged(_peer(e.participant)));
    } else if (e is lk.ActiveSpeakersChangedEvent) {
      _emit(_speakers, [for (final p in e.speakers) _peer(p)]);
    } else if (e is lk.TrackSubscribedEvent) {
      _emit(_tracks, RemoteTrackEvent(track: e.track, publication: e.publication, from: _peer(e.participant)));
    } else if (e is lk.TrackUnsubscribedEvent) {
      _emit(_tracksGone, RemoteTrackEvent(track: e.track, publication: e.publication, from: _peer(e.participant)));
    } else if (e is lk.DataReceivedEvent) {
      _onData(e);
    } else if (e is lk.ParticipantPermissionsUpdatedEvent) {
      // LiveKit also reports the permissions you start with (more than once); only a real change is news.
      if (e.participant is lk.LocalParticipant && identical(_room, room)) {
        final now = permissions;
        if (now != _lastPermissions) {
          _lastPermissions = now;
          _emit(_permissions, now);
        }
      }
    } else if (e is lk.AudioPlaybackStatusChanged) {
      _emit(_audioBlocked, !e.isPlaying);
    } else if (e is lk.RoomReconnectingEvent || e is lk.RoomResumingEvent || e is lk.RoomAttemptReconnectEvent) {
      _setStatus(ConnectionStatus.reconnecting);
    } else if (e is lk.RoomReconnectedEvent) {
      _setStatus(ConnectionStatus.connected);
    } else if (e is lk.RoomDisconnectedEvent) {
      unawaited(_finish(room, _leaving ? LeaveReason.left : leaveReasonFrom(e.reason)));
    }
  }

  void _onData(lk.DataReceivedEvent e) {
    final topic = e.topic ?? '';
    if (topic.startsWith('lk.')) return; // LiveKit's own topics, not ours
    final sender = e.participant?.identity ?? e.participantIdentity;
    _emit(_messages, Message(from: sender.isEmpty ? null : _ids.plain(sender), topic: topic, data: decodeEnvelope(e.data), at: DateTime.now()));
  }

  void _register(lk.Room room, String method, RequestHandler handler) {
    room.unregisterRpcMethod(method); // re-joining re-registers
    room.registerRpcMethod(method, (lk.RpcInvocationData d) async {
      final out = await handler(parsePayload(d.payload), _ids.plain(d.callerIdentity));
      return jsonEncode(out);
    });
  }

  /// The room is over (we left, were removed, lost the connection): tell the app once, then let go of the room object.
  Future<void> _finish(lk.Room room, LeaveReason why) async {
    if (!identical(_room, room)) return; // already finished
    _room = null;
    _lastPermissions = null;
    _setStatus(ConnectionStatus.disconnected);
    _emit(_left, why);
    await _cancelListen?.call();
    _cancelListen = null;
    try {
      await room.dispose();
    } catch (_) {
      // already gone
    }
  }
}
