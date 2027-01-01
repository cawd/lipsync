/** Every piece of copy the iPhone interface shows or speaks. */
export const en = {
  status: {
    connected: 'Connected',
    unavailable: 'Connection unavailable',
    macFound: 'Mac found',
    waitingForMac: 'Waiting for Mac',
    preparing: 'Preparing to read',
    lookingForMac: 'Looking for Mac',
    updateRequired: 'Update required',
    connecting: 'Connecting to Mac',
    pairing: 'Pairing with Mac',
    macAvailable: 'Mac available',
    notConnected: 'Not connected',
  },

  actions: {
    connect: 'Connect',
    disconnect: 'Disconnect',
    stopWaiting: 'Stop Waiting',
    pairAnother: 'Pair with Another Mac',
    forgetMac: 'Forget Mac',
    findMyMac: 'Find My Mac',
    cancel: 'Cancel',
    tryAgain: 'Try Again',
    openSettings: 'Open Settings',
    openAppStore: 'Open App Store',
    notNow: 'Not Now',
    ok: 'OK',
  },

  messages: {
    privacy: 'No audio or video is stored',
    search: (appName: string) => `Open ${appName} on your Mac. Keep Wi-Fi on for both devices.`,
    searchAnother: 'Looking for another Mac…',
    cameraDenied: (appName: string) => `Camera access is off. ${appName} needs the camera to read your lips.`,
    cameraUnsupported: 'A TrueDepth camera is required',
    cameraFailed: 'The camera stopped working. Try again.',
    interrupted: 'Tracking interrupted',
    connectTo: (mac: string) => `Connect to ${mac}?`,
    finishOnMac: 'Click Pair on your Mac to finish.',
    notPaired: 'This Mac isn’t paired with your iPhone.',
  },

  /** Connection failures. `null` shows the message native code supplies. */
  failures: {
    localNetworkDenied: 'Allow Local Network access for LipSync in Settings.',
    cancelledOnMac: 'Pairing was cancelled on your Mac.',
    pairingTimedOut: 'Pairing timed out. Try again.',
    pairingInterrupted: 'The connection was interrupted. Try again.',
    pairingFailed: 'Your Mac couldn’t finish pairing. Check your Mac and try again.',
    setupFailed: 'Scan the code on your Mac again.',
    tooManyAttempts: (minutes: number) =>
      `Too many pairing attempts. Try again in ${minutes} minute${minutes === 1 ? '' : 's'}.`,
    other: null as string | null,
  },

  updateRequired: {
    phone: 'Update LipSync on your iPhone.',
    mac: 'Update LipSync on your Mac.',
  },

  storage: {
    title: 'Pairing',
    saveFailed: 'Couldn’t save this pairing. You may need to pair again.',
    forgetFailed: 'Couldn’t remove the pairing from Keychain. Try again.',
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
    connect: 'Connect to Mac',
    disconnectHint: 'Show the option to disconnect.',
    manageHint: 'Manage the saved pairing.',
    startReading: 'Start hands-free reading',
    stopReading: 'Stop reading',
    loading: 'In progress',
  },
};

export type Strings = typeof en;
