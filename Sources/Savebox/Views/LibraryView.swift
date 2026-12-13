import SwiftUI
import SaveboxCore

struct OpenPost: Identifiable, Equatable {
    var postID: String
    var collectionID: String
    var id: String { collectionID + "/" + postID }
}

struct LibraryView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 210, ideal: 240, max: 340)
        } detail: {
            DetailView()
                .safeAreaInset(edge: .bottom, spacing: 0) { StatusBar() }
        }
        .toolbar { LibraryToolbar() }
        .sheet(item: $model.openPost) { open in
            PostDetailView(open: open)
        }
        .sheet(isPresented: $model.showFolderChooser) {
            OfflineFoldersSheet()
        }
        .sheet(item: $model.openRemote) { open in
            RemotePostView(open: open)
        }
    }
}

// MARK: - Toolbar

struct LibraryToolbar: ToolbarContent {
    @EnvironmentObject private var model: AppModel

    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Button {
                model.revealLibrary()
            } label: {
                Label("Show in Finder", systemImage: "folder")
            }
            .help("Show the backup folder in Finder")

            Button {
                model.openGallery()
            } label: {
                Label("Open Gallery", systemImage: "photo.on.rectangle.angled")
            }
            .help("Open the offline gallery in your browser")
            .disabled(model.galleryURL == nil)

            Menu {
                if let account = model.account {
                    Text("Logged in as @\(account.username)")
                }
                Button("Choose Offline Folders…") { model.chooseFolders() }
                Button("Sort Downloads into Folders") { model.sortDownloadsIntoFolders() }
                    .disabled(model.isBackingUp || model.sorting != nil)
                Button("Sync and Re-check Everything") { model.startBackup(mode: .full) }
                    .disabled(model.isBackingUp || model.keptCollectionIDs.isEmpty)
                Button("Retry Failed Downloads") {
                    model.selection = AppModel.failedSelection
                    model.retryFailed()
                }
                .disabled(model.isRetrying || model.failedPostIDs.isEmpty)
                Divider()
                Button("Log Out") { model.logOut() }
            } label: {
                Label("Account", systemImage: "person.crop.circle")
            }
            .help("Account")

            if model.isBackingUp {
                RefreshButton()
                if !model.isRetrying {
                    Button {
                        model.chooseFolders()
                    } label: {
                        Label("Add Folders", systemImage: "checklist")
                            .labelStyle(.titleAndIcon)
                    }
                    .help("Choose more folders to download. They join the sync that is running.")
                }
                Button {
                    model.stopBackup()
                } label: {
                    Label(model.isStopping ? "Stopping…" : "Stop", systemImage: "stop.fill")
                        .labelStyle(.titleAndIcon)
                }
                .disabled(model.isStopping)
                .help("Stop. Nothing downloaded is lost.")
            } else {
                RefreshButton()
                if model.keptCollectionIDs.isEmpty {
                    Button {
                        model.chooseFolders()
                    } label: {
                        Label("Choose Folders", systemImage: "checklist")
                            .labelStyle(.titleAndIcon)
                    }
                    .help("Choose which saved folders to download to this Mac")
                } else {
                    Button {
                        model.chooseFolders()
                    } label: {
                        Label("Folders", systemImage: "checklist")
                    }
                    .help("Choose which saved folders to keep on this Mac")
                    Button {
                        model.startBackup()
                    } label: {
                        Label("Sync", systemImage: "arrow.triangle.2.circlepath")
                            .labelStyle(.titleAndIcon)
                    }
                    .help("Check the folders you keep on this Mac and download only what isn't here yet. Posts already downloaded are left as they are.")
                    .disabled(model.sorting != nil)
                }
            }
        }
    }
}

/// Reads every folder's numbers from Instagram again; a spinner shows while it does.
struct RefreshButton: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Button {
            model.refresh()
        } label: {
            if model.refreshingCollections {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 18, height: 18)
            } else {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
        }
        .help(model.isBackingUp
              ? "Update the numbers for every folder from Instagram. The sync carries on."
              : "Read your folders and their numbers from Instagram again. Nothing is downloaded.")
        .disabled(model.refreshingCollections)
    }
}

