import SwiftUI
import WebKit

struct SettingsView: View {
    @AppStorage("saveToPhotos") private var saveToPhotos = false
    @AppStorage("wifiOnly") private var wifiOnly = false
    @AppStorage("holdSpeed") private var holdSpeed = 2.0
    @AppStorage("skipSeconds") private var skipSeconds = 5
    @AppStorage("jogSens") private var jogSens = 0.5
    @AppStorage("framePreview") private var framePreview = true
    @AppStorage("resumePlayback") private var resumePlayback = true
    @AppStorage("autoHide") private var autoHide = true
    @AppStorage("adBlock") private var adBlock = true
    @AppStorage("faceIDLock") private var faceIDLock = false
    @State private var cleared = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Downloads") {
                    Toggle("Also save to Photos", isOn: $saveToPhotos)
                    Toggle("Wi-Fi only", isOn: $wifiOnly)
                    Text("Files are kept in the Files app under On My iPhone > GrabVid. Downloads continue in the background.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section {
                    Picker("Hold speed", selection: $holdSpeed) {
                        Text("1.5x").tag(1.5)
                        Text("2x").tag(2.0)
                        Text("3x").tag(3.0)
                        Text("4x").tag(4.0)
                    }.pickerStyle(.segmented)
                } header: { Text("Press and hold") } footer: {
                    Text("Speed while you hold your finger on the video.")
                }
                Section {
                    Picker("Skip", selection: $skipSeconds) {
                        Text("3 s").tag(3)
                        Text("5 s").tag(5)
                        Text("7 s").tag(7)
                        Text("10 s").tag(10)
                    }.pickerStyle(.segmented)
                } header: { Text("Double tap") } footer: {
                    Text("Double tap the right side to skip forward, the left side to skip back.")
                }
                Section {
                    Slider(value: $jogSens, in: 0...1)
                    HStack { Text("Fine"); Spacer(); Text("Fast") }
                        .font(.caption).foregroundStyle(.secondary)
                } header: { Text("Swipe scrub sensitivity") }
                Section {
                    Toggle("Frame preview on timeline", isOn: $framePreview)
                    Toggle("Resume where I left off", isOn: $resumePlayback)
                    Toggle("Auto-hide controls", isOn: $autoHide)
                } header: { Text("Player") } footer: {
                    Text("Swipe up/down on the left side of the video for brightness, on the right side for volume.")
                }
                Section {
                    Toggle("Block ads and popups", isOn: $adBlock)
                    Button("Clear browsing data") {
                        WKWebsiteDataStore.default().removeData(
                            ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
                            modifiedSince: .distantPast) { cleared = true }
                    }
                } header: { Text("Browser") } footer: {
                    Text("The ad blocker setting applies to new tabs and after restarting the app.")
                }
                Section("Privacy") {
                    Toggle("Require Face ID", isOn: $faceIDLock)
                }
                Section("About") {
                    LabeledContent("Version", value: "1.2")
                    Text("Download only content you have the right to save. DRM-protected video is not supported.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Settings")
            .alert("Browsing data cleared", isPresented: $cleared) {
                Button("OK", role: .cancel) {}
            }
        }
    }
}
