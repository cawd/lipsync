import SwiftUI

struct ServerSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var address = ServerConfiguration.address
    @State private var token = ""
    @State private var includeContext = ServerConfiguration.contextEnabled
    @State private var testing = false
    @State private var message: String?
    @State private var loaded = false

    var body: some View {
        Form {
            Section {
                TextField("http://your-mac.local:8765", text: $address)
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    .onChange(of: address) { _, _ in
                        token = ""
                        message = nil
                    }
                SecureField("Server token (optional)", text: $token)
                    .onChange(of: token) { _, _ in message = nil }
            } header: {
                Text("Server URL")
            } footer: {
                Text("Use a Tailscale IP or HTTPS for privacy. Plain HTTP on Wi-Fi exposes clips and the token to the network. Changing servers resets calibration progress.")
            }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            Section {
                Toggle("Include recent text", isOn: $includeContext)
            } footer: {
                Text("LipSync sends mouth crops and any whisper audio to your Mac. Include up to 240 characters before the cursor to help distinguish similar words. Your Mac may forward text to its configured language model.")
            }
            Section {
                Button(action: test) {
                    HStack {
                        Text("Test connection")
                        Spacer()
                        if testing { ProgressView() }
                    }
                }
                .disabled(testing || address.isEmpty)
            } footer: {
                if let message { Text(message) }
            }
        }
        .tint(.primary)
        .navigationTitle("Server")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    do {
                        try configuration().save()
                        dismiss()
                    } catch { message = error.localizedDescription }
                }
                .disabled(testing || address.isEmpty)
            }
        }
        .onAppear {
            guard !loaded else { return }
            loaded = true
            do { token = try ServerConfiguration.storedToken() }
            catch { message = error.localizedDescription }
        }
    }

    private func configuration() throws -> ServerConfiguration {
        try ServerConfiguration(address: address, token: token, includeContext: includeContext)
    }

    private func test() {
        testing = true
        message = nil
        Task { @MainActor in
            defer { testing = false }
            let originalAddress = address, originalToken = token
            let result: String
            do {
                let server = try configuration()
                let health = try await ServerDecoder(configuration: { server }).checkConnection()
                if health.mock {
                    result = "Connected · Demo responses only. Load model weights for lip reading."
                } else {
                    var modes = ["Lip reading"]
                    if health.audio == true { modes.append("Whisper") }
                    if health.cleanup == true { modes.append("Text cleanup") }
                    result = "Connected · " + modes.joined(separator: " · ")
                }
            } catch { result = error.localizedDescription }
            if address == originalAddress && token == originalToken { message = result }
        }
    }
}
