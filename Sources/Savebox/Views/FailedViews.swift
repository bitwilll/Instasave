import SwiftUI
import SaveboxCore

// Posts that could not be downloaded, gathered in one place with the reason and a way to try again.

struct FailedDownloadsView: View {
    let manifest: LibraryManifest
    @EnvironmentObject private var model: AppModel

    var body: some View {
        let failed = model.failedPostIDs.compactMap { manifest.posts[$0] }
        let retryable = failed.filter { $0.unavailableReason == nil }
        let gone = failed.filter { $0.unavailableReason != nil }
        Group {
            if failed.isEmpty {
                ContentUnavailableView {
                    Label("Nothing failed", systemImage: "checkmark.circle")
                } description: {
                    Text("Every post Savebox tried to download is on this Mac.")
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        header(retryable: retryable.count, gone: gone.count)
                            .padding(.bottom, 14)
                        if !retryable.isEmpty {
                            sectionTitle("Couldn't be downloaded", count: retryable.count)
                            ForEach(retryable) { record in
                                FailedPostRow(record: record)
                                Divider()
                            }
                        }
                        if !gone.isEmpty {
                            sectionTitle("No longer on Instagram", count: gone.count)
                                .padding(.top, retryable.isEmpty ? 0 : 18)
                            Text("Instagram reported these posts gone (deleted, or the account went private) before they could be downloaded.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .padding(.bottom, 6)
                            ForEach(gone) { record in
                                FailedPostRow(record: record)
                                Divider()
                            }
                        }
                    }
                    .padding(16)
                }
            }
        }
        .navigationTitle("Failed to Download")
        .navigationSubtitle(failed.isEmpty ? "" : "\(failed.count.formatted()) post\(failed.count == 1 ? "" : "s")")
    }

    private func header(retryable: Int, gone: Int) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.title2)
                .foregroundStyle(.red)
            VStack(alignment: .leading, spacing: 3) {
                Text(retryable > 0
                     ? "\(retryable.formatted()) post\(retryable == 1 ? "" : "s") could not be downloaded"
                     : "\(gone.formatted()) post\(gone == 1 ? " is" : "s are") no longer on Instagram")
                    .font(.headline)
                Text("Trying again asks Instagram for fresh links and downloads only what is missing. Nothing already on this Mac is downloaded again.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            if model.isRetrying {
                ProgressView().controlSize(.small)
            }
            Button {
                model.retryFailed()
            } label: {
                Label("Try All Again", systemImage: "arrow.clockwise")
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.isRetrying)
            .help("Try every post listed here again")
        }
        .padding(12)
        .background(.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func sectionTitle(_ title: String, count: Int) -> some View {
        Text("\(title) (\(count.formatted()))")
            .font(.headline)
            .foregroundStyle(.secondary)
            .padding(.bottom, 6)
    }
}

struct FailedPostRow: View {
    let record: PostRecord
    @EnvironmentObject private var model: AppModel

    var body: some View {
        let post = record.post
        HStack(alignment: .top, spacing: 12) {
            thumbnail
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text("@\(post.username)")
                        .font(.headline)
                        .lineLimit(1)
                    FailedTag(text: record.unavailableReason != nil ? "Gone" : record.files.isEmpty ? "Failed" : "Incomplete")
                    if post.isCarousel {
                        Image(systemName: "square.on.square").foregroundStyle(.secondary)
                    } else if post.isVideo {
                        Image(systemName: "play.fill").foregroundStyle(.secondary)
                    }
                }
                if let caption = post.caption, !caption.isEmpty {
                    Text(caption)
                        .lineLimit(1)
                        .foregroundStyle(.secondary)
                }
                Text(record.failureText ?? "The download didn't finish.")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                Text(details)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 6) {
                Button(record.unavailableReason == nil ? "Try Again" : "Check Again") {
                    model.retryFailed([record.id])
                }
                .disabled(model.isRetrying)
                if let link = post.permalink {
                    Link("Open on Instagram", destination: link)
                        .font(.callout)
                }
            }
        }
        .padding(.vertical, 10)
        .contextMenu {
            Button("Try Download Again") { model.retryFailed([record.id]) }
                .disabled(model.isRetrying)
            if let link = post.permalink {
                Button("Open on Instagram") { NSWorkspace.shared.open(link) }
            }
        }
    }

    private var thumbnail: some View {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(.quaternary)
            .frame(width: 64, height: 64)
            .overlay {
                // Instagram's preview link may have run out too; then the mark is shown instead.
                // A post that is gone has no picture to ask for.
                AsyncImage(url: record.unavailableReason != nil ? nil : record.post.previewURL ?? record.post.assets.first(where: { $0.kind == .image })?.url) { phase in
                    if case .success(let image) = phase {
                        image.resizable().scaledToFill()
                    } else {
                        Image(systemName: record.unavailableReason != nil ? "xmark.circle" : "exclamationmark.triangle")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(.red.opacity(0.7), lineWidth: 1.5)
            }
    }

    private var details: String {
        var parts: [String] = []
        let folders = model.folderNames(of: record.id)
        parts.append(folders.isEmpty ? "In All Posts" : "In " + folders.prefix(3).joined(separator: ", ") + (folders.count > 3 ? " and \(folders.count - 3) more" : ""))
        if !record.files.isEmpty {
            parts.append("\(record.files.count) of \(record.post.assets.count) files on this Mac")
        }
        if let failure = record.downloadFailure {
            if failure.attempts > 1 { parts.append("tried \(failure.attempts) times") }
            parts.append("last tried \(failure.at.formatted(.relative(presentation: .named)))")
        }
        return parts.joined(separator: " · ")
    }
}
