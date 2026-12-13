import SwiftUI
import SaveboxCore

// Viewing folders straight from Instagram, without downloading them. Pictures and videos stream
// into the window; nothing is written to the backup folder unless Download is pressed.

/// A folder's posts as they are on Instagram, loaded a page at a time while scrolling.
struct RemoteGrid: View {
    let record: CollectionRecord
    @EnvironmentObject private var model: AppModel
    private let columns = [GridItem(.adaptive(minimum: 150, maximum: 230), spacing: 6)]

    var body: some View {
        let state = model.browse[record.id] ?? BrowseState()
        VStack(alignment: .leading, spacing: 12) {
            if let error = state.error {
                HStack(spacing: 8) {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    Button("Try Again") { model.browseMore(record) }
                }
                .font(.callout)
            }
            LazyVGrid(columns: columns, spacing: 6) {
                ForEach(Array(state.posts.enumerated()), id: \.element.post.id) { index, remote in
                    RemoteTile(
                        post: remote.post,
                        onMac: model.manifest?.posts[remote.post.id]?.files.isEmpty == false,
                        saving: model.savingPosts.contains(remote.post.id)
                    ) {
                        model.openRemote = RemoteOpen(collectionID: record.id, posts: state.posts, index: index)
                    }
                    .onAppear {
                        if index >= state.posts.count - 8 { model.browseMore(record) }
                    }
                }
            }
            if state.loading {
                ProgressView("Loading from Instagram…")
                    .controlSize(.small)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
            } else if state.finished && state.posts.isEmpty && state.error == nil {
                Text("Nothing here on Instagram.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 20)
            }
        }
        .onAppear {
            if state.posts.isEmpty && !state.finished { model.browseMore(record) }
        }
    }
}

struct RemoteTile: View {
    let post: Post
    let onMac: Bool
    let saving: Bool
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            Color.secondary.opacity(0.12)
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    AsyncImage(url: post.previewURL ?? post.assets.first(where: { $0.kind == .image })?.url) { phase in
                        switch phase {
                        case .success(let image): image.resizable().scaledToFill()
                        case .failure: Image(systemName: "photo").foregroundStyle(.tertiary)
                        default: ProgressView().controlSize(.small)
                        }
                    }
                }
                .clipped()
                .overlay(alignment: .topTrailing) {
                    HStack(spacing: 4) {
                        if saving { ProgressView().controlSize(.mini) }
                        if onMac { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
                        if post.isCarousel { Image(systemName: "square.on.square") }
                        else if post.assets.first?.kind == .video { Image(systemName: "play.fill") }
                    }
                    .font(.caption)
                    .foregroundStyle(.white)
                    .shadow(radius: 2)
                    .padding(7)
                }
                .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .help(post.caption ?? "@\(post.username)")
    }
}

/// One post or story viewed from Instagram, with a Download button for just this one.
struct RemotePostView: View {
    let open: RemoteOpen
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var current = 0
    @State private var slide = 0

