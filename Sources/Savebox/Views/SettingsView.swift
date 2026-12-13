import SwiftUI
import SaveboxCore

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var session: WebSession
    @EnvironmentObject private var preferences: Preferences

    var body: some View {
        Form {
            Section {
                HStack(spacing: 8) {
                    Image(nsImage: NSWorkspace.shared.icon(for: .folder))
                        .resizable()
                        .frame(width: 18, height: 18)
                    Text(preferences.backupFolder.path.abbreviatingHome)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("Change…", action: chooseFolder)
                        .disabled(model.isBackingUp)
                }
            } header: {
                Text("Backup folder")
            } footer: {
                Text("Each Instagram account gets its own folder inside, with one folder per collection.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("What to save") {
                Toggle("Videos and reels", isOn: $preferences.includeVideos)
                Toggle("Captions and post details", isOn: $preferences.saveMetadata)
                Toggle("Offline gallery page", isOn: $preferences.exportGallery)
            }

            Section {
                Toggle("Gentle pace", isOn: $preferences.gentlePace)
                Stepper("Downloads at a time: \(preferences.concurrentDownloads)", value: $preferences.concurrentDownloads, in: 1...6)
            } header: {
                Text("Speed")
            } footer: {
                Text("Gentle pace waits longer between requests to Instagram. Use it for very large collections, or if Instagram has asked Savebox to slow down.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Instagram account") {
                HStack {
                    if case .signedIn = session.state, let account = model.account {
                        Text("Logged in as @\(account.username)")
                        Spacer()
                        Button("Log Out") { model.logOut() }
                    } else {
                        Text("Not logged in")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Log In…") {
                            (NSApp.delegate as? AppDelegate)?.showMainWindow(nil)
                            model.logIn()
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 500, height: 560)
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose where Savebox keeps your backups."
        panel.directoryURL = preferences.backupFolder.deletingLastPathComponent()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        preferences.backupFolder = url
        model.backupFolderChanged()
    }
}

// MARK: - Activity

@MainActor
final class LogFeed: ObservableObject {
    @Published private(set) var lines: [Log.Line]
    private let log: Log
    private var token: Int?

    init(log: Log) {
        self.log = log
        self.lines = log.recent()
        token = log.addListener { [weak self] line in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.append(line) }
            }
        }
    }

    deinit {
        if let token { log.removeListener(token) }
    }

    private func append(_ line: Log.Line) {
        lines.append(line)
        if lines.count > 1500 { lines.removeFirst(lines.count - 1500) }
    }
}

struct ActivityView: View {
    @StateObject private var feed: LogFeed
    @State private var showDetails = false

    init(log: Log) {
        _feed = StateObject(wrappedValue: LogFeed(log: log))
    }

    var body: some View {
        let visible = feed.lines.filter { showDetails || $0.level != .debug }
        ScrollViewReader { proxy in
            List(visible) { line in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(line.date.formatted(date: .omitted, time: .standard))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    icon(line.level)
                    Text(line.message)
                        .textSelection(.enabled)
                }
                .font(.callout)
                .id(line.id)
            }
            .onChange(of: visible.last?.id) {
                if let id = visible.last?.id { proxy.scrollTo(id, anchor: .bottom) }
            }
        }
        .toolbar {
            Toggle("Show Details", isOn: $showDetails)
        }
        .frame(minWidth: 560, minHeight: 300)
    }

    @ViewBuilder private func icon(_ level: Log.Level) -> some View {
        switch level {
        case .error: Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
        case .warning: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        case .info: Image(systemName: "info.circle").foregroundStyle(.secondary)
        case .debug: Image(systemName: "ellipsis.circle").foregroundStyle(.tertiary)
        }
    }
}
