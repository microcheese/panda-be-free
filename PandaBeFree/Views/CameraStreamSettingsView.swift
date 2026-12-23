import PandaModels
import SwiftUI

struct CameraStreamSettingsView: View {
    @AppStorage("customRTSPURL", store: UserDefaults(suiteName: SharedSettings.suiteName))
    private var storedStreamURL = ""
    @State private var draftStreamURL = SharedSettings.customRTSPURL

    private var trimmedURL: String {
        draftStreamURL.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isValidURL: Bool {
        guard !trimmedURL.isEmpty,
              let components = URLComponents(string: trimmedURL),
              let scheme = components.scheme?.lowercased(),
              scheme == "rtsp" || scheme == "rtsps",
              let host = components.host,
              !host.isEmpty
        else { return false }
        return true
    }

    var body: some View {
        Form {
            Section {
                TextField(
                    "RTSP stream URL",
                    text: $draftStreamURL,
                    prompt: Text("rtsps://user:password@camera.local:322/stream")
                )
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            } header: {
                Text("Camera stream")
            } footer: {
                Text(
                    "Supports H.264 and H.265 streams over RTSP or RTSPS using RTP over TCP. Include the username and password in the URL if the camera requires authentication.",
                    comment: "Description below the custom camera stream URL field."
                )
            }

            Section {
                Button("Save stream", systemImage: "checkmark") {
                    storedStreamURL = trimmedURL
                    draftStreamURL = trimmedURL
                }
                .disabled(!isValidURL)

                if !storedStreamURL.isEmpty {
                    Button("Remove stream", systemImage: "trash", role: .destructive) {
                        storedStreamURL = ""
                        draftStreamURL = ""
                    }
                }
            }
        }
        .navigationTitle("Camera Stream")
        .navigationBarTitleDisplayMode(.inline)
    }
}

#Preview {
    NavigationStack {
        CameraStreamSettingsView()
    }
}
