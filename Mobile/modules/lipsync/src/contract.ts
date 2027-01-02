// Native-to-JS contract for the LipSync iPhone app.
// Commands resolve false when refused. gated* calls need a recent user touch.
import type { ComponentType } from 'react';
import type { StyleProp, ViewStyle } from 'react-native';

export type Json = null | boolean | number | string | Json[] | { [k: string]: Json };

// ---------- LipSync ----------
export interface AppInfo {
  apiVersion: 1;
  capabilities: string[];          // e.g. "data.mesh", "data.channel", "ui.swarm", "ui.appearance", "core.touch", "core.macs"
  channel: "release" | "lab";
  appName: string;                 // "LipSync" | "LipSync Lab"
  version: string; build: string; bundleId: string;
  simulator: boolean;
  preview: string | null;          // simulator only: LIPSYNC_PREVIEW fixture name
}

export type CaptureState = "idle" | "requesting" | "running" | "denied" | "unsupported" | "interrupted" | "failed";
export type LinkState = "stopped" | "listening" | "connected" | "failed" | "pairing" | "reconnecting"
  | "restoring" | "starting" | "finishing" | "confirm" | "reading" | "updateRequired" | "compare";
export type FailureCode = "localNetworkDenied" | "cancelledOnMac" | "pairingTimedOut" | "pairingInterrupted"
  | "pairingFailed" | "tooManyAttempts" | "setupFailed" | "other";
export interface Failure { code: FailureCode; message: string; retryAfterMs: number | null }

export interface Snapshot {
  seq: number;                     // increases with every emitted snapshot
  app: "active" | "inactive" | "background";
  capture: { state: CaptureState; error: string | null; tracked: boolean };
  link: {
    state: LinkState;
    hasPeer: boolean;
    connected: boolean;            // Camera.paired: reading | starting | finishing
    reconnecting: boolean;
    failure: Failure | null;
    updateRequired: { device: "phone" | "mac"; message: string; hasStoreLink: boolean } | null;
  };
  pairing: {
    macs?: SavedMac[];               // most recent first; the first is in use. Needs "core.macs"
    remembersMac: boolean; paused: boolean; discovering: boolean; searching: boolean;
    skippedMac: boolean; waitingForSavedMac: boolean; canResumeSavedMac: boolean;
    prompt: { id: string; macName: string; code: string; approvedHere: boolean;
              approvedOnMac: boolean; replacesSavedMac: boolean } | null;
    storageIssue: { code: "saveFailed" | "forgetFailed"; message: string } | null;
  };
  reading: {
    phase: "unavailable" | "ready" | "starting" | "active" | "finishing";
    mode: "hold" | "handsFree" | null;   // handsFree for locked and Mac-started readings
    origin: "phone" | "mac" | null;
    id: number | null;             // local counter per reading, never the wire hold ID
    continuous: boolean;
    canStart: boolean;             // tracked && link reading && not sharing
    startedAt: number | null;      // epoch ms
  };
  session: {                       // null until negotiated and ready
    protocolVersion: number; features: string[]; macAppVersion: string; legacy: boolean;
    capture: { id: number; side: number; views: number; fps: number };
    macPreview: boolean;           // Mac has Face preview open
  } | null;
  settings: { values: Record<string, number>; notice: string | null };  // raw, unknown keys included
  policy: Policy;
}

export interface SavedMac { id: string; name: string }

export interface Policy {
  autoDiscover: boolean;           // default true: unpaired app looks for a Mac on open
  autoReconnect: boolean;          // default true: saved Mac reconnects on open
}

export interface Caption { readingId: number | null; text: string; final: boolean }

export interface LipSyncModule {
  info: AppInfo;
  getSnapshot(): Snapshot;         // sync, cached
  getCaption(): Caption;           // sync, cached; full accumulated text

  discover(): Promise<boolean>;            // Camera.discoverMac
  retry(): Promise<boolean>;               // Camera.start; gated* if paused with a saved Mac
  resume(): Promise<boolean>;              // gated*; Camera.resumeSavedMac
  disconnect(): Promise<boolean>;          // also cancels discovery
  // Native code shows pairing consent on its own screen. There is no JS call that grants it.
  declineMac(promptId: string): Promise<boolean>;
  connectMac?(id: string): Promise<boolean>;       // gated*; leaves the current Mac. Needs "core.macs"
  forgetSavedMac?(id: string): Promise<boolean>;   // native confirmation alert. Needs "core.macs"
  forgetMac(): Promise<boolean>;           // native confirmation alert; true if forgotten
  dismissStorageIssue(): Promise<void>;

  startReading(mode: "hold" | "handsFree"): Promise<boolean>;  // gated*
  lockReading(): Promise<boolean>;         // hold -> handsFree
  stopReading(discard?: boolean): Promise<boolean>;

