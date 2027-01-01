import { View } from 'react-native';
import type { LipSyncBindings, Policy, Snapshot, UpdateStatus } from '../contract';

// Minimal stub. The UI workstream replaces this folder and keeps the `mock` export.

const subscription = { remove() {} };
const no = async () => false;
const yes = async () => true;

const policy: Policy = { autoDiscover: true, autoReconnect: true };

const snapshot: Snapshot = {
  seq: 0,
  app: 'active',
  capture: { state: 'idle', error: null, tracked: false },
  link: { state: 'listening', hasPeer: false, connected: false, reconnecting: false, failure: null, updateRequired: null },
  pairing: {
    remembersMac: false, paused: false, discovering: true, searching: true, skippedMac: false,
    waitingForSavedMac: false, canResumeSavedMac: false, prompt: null, storageIssue: null,
  },
  reading: { phase: 'unavailable', mode: null, origin: null, id: null, continuous: false, canStart: false, startedAt: null },
  session: null,
  settings: { values: {}, notice: null },
  policy,
};

const status: UpdateStatus = {
  enabled: false, runtime: 'lab-1', updateId: null, embedded: true, createdAt: null,
  state: 'idle', rolledBackFrom: null, extra: {},
};

const listen = () => subscription;

export const mock: LipSyncBindings = {
  core: {
    info: {
      apiVersion: 1, capabilities: [], channel: 'lab', appName: 'LipSync Lab', version: '1.0.0',
      build: '1', bundleId: 'com.jasonstock.lipsync.capture.lab', simulator: true, preview: null,
    },
    getSnapshot: () => snapshot,
    getCaption: () => ({ readingId: null, text: '', final: false }),
    discover: yes, retry: yes, resume: no, disconnect: yes, declineMac: no, forgetMac: no,
    dismissStorageIssue: async () => {},
    startReading: no, lockReading: no, stopReading: no,
    setPolicy: async (p) => Object.assign(policy, p),
    openSettings: no, openAppStore: no, openURL: no, copyText: yes, share: no,
    haptic: () => {},
    addListener: listen,
  },
  data: {
    subscribeMotion: yes, unsubscribeMotion: async () => {}, signalNames: () => [],
    getMesh: () => null, getMeshIndices: () => null, getStats: () => null,
    setFeatures: yes, send: no, sendRaw: no, pending: () => [],
    addListener: listen,
  },
  updates: {
    getStatus: () => status, markHealthy: () => {}, reportFatal: () => {},
    check: async () => status, applyNow: no, addListener: listen,
  },
  ConsentView: ({ style }) => <View style={style} />,
  SwarmView: ({ style }) => <View style={style} />,
  FaceMeshPreview: ({ style }) => <View style={style} />,
};
