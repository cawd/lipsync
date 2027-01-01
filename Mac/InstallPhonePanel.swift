import SwiftUI

/// Shown beside the first-run model download.
struct InstallPhonePanel: View {
    var compact = false
    private var appName: String { PairingChannel.current.appName }

    var body: some View {
        #if LIPSYNC_CLIP_PREVIEW
        EmptyView()
        #else
        if compact {
            Group {
                if let link = ClipCode.install {
                    Link("Get \(appName) for iPhone from \(source(link))", destination: link.url)
                } else {
                    Text("Meanwhile, install \(appName) on your iPhone.").foregroundStyle(.secondary)
                }
            }
            .font(.callout)
        } else {
            VStack(spacing: 12) {
                Text("Get the iPhone app")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                if let link = ClipCode.install, ClipCode.installSymbol != nil {
                    ClipCode()
                    Text("Scan to get \(appName)\nfrom \(source(link)) while you wait.")
                        .font(.system(size: 13)).foregroundStyle(.secondary)
                } else {
                    Image(systemName: "iphone")
                        .font(.system(size: 44, weight: .light))
                        .foregroundStyle(.secondary)
                        .frame(height: 72)
                        .accessibilityHidden(true)
                    Text("Install \(appName) on your iPhone\nwhile you wait.")
                        .font(.system(size: 13)).foregroundStyle(.secondary)
                }
                Text("You’ll pair it when setup finishes.")
                    .font(.callout).foregroundStyle(.tertiary)
            }
            .multilineTextAlignment(.center)
            .lineSpacing(2)
            .fixedSize()
        }
        #endif
    }

    private func source(_ link: InstallLink) -> String {
        link.store == .appStore ? "the App Store" : link.storeName
    }
}