// MARK: - Sidebar

struct SidebarView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        let collections = model.manifest?.collections ?? []
        let saved = collections.filter { !$0.kind.isStories }
        let current = saved.filter { !$0.deletedRemotely }
        let gone = saved.filter(\.deletedRemotely)
        let stories = collections.filter(\.kind.isStories)
        List(selection: $model.selection) {
            Section("Saved") {
                if current.isEmpty {
                    Label("All Posts", systemImage: "bookmark")
                        .tag(RemoteCollection.allPostsID)
                }
                ForEach(current) { record in
                    CollectionRow(record: record)
                        // Unsorted is part of All Posts: shown just under it, set in.
                        .padding(.leading, record.kind == .others ? 16 : 0)
                        .tag(record.id)
                }
            }
            if !model.failedPostIDs.isEmpty || model.selection == AppModel.failedSelection {
                Section("Needs Attention") {
                    FailedRow().tag(AppModel.failedSelection)
                }
            }
            if !gone.isEmpty {
                Section("Removed on Instagram") {
                    ForEach(gone) { record in
                        CollectionRow(record: record).tag(record.id)
                    }
                }
            }
            if !stories.isEmpty {
                Section("Stories") {
                    ForEach(stories) { record in
                        CollectionRow(record: record)
                            // Each highlight and month is shown under its section, set in.
                            .padding(.leading, record.kind == .highlight || record.kind == .storyMonth ? 16 : 0)
                            .opacity(record.deletedRemotely ? 0.6 : 1)
                            .tag(record.id)
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom, spacing: 0) { AccountFooter() }
    }
}

struct CollectionRow: View {
    let record: CollectionRecord
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Label {
            HStack(spacing: 6) {
                Text(record.kind == .allPosts ? "All Posts" : record.name)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(countText)
                    .monospacedDigit()
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if record.keepOffline == true {
                    Image(systemName: "arrow.down.circle.fill")
                        .foregroundStyle(.green)
                        .imageScale(.small)
                        .help("Kept on this Mac")
                }
            }
        } icon: {
            Image(systemName: Self.symbol(for: record.kind))
        }
        .contextMenu {
            if record.keepOffline == true {
                Button("Stop Keeping on This Mac") { model.setKeepOffline(record, false) }
            } else {
                Button("Download This Folder") { model.setKeepOffline(record, true, startNow: true) }
            }
            Button("Show in Finder") { model.revealCollection(record) }
        }
    }

    private var savedCount: Int {
        model.folderCounts[record.id] ?? 0
    }

    /// Posts on the Mac, and how many Instagram holds when that is known and more.
    private var countText: String {
        let saved = savedCount
        guard let remote = record.remoteCount, remote > saved else { return saved.formatted() }
        return "\(saved.formatted()) / \(remote.formatted())"
    }

    static func symbol(for kind: CollectionKind) -> String {
        switch kind {
        case .allPosts: return "bookmark"
        case .named: return "folder"
        case .others: return "tray"
        case .highlights: return "sparkles"
        case .highlight: return "circle.dashed"
        case .storyArchive: return "archivebox"
        case .storyMonth: return "calendar"
        }
    }
}

/// The sidebar entry for posts that could not be downloaded.
struct FailedRow: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Label {
            HStack(spacing: 6) {
                Text("Failed to Download")
                    .lineLimit(1)
                Spacer(minLength: 4)
                if !model.failedPostIDs.isEmpty {
                    Text(model.failedPostIDs.count.formatted())
                        .monospacedDigit()
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(.red, in: Capsule())
                }
            }
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
                .symbolRenderingMode(.multicolor)
                .foregroundStyle(.red)
        }
        .contextMenu {
            Button("Try All Again") { model.retryFailed() }
                .disabled(model.isRetrying || model.retryablePostIDs.isEmpty)
        }
    }
}

struct AccountFooter: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        if let account = model.account {
            HStack(spacing: 10) {
                Avatar(name: account.username)
                VStack(alignment: .leading, spacing: 1) {
                    Text("@\(account.username)")
                        .font(.headline)
                        .lineLimit(1)
                    Text(summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
        }
    }

    private var summary: String {
        guard model.manifest != nil else { return "" }
        let totals = model.downloadedTotals
        return "\(totals.posts.formatted()) posts · \(ByteCountFormatter.string(fromByteCount: totals.bytes, countStyle: .file))"
    }
}

struct Avatar: View {
    let name: String