    var body: some View {
        let posts = open.posts
        let remote = posts.indices.contains(current) ? posts[current] : nil
        let record = model.manifest?.collection(open.collectionID)
        HStack(spacing: 0) {
            ZStack {
                Color.black
                if let remote, remote.post.assets.indices.contains(slide) {
                    let asset = remote.post.assets[slide]
                    if asset.kind == .video {
                        VideoPane(url: asset.url, link: remote.post.permalink)
                            .id(asset.url)
                    } else {
                        AsyncImage(url: asset.url) { phase in
                            switch phase {
                            case .success(let image): image.resizable().scaledToFit()
                            case .failure: Label("Couldn't load this picture", systemImage: "exclamationmark.triangle").foregroundStyle(.white)
                            default: ProgressView().tint(.white)
                            }
                        }
                    }
                }
                if let remote, remote.post.assets.count > 1 {
                    HStack {
                        arrow("chevron.left", enabled: slide > 0) { slide -= 1 }
                        Spacer()
                        arrow("chevron.right", enabled: slide < remote.post.assets.count - 1) { slide += 1 }
                    }
                    .padding(12)
                }
            }
            .frame(width: 600, height: 620)

            VStack(alignment: .leading, spacing: 12) {
                if let remote {
                    HStack(spacing: 10) {
                        Avatar(name: remote.post.username)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("@\(remote.post.username)").font(.headline)
                            if let date = remote.post.takenAt {
                                Text(date.formatted(date: .long, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    Text(remote.post.isStory == true ? "Story · not on your Mac unless you download it" : "On Instagram · not on your Mac unless you download it")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ScrollView {
                        Text(remote.post.caption ?? "")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    Spacer(minLength: 0)
                    HStack {
                        Button { current -= 1; slide = 0 } label: { Image(systemName: "chevron.up") }
                            .disabled(current == 0)
                            .help("Previous")
                        Button { current += 1; slide = 0 } label: { Image(systemName: "chevron.down") }
                            .disabled(current >= posts.count - 1)
                            .help("Next")
                        Spacer()
                        if let link = remote.post.permalink {
                            Link("Instagram", destination: link)
                        }
                    }
                    HStack {
                        if model.manifest?.posts[remote.post.id]?.files.isEmpty == false {
                            Label("On your Mac", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        } else if model.savingPosts.contains(remote.post.id) {
                            ProgressView().controlSize(.small)
                            Text("Downloading…")
                        } else if let record {
                            Button("Download \(remote.post.isStory == true ? "This Story" : "This Post")") { model.save([remote], into: record) }
                                .help(model.isBackingUp ? "Downloads just this one into \(record.name), alongside the sync that is running" : "Saves just this one into \(record.name)")
                        }
                        Spacer()
                        Button("Done") { dismiss() }
                            .keyboardShortcut(.cancelAction)
                    }
                }
            }
            .padding(18)
            .frame(width: 320, height: 620)
        }
        .onAppear { current = open.index }
    }

    private func arrow(_ symbol: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.title2.weight(.semibold))
                .foregroundStyle(.black)
                .frame(width: 34, height: 34)
                .background(.white.opacity(0.9), in: Circle())
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : 0)
        .disabled(!enabled)
    }
}

/// The Highlights or Story Archive section: its folders, and downloading all of them.
struct StorySectionView: View {
    let record: CollectionRecord
    @EnvironmentObject private var model: AppModel

    var body: some View {
        let childKind: CollectionKind = record.kind == .highlights ? .highlight : .storyMonth
        let children = (model.manifest?.collections ?? []).filter { $0.kind == childKind }
        let loading = model.storiesLoading.contains(record.id)
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    Text(record.kind == .highlights
                         ? "Your story highlights. Each one gets its own folder inside Highlights."
                         : "Your archived stories, one folder per month inside Story Archive.")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        model.loadStories(record.kind)
                    } label: {
                        Label("Refresh from Instagram", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .disabled(loading)
                    if record.keepOffline == true {
                        Menu {
                            Button("Stop Keeping on This Mac") { model.setKeepOffline(record, false) }
                        } label: {
                            Label("Kept on this Mac", systemImage: "arrow.down.circle.fill")
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                    } else {
                        Button {
                            model.setKeepOffline(record, true, startNow: true)
                        } label: {
                            Label(record.kind == .highlights ? "Download All Highlights" : "Download Story Archive", systemImage: "arrow.down.circle")
                        }
                        .buttonStyle(.borderless)
                    }
                }
                .font(.callout)
                if loading {
                    ProgressView("Reading from Instagram…").controlSize(.small)
                }
                if let problem = model.storyProblems[record.id] {
                    Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), spacing: 10)], spacing: 10) {
                    ForEach(children) { child in
                        Button {
                            model.selection = child.id
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: CollectionRow.symbol(for: child.kind))
                                    .font(.title2)
                                    .frame(width: 30)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(child.name).lineLimit(1)
                                    Text(childCount(child))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 0)
                                if child.keepOffline == true {
                                    Image(systemName: "arrow.down.circle.fill").foregroundStyle(.green)
                                }
                            }
                            .padding(10)
                            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(16)
        }
        .navigationTitle(record.name)
        .onAppear {
            if children.isEmpty { model.loadStories(record.kind) }
        }
    }

    private func childCount(_ child: CollectionRecord) -> String {
        let onMac = model.folderCounts[child.id] ?? 0
        if let total = child.remoteCount { return "\(onMac.formatted()) of \(total.formatted()) on this Mac" }
        return "\(onMac.formatted()) on this Mac"
    }
}
