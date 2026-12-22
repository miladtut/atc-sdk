import {
  ConnectionState, DataPacket_Kind, DisconnectReason, Room, RoomEvent, RpcError, Track,
  type Participant, type RemoteTrack,
} from "livekit-client";

export interface TokenResponse {
  token: string;
  url: string;
  /** Sent by the control plane: every LiveKit identity and room name starts with it. The SDK strips it for you. */
  identityPrefix?: string;
}

/**
 * What a participant may publish. Billing follows what the participant RECEIVES, not what it publishes
 * (Agora's model: audio minutes, or a video tier by the resolution of the video received), but the role picks the rate card:
 *  - "listener":  subscribe only; billed at the cheaper broadcast-audience ratios
 *  - "audio":     may publish a microphone
 *  - "publisher": may also publish camera / screen share. Default.
 * "audio" and "publisher" are billed at the host / interactive ratios.
 * A messaging-only app should use "listener" and `publish: false`: being connected is billed as audio minutes either way.
 */
export type Role = "listener" | "audio" | "publisher";

export interface AtcOptions {
  /**
   * Fetch a join token from YOUR backend, which calls POST /v1/token on the ATC
   * control plane using the project secret and forwards `role`. Never put the secret in client code.
   * Return the control plane's answer as it is (token, url, identityPrefix).
   */
  getToken: (room: string, identity: string, name?: string, role?: Role) => Promise<TokenResponse>;
}

/** What can be switched on and off during a call. */
export type MediaKind = "microphone" | "camera" | "screenShare";
export type DeviceKind = "audioinput" | "videoinput" | "audiooutput";
export interface DeviceInfo { deviceId: string; label: string }

export interface JoinOptions {
  room: string;
  identity: string;
  name?: string;
  /** Default "publisher". Also decides what is switched on after joining. */
  role?: Role;
  /** Set false to join without switching the camera / microphone on (messaging-only clients, or to enable them later). Default true. */
  publish?: boolean;
  /** Start with these devices (ids from listDevices). Default: the browser's defaults. */
  devices?: { microphone?: string; camera?: string };
  /**
   * Called when the microphone or camera could not be started while joining (permission denied, no device).
   * Joining still succeeds, so the person can listen and chat; they can retry with setMicrophone / setCamera.
   */
  onMediaError?: (kind: "microphone" | "camera", error: Error) => void;
  /** A remote audio or video track is ready: call `track.attach()` to get the element to put on the page. */
  onTrack?: (track: RemoteTrack, from: Peer) => void;
  onTrackRemoved?: (track: RemoteTrack, from: Peer) => void;
}

// ---- messaging ---------------------------------------------------------------------------------------------------
export type JsonValue = null | boolean | number | string | JsonValue[] | { [key: string]: JsonValue };

/** A message received in the room. `from` is the sender's identity, set by the server so it cannot be forged; null when it came from your backend. */
export interface Message {
  from: string | null;
  topic: string;
  /** What the sender passed to sendMessage (any JSON value). A string if the sender was not using this SDK. */
  data: JsonValue;
  /** When it arrived here (ms since epoch, local clock). */
  at: number;
  reliable: boolean;
}

/** A participant of the room, as the rest of the room sees them. Attributes are set by the participant themselves: never trust them for authorisation. */
export interface Peer {
  identity: string;
  name: string;
  attributes: Record<string, string>;
  isLocal: boolean;
  /** Microphone published and not muted. */
  microphone: boolean;
  /** Camera published and not muted. */
  camera: boolean;
  screenShare: boolean;
  /** Is talking right now (see onActiveSpeakers). */
  speaking: boolean;
}

export type PresenceEvent =
  | { type: "join" | "leave"; peer: Peer }
  | { type: "update"; peer: Peer; changed: Record<string, string> }
  /** Their microphone / camera / screen share was turned on or off, muted or unmuted. */
  | { type: "media"; peer: Peer };

export type ConnectionStatus = "connecting" | "connected" | "reconnecting" | "disconnected";