    var body: some View {
        Circle()
            .fill(LinearGradient(colors: [Color(red: 0.98, green: 0.62, blue: 0.20), Color(red: 0.86, green: 0.18, blue: 0.48), Color(red: 0.45, green: 0.24, blue: 0.85)], startPoint: .bottomLeading, endPoint: .topTrailing))
            .frame(width: 30, height: 30)
            .overlay {
                Text(String(name.prefix(1)).uppercased())
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
            }
    }
}

// MARK: - Detail

struct DetailView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var preferences: Preferences

    var body: some View {
        if let manifest = model.manifest {
            if model.selection == AppModel.failedSelection {
                FailedDownloadsView(manifest: manifest)
            } else if manifest.collections.isEmpty && !model.isBackingUp {
                ContentUnavailableView {
                    Label("Nothing downloaded yet", systemImage: "tray.and.arrow.down")
                } description: {
                    Text("Choose which of your saved folders to keep on this Mac. Only those are downloaded, each into its own folder in \(preferences.backupFolder.path.abbreviatingHome).")
                } actions: {
                    Button("Choose Folders…") { model.chooseFolders() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                }
                .navigationTitle("Savebox")
            } else if let collection = manifest.collection(model.selection ?? RemoteCollection.allPostsID) ?? manifest.collections.first {
                if collection.kind == .highlights || collection.kind == .storyArchive {
                    StorySectionView(record: collection)
                        .id(collection.id)
                } else {
                    CollectionGrid(collection: collection, manifest: manifest)
                        .id(collection.id)
                }
            } else {
                ContentUnavailableView("Looking for your saved posts…", systemImage: "magnifyingglass")
                    .navigationTitle("Savebox")
            }
        } else {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

struct CollectionGrid: View {
    let collection: CollectionRecord
    let manifest: LibraryManifest
    @EnvironmentObject private var model: AppModel
    /// What is shown: the posts on this Mac, or the folder as it is on Instagram (not downloaded).
    @State private var source: Source?

    enum Source: Hashable { case mac, instagram }

    private let columns = [GridItem(.adaptive(minimum: 150, maximum: 230), spacing: 6)]

    var body: some View {
        let title = collection.kind == .allPosts ? "All Posts" : collection.name
        let shown = source ?? ((model.folderCounts[collection.id] ?? 0) > 0 ? .mac : .instagram)
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header(shown)
                if shown == .instagram {
                    RemoteGrid(record: collection)
                } else if collection.allPostIDs.isEmpty {
                    VStack(spacing: 12) {
                        if model.isBackingUp, collection.keepOffline == true {
                            ProgressView("Looking through \(title)…")
                        } else {
                            Text("Nothing from \(title) is on this Mac yet.")
                                .foregroundStyle(.secondary)
                            Text(notDownloadedText(title))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                            HStack {
                                Button("View on Instagram") { source = .instagram }
                                if collection.keepOffline != true {
                                    Button("Download This Folder") { model.setKeepOffline(collection, true, startNow: true) }
                                        .buttonStyle(.borderedProminent)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 60)
                } else {
                    LazyVGrid(columns: columns, spacing: 6) {
                        ForEach(collection.postIDs, id: \.self) { id in
                            tile(id)
                        }
                    }
                    if !collection.removedPostIDs.isEmpty {
                        Text("No longer in this collection on Instagram — kept in your backup")
                            .font(.headline)
                            .foregroundStyle(.secondary)
                            .padding(.top, 14)
                        LazyVGrid(columns: columns, spacing: 6) {
                            ForEach(collection.removedPostIDs, id: \.self) { id in
                                tile(id)
                            }
                        }
                    }
                }
            }
            .padding(16)
        }
        .navigationTitle(title)
        .navigationSubtitle(subtitle)
    }

    private func header(_ shown: Source) -> some View {
        HStack(spacing: 10) {
            Picker("Show", selection: Binding(get: { shown }, set: { source = $0 })) {
                Text("On this Mac").tag(Source.mac)
                Text("On Instagram").tag(Source.instagram)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .help("On Instagram shows the folder without downloading it")
            if shown == .instagram {
                Button {
                    model.reloadBrowse(collection)
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("Load again from Instagram")
            }
            if collection.deletedRemotely {
                Label("Deleted on Instagram. Your copy is kept.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            } else if shown == .mac, let synced = collection.lastSyncedAt {
                Text("Checked \(synced.formatted(.relative(presentation: .named)))")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if collection.keepOffline == true {
                Menu {
                    Button("Stop Keeping on This Mac") { model.setKeepOffline(collection, false) }
                } label: {
                    Label("Kept on this Mac", systemImage: "arrow.down.circle.fill")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Sync downloads this folder's posts that aren't on this Mac yet")
            } else {
                Button {
                    model.setKeepOffline(collection, true, startNow: true)
                } label: {
                    Label("Download This Folder", systemImage: "arrow.down.circle")
                }
                .buttonStyle(.borderless)
                .help(model.isBackingUp ? "Downloads this folder too, alongside the sync that is running" : "Download this folder and keep it on this Mac")
            }
            Button {
                model.revealCollection(collection)
            } label: {
                Label("Show Folder", systemImage: "folder")
            }
            .buttonStyle(.borderless)
        }
        .font(.callout)
    }

    private func notDownloadedText(_ title: String) -> String {
        switch collection.kind {
        case .others:
            return "Unsorted holds saved posts that are in none of your collections. Downloading it lists All Posts to find them."
        case .highlight:
            return "Download it to keep this highlight's stories in their own folder."
        case .storyMonth:
            return "Download it to keep this month's archived stories in their own folder."
        default:
            if let count = collection.remoteCount {
                return "Instagram has \(count.formatted()) posts in \(title). View them here without downloading, or download the folder."
            }
            return "View it here without downloading, or download the folder."
        }
    }

    private func tile(_ id: String) -> some View {
        let record = manifest.posts[id]
        let url = record.flatMap { model.fileURL(for: $0, in: collection) }
        return PostTile(record: record, url: url, retry: { model.retryFailed([$0]) }) {
            if record?.files.isEmpty == false {
                model.openPost = OpenPost(postID: id, collectionID: collection.id)
            }
        }
    }

    private var subtitle: String {
        let saved = model.folderCounts[collection.id] ?? 0
        let total = max(collection.allPostIDs.count, collection.remoteCount ?? 0)
        var text = "\(saved.formatted()) of \(total.formatted()) on this Mac"
        if saved > 0 {
            let bytes = collection.allPostIDs.reduce(Int64(0)) { $0 + (manifest.posts[$1]?.byteCount ?? 0) }
            text += " · " + ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        }
        return text
    }
}

/// The red mark on a post that could not be downloaded.
struct FailedTag: View {
    var text = "Failed"

    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(.red, in: Capsule())
    }
}

struct PostTile: View {
    let record: PostRecord?
    let url: URL?
    var retry: ((String) -> Void)?
    let open: () -> Void
    @State private var image: NSImage?
    @State private var hovering = false

    var body: some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                ZStack {
                    Rectangle().fill(.quaternary)
                    if let image {
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFill()
                    } else if url == nil {
                        VStack(spacing: 6) {
                            Image(systemName: record?.downloadFailure != nil ? "exclamationmark.triangle.fill"
                                  : record?.unavailableReason == nil ? "arrow.down.circle.dotted" : "xmark.circle")
                                .font(.title2)
                                .foregroundStyle(record?.downloadFailure != nil ? Color.red : Color.secondary)
                            Text(record?.downloadFailure != nil ? "Failed to download" : record?.unavailableReason ?? "Not downloaded yet")
                                .font(.caption)
                                .multilineTextAlignment(.center)
                        }
                        .foregroundStyle(.secondary)
                        .padding(8)
                        .help(record?.failureText ?? "")
                    }
                }
            }
            .overlay(alignment: .topTrailing) { badge }
            .overlay(alignment: .topLeading) {
                // Some of the post's files are here, but not all of them.
                if url != nil, let failure = record?.downloadFailure {
                    FailedTag()
                        .padding(6)
                        .help(failure.reason)
                }
            }
            .overlay {
                if record?.downloadFailure != nil {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(.red.opacity(0.8), lineWidth: 2)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if hovering, let record {
                    Text("@\(record.post.username)")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(LinearGradient(colors: [.clear, .black.opacity(0.55)], startPoint: .top, endPoint: .bottom))
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .onTapGesture(perform: open)
            .task(id: url) {
                image = nil
                guard let url else { return }
                image = await ThumbnailCache.shared.thumbnail(for: url, maxPixel: 460)
            }
            .contextMenu {
                if let url {
                    Button("Open") { NSWorkspace.shared.open(url) }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                }
                if let link = record?.post.permalink {
                    Button("Open on Instagram") { NSWorkspace.shared.open(link) }
                }
                if let record, record.downloadFailure != nil, let retry {
                    Button("Try Download Again") { retry(record.id) }
                }
                if let caption = record?.post.caption {
                    Button("Copy Caption") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(caption, forType: .string)
                    }
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(record.map { "Post by \($0.post.username)" } ?? "Post")
            .accessibilityAddTraits(.isButton)
    }

    @ViewBuilder private var badge: some View {
        if let post = record?.post, url != nil {
            Group {
                if post.isCarousel {
                    Image(systemName: "square.on.square.fill")
                } else if post.isVideo {
                    Image(systemName: "play.fill")
                }
            }
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.5), radius: 2)
            .padding(7)
        }
    }
}

// MARK: - Post detail

struct PostDetailView: View {
    let open: OpenPost
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var index = 0

    var body: some View {
        let manifest = model.manifest
        let record = manifest?.posts[open.postID]
        let collection = manifest?.collection(open.collectionID)
        HStack(spacing: 0) {
            ZStack {
                Color.black
                if let record, let collection, let url = model.fileURL(for: record, in: collection, index: index) {
                    if record.files[index].kind == .video {
                        VideoPane(url: url, link: record.post.permalink)
                            .id(url)
                    } else if let image = NSImage(contentsOf: url) {
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFit()
                    }
                }
                if let record, record.files.count > 1 {
                    HStack {
                        arrow("chevron.left", enabled: index > 0) { index -= 1 }
                        Spacer()
                        arrow("chevron.right", enabled: index < record.files.count - 1) { index += 1 }
                    }
                    .padding(12)
                    VStack {
                        Spacer()
                        Text("\(index + 1) / \(record.files.count)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 3)
                            .background(.black.opacity(0.55), in: Capsule())
                            .padding(12)
                    }
                }
            }
            .frame(width: 600, height: 620)

            VStack(alignment: .leading, spacing: 14) {
                if let post = record?.post {
                    HStack(spacing: 10) {
                        Avatar(name: post.username)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("@\(post.username)").font(.headline)
                            if let name = post.fullName { Text(name).font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        if let date = post.takenAt {
                            Label(date.formatted(date: .long, time: .shortened), systemImage: "calendar")
                        }
                        if let place = post.locationName {
                            Label(place, systemImage: "mappin.and.ellipse")
                        }
                        if let likes = post.likeCount {
                            Label("\(likes.formatted()) likes", systemImage: "heart")
                        }
                    }
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    ScrollView {
                        Text(post.caption ?? "No caption")
                            .foregroundStyle(post.caption == nil ? .secondary : .primary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Spacer(minLength: 0)
                    HStack {
                        if let link = post.permalink {
                            Link(destination: link) { Label("View on Instagram", systemImage: "arrow.up.right.square") }
                        }
                        Spacer()
                        if let record, let collection, let url = model.fileURL(for: record, in: collection, index: index) {
                            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        }
                        Button("Done") { dismiss() }
                            .keyboardShortcut(.defaultAction)
                    }
                }
            }
            .padding(18)
            .frame(width: 320, height: 620)
        }
    }

    private func arrow(_ symbol: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 34, height: 34)
                .background(.white.opacity(0.85), in: Circle())
                .foregroundStyle(.black)
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : 0)
        .disabled(!enabled)
    }
}

// MARK: - Status bar

struct StatusBar: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        HStack(spacing: 12) {
            if model.isBackingUp {
                let progress = model.progress ?? BackupProgress()
                Group {
                    if let fraction = progress.fractionComplete {
                        ProgressView(value: fraction)
                    } else {
                        ProgressView()
                            .progressViewStyle(.linear)
                    }
                }
                .frame(width: 160)
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(model.isStopping ? "Stopping…" : model.isRetrying && progress.phase == .downloading ? "Trying failed posts again…" : phase(progress.phase, now: context.date))
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                if model.refreshingCollections {
                    Text("Updating folder numbers…")
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else if let refreshed = model.refreshedAt {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        // Shown for a few seconds after Refresh, so it is clear the numbers are new.
                        if context.date.timeIntervalSince(refreshed) < 6 {
                            Label("Folder numbers updated", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                                .lineLimit(1)
                        }
                    }
                }
                Text(counts(progress))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else if let sorting = model.sorting {
                ProgressView(value: sorting.total > 0 ? Double(sorting.done) / Double(sorting.total) : 0)
                    .frame(width: 160)
                Text("Sorting downloads into folders…")
                Spacer(minLength: 8)
                if sorting.total > 0 {
                    Text("\(sorting.done.formatted()) of \(sorting.total.formatted()) posts")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            } else if model.refreshingCollections {
                ProgressView().controlSize(.small)
                Text("Refreshing from Instagram…")
                Spacer()
            } else if let message = model.lastSortMessage {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text(message).lineLimit(1)
                Spacer()
                failedChip
            } else {
                let someFailed = (model.lastSummary?.postsFailed ?? 0) > 0
                Image(systemName: someFailed ? "exclamationmark.triangle.fill" : model.manifest?.lastBackupAt == nil ? "clock" : "checkmark.circle.fill")
                    .foregroundStyle(someFailed ? Color.orange : model.manifest?.lastBackupAt == nil ? Color.secondary : Color.green)
                Text(idleText)
                    .lineLimit(1)
                Spacer()
                failedChip
            }
        }
        .font(.callout)
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    /// A reminder that some posts failed; clicking it opens them.
    @ViewBuilder private var failedChip: some View {
        if !model.failedPostIDs.isEmpty, model.selection != AppModel.failedSelection {
            Button {
                model.selection = AppModel.failedSelection
            } label: {
                Label("\(model.failedPostIDs.count.formatted()) failed to download", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
            }
            .buttonStyle(.borderless)
            .help("Show the posts that could not be downloaded")
        }
    }

    private func phase(_ phase: BackupProgress.Phase, now: Date) -> String {
        switch phase {
        case .preparing: return "Getting ready…"
        case .listing(let name):
            // Several folders at once read better without the quotes.
            return "Looking through \(name == "All Posts" || name.contains(" and ") ? name : "“\(name)”")…"
        case .downloading: return "Downloading…"
        case .finishing: return "Finishing up…"
        case .waiting(let until, let reason):
            let seconds = max(0, Int(until.timeIntervalSince(now)))
            return "\(reason) — continuing in \(seconds / 60):\(String(format: "%02d", seconds % 60))"
        }
    }

    private func counts(_ progress: BackupProgress) -> String {
        var parts: [String] = []
        if progress.postsQueued > 0 {
            parts.append("\((progress.postsDone + progress.postsFailed).formatted()) of \(progress.postsQueued.formatted()) posts")
        } else {
            parts.append("\(progress.postsFound.formatted()) posts found")
        }
        parts.append("\(progress.filesDownloaded.formatted()) files")
        if progress.bytesDownloaded > 0 {
            parts.append(ByteCountFormatter.string(fromByteCount: progress.bytesDownloaded, countStyle: .file))
        }
        if progress.bytesPerSecond > 1024 {
            parts.append(ByteCountFormatter.string(fromByteCount: Int64(progress.bytesPerSecond), countStyle: .file) + "/s")
        }
        return parts.joined(separator: " · ")
    }

    private var idleText: String {
        if let summary = model.lastSummary {
            if summary.cancelled {
                return "Sync stopped — \(summary.filesDownloaded.formatted()) new files saved. Sync again to continue."
            }
            let size = ByteCountFormatter.string(fromByteCount: summary.bytesDownloaded, countStyle: .file)
            if summary.postsFailed > 0 {
                return "Sync finished — \(summary.filesDownloaded.formatted()) new files, \(summary.postsFailed.formatted()) post\(summary.postsFailed == 1 ? "" : "s") failed to download."
            }
            return summary.filesDownloaded == 0
                ? "Up to date — checked \(summary.postsFound.formatted()) posts, nothing new to download."
                : "Sync complete — \(summary.filesDownloaded.formatted()) new files (\(size)). Posts already on this Mac were not downloaded again."
        }
        if model.keptCollectionIDs.isEmpty { return "No folders kept on this Mac yet. Choose the ones to download." }
        guard let last = model.manifest?.lastBackupAt else { return "Not downloaded yet." }
        return "Last updated \(last.formatted(.relative(presentation: .named)))."
    }
}

// MARK: - Choosing folders

/// Chooses which saved folders are kept on this Mac. Nothing is downloaded except these.
struct OfflineFoldersSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var chosen: Set<String> = []
    @State private var loaded = false

    var body: some View {
        let collections = (model.manifest?.collections ?? []).filter { !$0.deletedRemotely }
        let named = collections.filter { $0.kind == .named }
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Choose folders to keep on this Mac")
                    .font(.title2.weight(.semibold))
                Text("Only these are downloaded, each into its own folder. A post in several folders is stored once; the other copies take no extra space.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(20)
            Divider()
            List {
                Section("Your collections") {
                    if named.isEmpty {
                        HStack(spacing: 8) {
                            if model.refreshingCollections { ProgressView().controlSize(.small) }
                            Text(model.refreshingCollections ? "Reading your collections from Instagram…" : "No collections found.")
                                .foregroundStyle(.secondary)
                        }
                    }
                    ForEach(named) { record in
                        row(record.name, detail: record.remoteCount.map { "\($0.formatted()) posts" }, symbol: "folder", id: record.id)
                    }
                }
                Section("Stories") {
                    if collections.contains(where: { $0.id == RemoteCollection.highlightsID }) {
                        row("Highlights", detail: "Every story highlight, each in its own folder.", symbol: "sparkles", id: RemoteCollection.highlightsID)
                    }
                    if collections.contains(where: { $0.id == RemoteCollection.storyArchiveID }) {
                        row("Story Archive", detail: "Your archived stories, one folder per month.", symbol: "archivebox", id: RemoteCollection.storyArchiveID)
                    }
                }
                Section("More") {
                    row(LibraryNaming.unsortedName, detail: "Saved posts in no collection. Finding them means listing All Posts, which takes a while for a large account.", symbol: "tray", id: RemoteCollection.othersID)
                    if let all = collections.first(where: { $0.kind == .allPosts }) {
                        row("All Posts", detail: (all.remoteCount.map { "Everything you've saved: \($0.formatted()) posts. " } ?? "Everything you've saved. ") + "Needs the most space.", symbol: "bookmark", id: all.id)
                    }
                }
            }
            .listStyle(.inset)
            Divider()
            HStack {
                Button("Select All Collections") { chosen.formUnion(named.map(\.id)) }
                    .disabled(named.isEmpty)
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(chosen.isEmpty ? "Keep None" : "Download \(chosen.count) Folder\(chosen.count == 1 ? "" : "s")") {
                    model.keepOffline(chosen, startNow: !chosen.isEmpty)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .frame(width: 520, height: 600)
        .onAppear {
            guard !loaded else { return }
            loaded = true
            chosen = model.keptCollectionIDs
        }
    }

    private func row(_ title: String, detail: String?, symbol: String, id: String) -> some View {
        Toggle(isOn: Binding(
            get: { chosen.contains(id) },
            set: { if $0 { chosen.insert(id) } else { chosen.remove(id) } }
        )) {
            HStack(spacing: 10) {
                Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 18)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    if let detail {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .toggleStyle(.checkbox)
        .padding(.vertical, 2)
    }
}