  setPolicy(policy: Partial<Policy>): Promise<Policy>;  // persisted natively
  openSettings(): Promise<boolean>;        // disconnects, then opens iOS Settings, as today
  openAppStore(): Promise<boolean>;        // uses the validated link held natively
  openURL(url: string): Promise<boolean>;  // gated*; https only, opens Safari
  copyText(text: string): Promise<boolean>;
  share(text: string): Promise<boolean>;   // gated*; system share sheet
  haptic(kind: "start" | "stop" | "light" | "medium" | "heavy" | "soft" | "rigid"
             | "selection" | "success" | "warning" | "error", intensity?: number): void;

  // [contact radius in points, force 0..1] of a lone finger; empty without one. Needs "core.touch".
  // Force is 0 on hardware that can't measure it.
  getTouch?(): number[];

  addListener(e: "onSnapshot", f: (s: Snapshot) => void): Subscription;
  addListener(e: "onCaption", f: (c: Caption) => void): Subscription;
}
export interface Subscription { remove(): void }

// ---------- LipSyncData ----------
export interface MotionFrame {
  timestamp: number; tracked: boolean;
  activity: number; opening: number; lateral: number;   // LipMotion.Response
  signals?: Record<string, number>;  // requested FaceFrame.shapes; "*" = all
  pose?: number[];                   // 16 floats, column-major, if requested
}
export interface MotionOptions { hz?: number; signals?: string[] | "*"; pose?: boolean }  // hz 1..30, default 15
export interface MeshFrame { timestamp: number; vertices: Float32Array }  // x,y,z meters, 1220+ points
export interface ChannelMessage { topic: string; data: Json }
export interface RawMessage { tag: number; base64: string }
export interface CaptureStats { fps: number; samples: number; dropped: number; queued: number; thermal: string }

export interface LipSyncDataModule {
  // Motion and mesh reach script only during an active reading.
  subscribeMotion(o: MotionOptions): Promise<boolean>;  // one subscription; replaces the last
  unsubscribeMotion(): Promise<void>;
  signalNames(): string[];
  getMesh(): MeshFrame | null;       // latest frame of an active reading, pulled on demand
  getMeshIndices(): Uint16Array | null;
  getStats(): CaptureStats | null;

  // Advertised in the next negotiation. Each must match /^js\.[a-z0-9.-]{1,40}$/, max 32.
  // Persisted, so the first connection after launch already carries them.
  setFeatures(features: string[]): Promise<boolean>;
  send(topic: string, data: Json): Promise<boolean>;    // needs "jsChannel"; max 256 KiB
  sendRaw(tag: number, base64: string): Promise<boolean>; // tag 201..255, max 8 KiB
  pending(): ChannelMessage[];       // drains up to 64 messages received before JS listened

  addListener(e: "onMotion", f: (m: MotionFrame) => void): Subscription;
  addListener(e: "onMessage", f: (m: ChannelMessage) => void): Subscription;
  addListener(e: "onRaw", f: (m: RawMessage) => void): Subscription;
}

// Native view "SwarmView". Non-interactive. Defaults reproduce today's look.
export interface SwarmViewProps {
  style?: StyleProp<ViewStyle>;
  expanded?: boolean;                // default: connected && tracked
  live?: boolean;                    // default: reading active
  drive?: { activity: number; opening: number; lateral: number } | null; // overrides native motion
  gain?: number; speed?: number;     // multipliers, default 1
  hue?: number;                      // degrees of hue rotation, default 0
  intensity?: number;                // default 1
  onLight?: boolean;                 // ink for a light background; needs "ui.appearance"
  fps?: number;                      // 15..60, default 30
  reduceMotion?: boolean;            // default: system setting
}
// Native view "FaceMeshPreview", wraps Shared/FaceMeshView. Local display only.
export interface FaceMeshPreviewProps { style?: StyleProp<ViewStyle>; mirrored?: boolean; mouthOnly?: boolean }

// ---------- LipSyncUpdates ----------
export interface UpdateStatus {
  enabled: boolean; runtime: string; updateId: string | null; embedded: boolean;
  createdAt: string | null; state: "idle" | "checking" | "downloading" | "ready" | "error";
  rolledBackFrom: string | null; extra: Record<string, Json>;  // manifest extra.lipsync
}
export interface LipSyncUpdatesModule {
  getStatus(): UpdateStatus;
  markHealthy(): void;               // call once after the first real screen is interactive
  reportFatal(message: string): void;
  check(): Promise<UpdateStatus>;
  applyNow(): Promise<boolean>;      // false while a reading or pairing prompt is active
  addListener(e: "onStatus", f: (s: UpdateStatus) => void): Subscription;
}

export interface LipSyncBindings {
  core: LipSyncModule;
  data: LipSyncDataModule;
  updates: LipSyncUpdatesModule;
  SwarmView: ComponentType<SwarmViewProps>;
  FaceMeshPreview: ComponentType<FaceMeshPreviewProps>;
}