/**
 * Why you are no longer in the call (see onDisconnected):
 *  - "left":               you called leave()
 *  - "removed":            your backend (or a moderator) removed you; a banned person who rejoins is removed again
 *  - "room_ended":         your backend ended the call for everyone
 *  - "duplicate_identity": the same identity joined from somewhere else
 *  - "server_shutdown":    the media server is going away
 *  - "connection_lost":    anything else, usually the network; joining again is reasonable
 */
export type LeaveReason = "left" | "removed" | "room_ended" | "duplicate_identity" | "server_shutdown" | "connection_lost";

/** Which of the media controls this client may use right now. It changes when your backend changes your role. */
export type Permissions = Record<MediaKind, boolean>;

export type RequestHandler = (payload: JsonValue, from: string) => JsonValue | void | Promise<JsonValue | void>;

// Practical LiveKit limits: a reliable data packet should stay under ~15 KB, a lossy one under the MTU (~1.3 KB).
export const MAX_RELIABLE_BYTES = 15_000;
export const MAX_LOSSY_BYTES = 1_300;

// LiveKit's TrackSource values, used to check what the token allows before asking the browser for a device.
const SOURCE_ID = { camera: 1, microphone: 2, screenShare: 3 } as const;
const MEDIA_LABEL: Record<MediaKind, string> = { microphone: "microphone", camera: "camera", screenShare: "screen share" };

const envelope = (data: JsonValue | undefined) => JSON.stringify({ atc: 1, d: data === undefined ? null : data });

export class AtcClient {
  room?: Room;
  private myIdentity = "";
  private tokenPrefix: string | undefined;
  private status: ConnectionStatus = "disconnected";
  // Handlers survive leave() / join(), so they can be registered before the first join.
  private messageHandlers = new Map<string, Set<(m: Message) => void>>();
  private presenceHandlers = new Set<(e: PresenceEvent) => void>();
  private speakerHandlers = new Set<(peers: Peer[]) => void>();
  private audioBlockedHandlers = new Set<(blocked: boolean) => void>();
  private stateHandlers = new Set<(s: ConnectionStatus) => void>();
  private leaveHandlers = new Set<(reason: LeaveReason) => void>();
  private permissionHandlers = new Set<(p: Permissions) => void>();
  private requestHandlers = new Map<string, RequestHandler>();

  constructor(private opts: AtcOptions) {}

  async join(j: JoinOptions): Promise<Room> {
    const role = j.role ?? "publisher";
    this.myIdentity = j.identity;
    const { token, url, identityPrefix } = await this.opts.getToken(j.room, j.identity, j.name, role);
    this.tokenPrefix = identityPrefix;

    const room = new Room({
      adaptiveStream: true,
      dynacast: true,
      audioCaptureDefaults: j.devices?.microphone ? { deviceId: j.devices.microphone } : undefined,
      videoCaptureDefaults: j.devices?.camera ? { deviceId: j.devices.camera } : undefined,
    });
    if (j.onTrack) room.on(RoomEvent.TrackSubscribed, (t, _pub, p) => j.onTrack!(t, this.peer(p)));
    if (j.onTrackRemoved) room.on(RoomEvent.TrackUnsubscribed, (t, _pub, p) => j.onTrackRemoved!(t, this.peer(p)));
    // Listen before connecting so nothing that arrives right after the handshake is lost.
    this.bind(room);
    this.setStatus("connecting");
    try {
      await room.connect(url, token);
    } catch (e) {
      this.setStatus("disconnected");
      throw e;
    }
    this.room = room;
    for (const [method, handler] of this.requestHandlers) this.register(room, method, handler);

    // Switch on what the role allows. A missing camera or a refused permission must not undo the join:
    // the person can still listen, talk with whatever works, and chat.
    if (j.publish !== false && role !== "listener") {
      const report = (kind: "microphone" | "camera", e: unknown) => {
        const err = mediaError(e, MEDIA_LABEL[kind]);
        if (j.onMediaError) j.onMediaError(kind, err); else console.warn(`[atc] could not start the ${kind}: ${err.message}`);
      };
      if (role === "publisher") {
        try { await room.localParticipant.enableCameraAndMicrophone(); } catch {
          // One device failed (often no camera): try each on its own so the other still starts.
          try { await room.localParticipant.setMicrophoneEnabled(true); } catch (e) { report("microphone", e); }
          try { await room.localParticipant.setCameraEnabled(true); } catch (e) { report("camera", e); }
        }
      } else {
        try { await room.localParticipant.setMicrophoneEnabled(true); } catch (e) { report("microphone", e); }
      }
    }
    return room;
  }

