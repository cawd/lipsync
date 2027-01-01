import SwiftUI

/// Shown on the iPhone beside the first-run model download.
struct InstallPhonePanel: View {
    private var appName: String { PairingChannel.current.appName }

    var body: some View {
        #if LIPSYNC_CLIP_PREVIEW
        EmptyView()
        #else
        Group {
            if ConnectPage.installStore != nil {
                Text("Scan to get the\n\(appName) app")
            } else {
                Text("Get \(appName) for iPhone while you wait")
            }
        }
        .font(.system(size: 12, weight: .medium))
        .lineSpacing(1)
        .multilineTextAlignment(.center)
        .foregroundStyle(.secondary)
        .fixedSize()
        #endif
    }
}
