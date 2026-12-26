import PandaModels
import SwiftUI

struct FTPSServerSettingsView: View {
    @AppStorage("customFTPSHost", store: UserDefaults(suiteName: SharedSettings.suiteName))
    private var storedHost = ""
    @State private var draftHost = SharedSettings.customFTPSHost

    private var trimmedHost: String {
        draftHost.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        Form {
            Section {
                TextField(
                    "FTPS server IP address",
                    text: $draftHost,
                    prompt: Text("e.g. 192.168.1.101")
                )
                .keyboardType(.numbersAndPunctuation)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            } header: {
                Text("FTPS server")
            } footer: {
                Text(
                    "Leave this empty to use the printer's IP address. The existing username and access code are also used for the custom FTPS server.",
                    comment: "Description below the custom FTPS server address field."
                )
            }

            Section {
                Button("Save FTPS server", systemImage: "checkmark") {
                    storedHost = trimmedHost
                    draftHost = trimmedHost
                }
                .disabled(trimmedHost.isEmpty)

                if !storedHost.isEmpty {
                    Button("Use printer IP address", systemImage: "arrow.uturn.backward", role: .destructive) {
                        storedHost = ""
                        draftHost = ""
                    }
                }
            }
        }
        .navigationTitle("FTPS Server")
        .navigationBarTitleDisplayMode(.inline)
    }
}

#Preview {
    NavigationStack {
        FTPSServerSettingsView()
    }
}