  async leave() {
    await this.room?.disconnect();
    this.room = undefined;
  }

  // ---- call controls ---------------------------------------------------------------------------------------------
  /** Turns your microphone on or off (off = unpublished, the device is released). Rejects if your role cannot publish it or the browser refuses. */
  setMicrophone(enabled: boolean): Promise<void> { return this.setMedia("microphone", enabled); }
  /** Turns your camera on or off. */
  setCamera(enabled: boolean): Promise<void> { return this.setMedia("camera", enabled); }
  /** Starts or stops sharing your screen (the browser asks what to share). */
  setScreenShare(enabled: boolean): Promise<void> { return this.setMedia("screenShare", enabled); }

  /** What you are publishing right now. */
  get media(): { microphone: boolean; camera: boolean; screenShare: boolean } {
    const lp = this.room?.localParticipant;
    return { microphone: !!lp?.isMicrophoneEnabled, camera: !!lp?.isCameraEnabled, screenShare: !!lp?.isScreenShareEnabled };
  }

  /** Whether your token allows publishing this (a "listener" can publish nothing, an "audio" role only the microphone). */
  canPublish(kind: MediaKind): boolean {
    const perm = this.room?.localParticipant.permissions;
    if (!perm) return true;
    if (!perm.canPublish) return false;
    const only = perm.canPublishSources;
    return !only || only.length === 0 || only.includes(SOURCE_ID[kind]);
  }

  /** What you may switch on right now: all false for a "listener", only the microphone for "audio". Your backend can change it during the call. */
  get permissions(): Permissions {
    return { microphone: this.canPublish("microphone"), camera: this.canPublish("camera"), screenShare: this.canPublish("screenShare") };
  }

  /** Your backend changed what you are allowed to publish (a listener became a speaker, or a speaker was made a listener). Tracks you can no longer publish are stopped for you. */
  onPermissionsChanged(handler: (p: Permissions) => void): () => void {
    this.permissionHandlers.add(handler);
    return () => { this.permissionHandlers.delete(handler); };
  }

  /** The cameras, microphones or speakers on this device. Works before joining (the browser asks for permission so labels are readable). */
  async listDevices(kind: DeviceKind): Promise<DeviceInfo[]> {
    const list = await Room.getLocalDevices(kind, true);
    return list.map((d) => ({ deviceId: d.deviceId, label: d.label || kind }));
  }

  /** Switches the device in use during the call. */
  async selectDevice(kind: DeviceKind, deviceId: string): Promise<void> {
    const ok = await this.requireRoom().switchActiveDevice(kind, deviceId);
    if (!ok) throw new Error(`could not switch the ${kind}`);
  }

  /** The id of the device in use, if any. */
  activeDevice(kind: DeviceKind): string | undefined {
    return this.room?.getActiveDevice(kind);
  }

  /** Who is talking, loudest first, each time it changes. */
  onActiveSpeakers(handler: (peers: Peer[]) => void): () => void {
    this.speakerHandlers.add(handler);
    return () => { this.speakerHandlers.delete(handler); };
  }

  /**
   * Browsers block sound until the person has clicked something. `blocked` turns true when that is the case: show a
   * button and call startAudio() from its click handler.
   */
  onAudioBlocked(handler: (blocked: boolean) => void): () => void {
    this.audioBlockedHandlers.add(handler);
    return () => { this.audioBlockedHandlers.delete(handler); };
  }
  get audioBlocked(): boolean { return this.room ? !this.room.canPlaybackAudio : false; }
  async startAudio(): Promise<void> { await this.room?.startAudio(); }

