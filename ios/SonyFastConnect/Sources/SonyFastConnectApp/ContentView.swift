#if canImport(SwiftUI)
import SwiftUI
import SonyProtocolCore

/// Minimal Step 2 iOS verification UI (IOS-01).
public struct ContentView: View {
    @State private var host: String = "192.168.31.219"
    @State private var sshUser: String = ""
    @State private var sshPassword: String = ""
    @State private var sshFingerprint: String = ""
    @State private var statusText: String = "Idle — enter A7M5 Access Authentication credentials"
    @State private var deviceSummary: CameraDeviceSummary?

    public init() {}

    public var body: some View {
        NavigationStack {
            Form {
                Section("A7M5 Connection (SSH + PTP/IP)") {
                    TextField("Camera IP", text: $host)
                        .autocorrectionDisabled()
                    TextField("SSH User", text: $sshUser)
                        .autocorrectionDisabled()
                    SecureField("SSH Password", text: $sshPassword)
                    TextField("SSH Fingerprint (SHA256:...)", text: $sshFingerprint)
                        .autocorrectionDisabled()
                }

                Section("Status") {
                    Text(statusText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if let device = deviceSummary {
                        LabeledContent("Model", value: device.model)
                        LabeledContent("Firmware", value: device.firmwareVersion)
                    }
                }

                Section("Step 2 Actions") {
                    Button("Connect & Probe DeviceInfo") {
                        statusText = "Wire SSHTunnelProviding + SonyCameraClient in Xcode to run on iOS."
                    }
                    .disabled(host.isEmpty || sshUser.isEmpty || sshPassword.isEmpty)
                }
            }
            .navigationTitle("SonyFastConnect")
        }
    }
}
#endif
