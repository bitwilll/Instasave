import SwiftUI
import AVKit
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
                Button("Back Up and Re-check Everything") { model.startBackup(mode: .full) }
                    .disabled(model.isBackingUp)
                Divider()
                Button("Log Out") { model.logOut() }
            } label: {
                Label("Account", systemImage: "person.crop.circle")
            }
            .help("Account")

            if model.isBackingUp {
                Button {
                    model.stopBackup()
                } label: {
                    Label(model.isStopping ? "Stopping…" : "Stop", systemImage: "stop.fill")
                        .labelStyle(.titleAndIcon)
                }
                .disabled(model.isStopping)
                .help("Stop the backup. Nothing downloaded is lost.")
            } else {
                Button {
                    model.startBackup()
                } label: {
                    Label("Back Up Now", systemImage: "arrow.down.circle")
                        .labelStyle(.titleAndIcon)
                }
                .help("Download everything new from your saved posts")
            }
        }
    }
}

// MARK: - Sidebar

struct SidebarView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        let collections = model.manifest?.collections ?? []
        let current = collections.filter { !$0.deletedRemotely }
        let gone = collections.filter(\.deletedRemotely)
        List(selection: $model.selection) {
            Section("Saved") {
                if current.isEmpty {
                    Label("All Posts", systemImage: "bookmark")
                        .tag(RemoteCollection.allPostsID)
                }
                ForEach(current) { record in
                    CollectionRow(record: record).tag(record.id)
                }
            }
            if !gone.isEmpty {
                Section("Removed on Instagram") {
                    ForEach(gone) { record in
                        CollectionRow(record: record).tag(record.id)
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
                Text(savedCount.formatted())
                    .monospacedDigit()
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        } icon: {
            Image(systemName: record.kind == .allPosts ? "bookmark" : "folder")
        }
        .contextMenu {
            Button("Show in Finder") { model.revealCollection(record) }
        }
    }

    private var savedCount: Int {
        guard let posts = model.manifest?.posts else { return 0 }
        return record.allPostIDs.reduce(0) { $0 + ((posts[$1]?.files.isEmpty == false) ? 1 : 0) }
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
        guard let manifest = model.manifest else { return "" }
        let saved = manifest.posts.values.filter { !$0.files.isEmpty }.count
        let bytes = ByteCountFormatter.string(fromByteCount: manifest.totalBytes, countStyle: .file)
        return "\(saved.formatted()) posts · \(bytes)"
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
            if manifest.collections.isEmpty && !model.isBackingUp {
                ContentUnavailableView {
                    Label("Nothing backed up yet", systemImage: "tray.and.arrow.down")
                } description: {
                    Text("Savebox will find All Posts and each of your collections, and download every photo and video to \(preferences.backupFolder.path.abbreviatingHome).")
                } actions: {
                    Button("Back Up Now") { model.startBackup() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                }
                .navigationTitle("Savebox")
            } else if let collection = manifest.collection(model.selection ?? RemoteCollection.allPostsID) ?? manifest.collections.first {
                CollectionGrid(collection: collection, manifest: manifest)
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

    private let columns = [GridItem(.adaptive(minimum: 150, maximum: 230), spacing: 6)]

    var body: some View {
        let title = collection.kind == .allPosts ? "All Posts" : collection.name
        Group {
            if collection.allPostIDs.isEmpty {
                if model.isBackingUp {
                    ContentUnavailableView {
                        Label("Looking through \(title)…", systemImage: "magnifyingglass")
                    } description: {
                        Text("Posts appear here as they are found.")
                    }
                } else {
                    ContentUnavailableView("No posts in this collection", systemImage: "bookmark", description: Text("Nothing is saved in \(title) on Instagram."))
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        header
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
                    .padding(16)
                }
            }
        }
        .navigationTitle(title)
        .navigationSubtitle(subtitle)
    }

    private var header: some View {
        HStack(spacing: 10) {
            if collection.deletedRemotely {
                Label("This collection was deleted on Instagram. Your copy is kept.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            } else if let synced = collection.lastSyncedAt {
                Text("Checked \(synced.formatted(.relative(presentation: .named)))")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                model.revealCollection(collection)
            } label: {
                Label("Show Folder", systemImage: "folder")
            }
            .buttonStyle(.borderless)
        }
        .font(.callout)
    }

    private func tile(_ id: String) -> some View {
        let record = manifest.posts[id]
        let url = record.flatMap { model.fileURL(for: $0, in: collection) }
        return PostTile(record: record, url: url) {
            if record?.files.isEmpty == false {
                model.openPost = OpenPost(postID: id, collectionID: collection.id)
            }
        }
    }

    private var subtitle: String {
        let saved = collection.allPostIDs.filter { manifest.posts[$0]?.files.isEmpty == false }.count
        let bytes = collection.allPostIDs.reduce(Int64(0)) { $0 + (manifest.posts[$1]?.byteCount ?? 0) }
        var text = "\(saved.formatted()) of \(collection.allPostIDs.count.formatted()) posts saved"
        if bytes > 0 { text += " · " + ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
        return text
    }
}

struct PostTile: View {
    let record: PostRecord?
    let url: URL?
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
                            Image(systemName: record?.unavailableReason == nil ? "arrow.down.circle.dotted" : "xmark.circle")
                                .font(.title2)
                            Text(record?.unavailableReason ?? "Not downloaded yet")
                                .font(.caption)
                                .multilineTextAlignment(.center)
                        }
                        .foregroundStyle(.secondary)
                        .padding(8)
                    }
                }
            }
            .overlay(alignment: .topTrailing) { badge }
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
    @State private var player: AVPlayer?

    var body: some View {
        let manifest = model.manifest
        let record = manifest?.posts[open.postID]
        let collection = manifest?.collection(open.collectionID)
        HStack(spacing: 0) {
            ZStack {
                Color.black
                if let record, let collection, let url = model.fileURL(for: record, in: collection, index: index) {
                    if record.files[index].kind == .video {
                        VideoPlayer(player: player)
                            .task(id: url) {
                                let next = AVPlayer(url: url)
                                player = next
                                next.play()
                            }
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
        .onDisappear { player?.pause() }
        .onChange(of: index) { player?.pause() }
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
                    Text(model.isStopping ? "Stopping…" : phase(progress.phase, now: context.date))
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Text(counts(progress))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else {
                Image(systemName: model.manifest?.lastBackupAt == nil ? "clock" : "checkmark.circle.fill")
                    .foregroundStyle(model.manifest?.lastBackupAt == nil ? Color.secondary : Color.green)
                Text(idleText)
                    .lineLimit(1)
                Spacer()
            }
        }
        .font(.callout)
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    private func phase(_ phase: BackupProgress.Phase, now: Date) -> String {
        switch phase {
        case .preparing: return "Getting ready…"
        case .listing(let name): return "Looking through \(name == "All Posts" ? "All Posts" : "“\(name)”")…"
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
                return "Backup stopped — \(summary.filesDownloaded.formatted()) new files saved. Back up again to continue."
            }
            let size = ByteCountFormatter.string(fromByteCount: summary.bytesDownloaded, countStyle: .file)
            return summary.filesDownloaded == 0
                ? "Up to date — checked \(summary.postsFound.formatted()) posts."
                : "Backup complete — \(summary.filesDownloaded.formatted()) new files (\(size))."
        }
        guard let last = model.manifest?.lastBackupAt else { return "Not backed up yet." }
        return "Last backed up \(last.formatted(.relative(presentation: .named)))."
    }
}
