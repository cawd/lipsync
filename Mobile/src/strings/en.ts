/** Every piece of copy the iPhone interface shows or speaks. */
export const en = {
  status: {
    connected: 'Connected',
    unavailable: 'Not connected',
    macFound: 'Mac found',
    lookingForMac: 'Looking for Mac',
    updateRequired: 'Update needed',
    connecting: 'Connecting',
    pairing: 'Pairing',
    macAvailable: 'Mac found',
    notConnected: 'Not connected',
  },

  actions: {
    connect: 'Connect',
    disconnect: 'Disconnect',
    pairAnother: 'Pair Another Mac',
    addMac: 'Add Mac',
    forgetMac: 'Forget Mac',
    findMyMac: 'Find Mac',
    cancel: 'Cancel',
    tryAgain: 'Try Again',
    openSettings: 'Settings',
    openAppStore: 'App Store',
    notNow: 'Not Now',
    ok: 'OK',
  },

  messages: {
    privacy: 'No audio or video stored',
    savedMac: 'Mac',
    search: (appName: string) => `Open ${appName} on your Mac`,
    searchAnother: 'Finding another Mac',
    cameraDenied: 'Camera is off',
    cameraUnsupported: 'TrueDepth camera required',
    cameraFailed: 'Camera stopped',
    interrupted: 'Camera paused',
    notPaired: 'Mac not paired',
  },

  /** Connection failures. `null` shows the message native code supplies. */
  failures: {
    localNetworkDenied: 'Local Network is off',
    cancelledOnMac: 'Cancelled on Mac',
    pairingTimedOut: 'Timed out',
    pairingInterrupted: 'Connection lost',
    pairingFailed: 'Couldn’t pair',
    setupFailed: 'Scan the code again',
    tooManyAttempts: (minutes: number) => `Too many tries. Wait ${minutes} min.`,
    other: null as string | null,
  },

  updateRequired: {
    phone: 'Update this app',
    mac: 'Update LipSync on your Mac',
  },

  storage: {
    title: 'Pairing',
    saveFailed: 'Couldn’t save this Mac',
    forgetFailed: 'Couldn’t forget this Mac',
  },

  guide: {
    finishing: 'Transcribing…',
    untracked: 'Face your iPhone',
    idle: 'Hold anywhere to read',
    holding: 'Slide up to lock',
    locked: 'Tap anywhere to stop',
    disabled: 'Finishing…',
  },

  caption: {
    ellipsis: '…',
  },

  accessibility: {
    connected: 'Connected to Mac',
    connectedTo: (name: string) => `Connected to ${name}`,
    connectTo: (name: string) => `Connect to ${name}`,
    optionsFor: (name: string) => `${name} options`,
    manageHint: 'Shows Mac options',
    startReading: 'Start hands-free reading',
    stopReading: 'Stop reading',
    loading: 'In progress',
  },
};

export type Strings = typeof en;
