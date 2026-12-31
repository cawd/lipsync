// Everything the site shows about releases. This file is public.
window.RELEASE = {
  name: 'LipSync',
  version: '1.0', // MARKETING_VERSION in LipSync.xcodeproj
  build: '1',     // CURRENT_PROJECT_VERSION in LipSync.xcodeproj

  // Set `url` to a public download to turn the button into a direct link.
  // While it is null, the button explains that the download is coming soon.
  download: {
    url: null,    // e.g. '/releases/LipSync-1.0.dmg'
    size: null,   // e.g. '12 MB'
    notify: null, // optional link for updates, e.g. 'mailto:…' or a waitlist URL
  },

  // The "New" badge above the headline. Set to null to hide it.
  highlight: 'Wireless lip reading over local Wi-Fi',

  requirements: {
    mac: 'macOS 15 or later on Apple silicon',
    list: [
      ['iPhone', 'iOS 18 or later with a TrueDepth camera'],
      ['Storage', 'About 12 GB free during setup'],
      ['Connection', 'Both devices on the same Wi-Fi'],
      ['Language', 'English'],
    ],
  },

  // Newest first.
  changelog: [
    {
      version: '1.0',
      date: '2026-12-31',
      notes: [
        'Dictate silently and have the text typed at your cursor',
        'Your iPhone connects to your Mac over Wi-Fi and reconnects on its own',
        'Live captions while you dictate',
        'Shortcuts that expand a few words into a full message',
        'Optional self improvement that learns from your corrections',
        'Typing for very long readings in browsers, with long entries collapsed in History',
        'History of your last 50 phrases, kept on your Mac',
      ],
    },
  ],
};