  // ---- messages --------------------------------------------------------------------------------------------------
  /**
   * Sends a JSON-serialisable value on a topic to everyone in the room, or only to `to` (identities).
   * Reliable messages (default) arrive in order and are limited to ~15 KB; lossy ones (`reliable: false`) to ~1.3 KB.
   * Messages are not stored: only participants connected right now receive them, and you do not receive your own.
   */
  async sendMessage(topic: string, data: JsonValue, opts: { to?: string | string[]; reliable?: boolean } = {}): Promise<void> {
    const room = this.requireRoom();
    if (!topic || topic.length > 128) throw new Error("topic must be 1-128 characters");
    if (topic.startsWith("lk.")) throw new Error('topics starting with "lk." are reserved');
    const reliable = opts.reliable ?? true;
    const bytes = new TextEncoder().encode(envelope(data));
    const max = reliable ? MAX_RELIABLE_BYTES : MAX_LOSSY_BYTES;
    if (bytes.length > max) throw new Error(`message is ${bytes.length} bytes; the limit is ${max} for ${reliable ? "reliable" : "lossy"} messages`);
    let destinationIdentities: string[] | undefined;
    if (opts.to !== undefined) {
      const list = Array.isArray(opts.to) ? opts.to : [opts.to];
      if (!list.length) throw new Error("`to` is empty; omit it to send to everyone");
      destinationIdentities = list.map((id) => this.full(id));
    }
    await room.localParticipant.publishData(bytes, { reliable, topic, destinationIdentities });
  }

  /** Calls `handler` for messages on `topic`, or for every topic with "*". Returns a function that stops it. */
  onMessage(topic: string | "*", handler: (m: Message) => void): () => void {
    let set = this.messageHandlers.get(topic);
    if (!set) this.messageHandlers.set(topic, (set = new Set()));
    set.add(handler);
    return () => { set!.delete(handler); };
  }

  // ---- presence and user data ------------------------------------------------------------------------------------
  /** Everyone in the room right now, yourself first. */
  get participants(): Peer[] {
    const room = this.room;
    if (!room) return [];
    return [this.peer(room.localParticipant), ...Array.from(room.remoteParticipants.values()).map((p) => this.peer(p))];
  }

  /** Joins, leaves, attribute / name changes and microphone / camera changes. Returns a function that stops it. */
  onPresence(handler: (e: PresenceEvent) => void): () => void {
    this.presenceHandlers.add(handler);
    return () => { this.presenceHandlers.delete(handler); };
  }

  /**
   * Publishes key/value state about yourself to the whole room (for example `{ typing: "1", status: "away" }`).
   * Values are strings; setting a key to "" removes it. Anyone can read it and it is set by the client, so treat it as untrusted.
   */
  async setAttributes(attributes: Record<string, string>): Promise<void> {
    const room = this.requireRoom();
    for (const [k, v] of Object.entries(attributes)) if (typeof v !== "string") throw new Error(`attribute "${k}" must be a string`);
    await room.localParticipant.setAttributes(attributes);
  }

  // ---- request / response ----------------------------------------------------------------------------------------
  /**
   * Answers requests from other participants. The payload and the return value are JSON.
   * Throw `new RpcError(code, message)` to send a specific error back; any other error reaches the caller as a generic one.
   */
  handleRequest(method: string, handler: RequestHandler): () => void {
    this.requestHandlers.set(method, handler);
    if (this.room) this.register(this.room, method, handler);
    return () => {
      this.requestHandlers.delete(method);
      this.room?.unregisterRpcMethod(method);
    };
  }

  /** Asks `to` to run `method` and waits for its answer (default 10 s). Rejects with an `RpcError` on timeout, an unknown method, or a disconnect. */
  async request(to: string, method: string, payload: JsonValue = null, opts: { timeoutMs?: number } = {}): Promise<JsonValue> {
    const room = this.requireRoom();
    const answer = await room.localParticipant.performRpc({
      destinationIdentity: this.full(to), method, payload: JSON.stringify(payload), responseTimeout: opts.timeoutMs ?? 10_000,
    });
    return parse(answer);
  }

  // ---- connection state ------------------------------------------------------------------------------------------
  get connectionStatus(): ConnectionStatus { return this.status; }

  onState(handler: (s: ConnectionStatus) => void): () => void {
    this.stateHandlers.add(handler);
    return () => { this.stateHandlers.delete(handler); };
  }

  /**
   * You are out of the call, for whatever reason: leave(), being removed or banned, the call being ended, a lost connection.
   * Show the right message and decide whether joining again makes sense ("connection_lost" does, "removed" does not).
   */
  onDisconnected(handler: (reason: LeaveReason) => void): () => void {
    this.leaveHandlers.add(handler);
    return () => { this.leaveHandlers.delete(handler); };
  }

  // ---- internals -------------------------------------------------------------------------------------------------
  private requireRoom(): Room {
    if (!this.room) throw new Error("not joined: call join() first");
    return this.room;
  }

  private async setMedia(kind: MediaKind, enabled: boolean): Promise<void> {
    const lp = this.requireRoom().localParticipant;
    if (enabled && !this.canPublish(kind)) throw new Error(`your role does not allow publishing a ${MEDIA_LABEL[kind]}`);
    try {
      if (kind === "microphone") await lp.setMicrophoneEnabled(enabled);
      else if (kind === "camera") await lp.setCameraEnabled(enabled);
      else await lp.setScreenShareEnabled(enabled);
    } catch (e) {
      throw mediaError(e, MEDIA_LABEL[kind]);
    }
  }

  /** The control plane namespaces identities as "<projectId>:<identity>"; the app only ever sees its own identities. */
  private get prefix(): string {
    if (this.tokenPrefix) return this.tokenPrefix;
    const full = this.room?.localParticipant.identity ?? "";
    return this.myIdentity && full.endsWith(this.myIdentity) ? full.slice(0, full.length - this.myIdentity.length) : "";
  }
  private plain = (identity: string) => { const p = this.prefix; return p && identity.startsWith(p) ? identity.slice(p.length) : identity; };
  private full = (identity: string) => { const p = this.prefix; return p && !identity.startsWith(p) ? p + identity : identity; };

  private peer(p: Participant): Peer {
    return {
      identity: this.plain(p.identity), name: p.name || this.plain(p.identity), attributes: { ...p.attributes }, isLocal: p.isLocal,
      microphone: p.isMicrophoneEnabled, camera: p.isCameraEnabled, screenShare: p.isScreenShareEnabled, speaking: p.isSpeaking,
    };
  }

  private setStatus(s: ConnectionStatus) {
    if (s === this.status) return;
    this.status = s;
    for (const h of this.stateHandlers) safe(() => h(s));
  }

  private emitPresence(e: PresenceEvent) {
    for (const h of this.presenceHandlers) safe(() => h(e));
  }

  private bind(room: Room) {
    room.on(RoomEvent.DataReceived, (payload, participant, kind, topic) => {
      if (topic?.startsWith("lk.")) return; // LiveKit's own topics (e.g. its legacy chat), not ours
      const text = new TextDecoder().decode(payload);
      let data: JsonValue = text;
      try {
        const j = JSON.parse(text);
        if (j && typeof j === "object" && !Array.isArray(j) && j.atc === 1 && "d" in j) data = j.d as JsonValue;
      } catch { /* not ours: hand over the raw text */ }
      const m: Message = { from: participant ? this.plain(participant.identity) : null, topic: topic ?? "", data, at: Date.now(), reliable: kind === DataPacket_Kind.RELIABLE };
      for (const key of [m.topic, "*"]) for (const h of this.messageHandlers.get(key) ?? []) safe(() => h(m));
    });
    room.on(RoomEvent.ParticipantConnected, (p) => this.emitPresence({ type: "join", peer: this.peer(p) }));
    room.on(RoomEvent.ParticipantDisconnected, (p) => this.emitPresence({ type: "leave", peer: this.peer(p) }));
    room.on(RoomEvent.ParticipantAttributesChanged, (changed, p) => this.emitPresence({ type: "update", peer: this.peer(p), changed }));
    room.on(RoomEvent.ParticipantNameChanged, (name, p) => this.emitPresence({ type: "update", peer: this.peer(p), changed: { name } }));
    room.on(RoomEvent.Disconnected, (reason) => {
      if (this.room === room) this.room = undefined;
      const why = leaveReason(reason);
      for (const h of this.leaveHandlers) safe(() => h(why));
    });
    room.on(RoomEvent.ParticipantPermissionsChanged, (_prev, p) => {
      if (!p.isLocal) return;
      const now = this.permissions;
      for (const h of this.permissionHandlers) safe(() => h(now));
    });
    room.on(RoomEvent.ConnectionStateChanged, (s) => {
      this.setStatus(
        s === ConnectionState.Connected ? "connected"
        : s === ConnectionState.Disconnected ? "disconnected"
        : s === ConnectionState.Connecting ? "connecting" : "reconnecting",
      );
    });

    // Anything that changes what a participant is publishing: tell the app so it can update mute icons and tiles.
    const media = (_pub: unknown, p: Participant) => this.emitPresence({ type: "media", peer: this.peer(p) });
    room.on(RoomEvent.TrackMuted, media);
    room.on(RoomEvent.TrackUnmuted, media);
    room.on(RoomEvent.TrackPublished, media);
    room.on(RoomEvent.TrackUnpublished, media);
    room.on(RoomEvent.LocalTrackPublished, media);
    room.on(RoomEvent.LocalTrackUnpublished, media);
    room.on(RoomEvent.ActiveSpeakersChanged, (speakers) => {
      const peers = speakers.map((s) => this.peer(s));
      for (const h of this.speakerHandlers) safe(() => h(peers));
    });
    room.on(RoomEvent.AudioPlaybackStatusChanged, (playing) => {
      for (const h of this.audioBlockedHandlers) safe(() => h(!playing));
    });
  }

  private register(room: Room, method: string, handler: RequestHandler) {
    room.unregisterRpcMethod(method); // re-joining re-registers
    room.registerRpcMethod(method, async (d) => {
      const out = await handler(parse(d.payload), this.plain(d.callerIdentity));
      return JSON.stringify(out === undefined ? null : out);
    });
  }
}

function parse(text: string): JsonValue {
  if (text === "") return null;
  try { return JSON.parse(text) as JsonValue; } catch { return text; }
}

function leaveReason(r: DisconnectReason | undefined): LeaveReason {
  switch (r) {
    case DisconnectReason.CLIENT_INITIATED: return "left";
    case DisconnectReason.PARTICIPANT_REMOVED: return "removed";
    case DisconnectReason.ROOM_DELETED: return "room_ended";
    case DisconnectReason.DUPLICATE_IDENTITY: return "duplicate_identity";
    case DisconnectReason.SERVER_SHUTDOWN: return "server_shutdown";
    default: return "connection_lost";
  }
}

/** Turns the browser's cryptic device errors into sentences an app can show. */
function mediaError(e: unknown, what: string): Error {
  const name = (e as { name?: string })?.name;
  if (name === "NotAllowedError" || name === "PermissionDeniedError") return Object.assign(new Error(`permission to use the ${what} was denied`), { name: "NotAllowedError", cause: e });
  if (name === "NotFoundError" || name === "DevicesNotFoundError" || name === "OverconstrainedError") return Object.assign(new Error(`no ${what} was found`), { name: "NotFoundError", cause: e });
  if (name === "NotReadableError") return Object.assign(new Error(`the ${what} is in use by another application`), { name: "NotReadableError", cause: e });
  return e instanceof Error ? e : new Error(String(e));
}

/** One faulty handler must not stop the others. */
function safe(fn: () => void) {
  try { fn(); } catch (e) { console.error("[atc] handler threw", e); }
}

export { Track, RpcError };
