import AppKit
import AVFoundation
import AVKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

// MARK: - State

/// What the "Videa" page remembers while the window is open: the open video, its tab, the clip marks, the last
/// result line and the video waiting for a delete confirmation.
@MainActor
final class VideosViewState: ObservableObject {
    static let shared = VideosViewState()

    enum Tab: String {
        case summary, transcript, slides, media
    }

    struct Notice: Equatable {
        var text: String
        var isError: Bool
        /// A file just saved, offered in Finder.
        var file: URL?
    }

    @Published var selectedID: String?
    @Published var link = ""
    @Published var linkError: String?
    @Published var tabs: [String: Tab] = [:]
    @Published var clipStart: Double?
    @Published var clipEnd: Double?
    @Published var notice: Notice?
    @Published var pendingDelete: String?
    /// Actions running now, as "<video id>:snapshot", ":clip" or ":pdf" (see `key`), so a clip exporting for one
    /// video never blocks or changes another.
    @Published var working: Set<String> = []
    @Published var expandedSlide: String?
    @Published var hoveredID: String?
    @Published var dropTargeted = false
    /// Bumped when files of the open video change (a snapshot or clip saved), so the detail reloads.
    @Published var revision = 0
    /// The transcript scrolls along with the line being played.
    @Published var followPlayback = true

    static func key(_ id: String, _ action: String) -> String { id + ":" + action }

    func isWorking(_ id: String, _ action: String) -> Bool { working.contains(Self.key(id, action)) }

    /// Any action of the video runs.
    func isWorking(_ id: String) -> Bool { working.contains { $0.hasPrefix(id + ":") } }

    func select(_ id: String?) {
        guard id != selectedID else { return }
        selectedID = id
        clipStart = nil
        clipEnd = nil
        notice = nil
        expandedSlide = nil
    }
}

/// The files of the open video, read once per change instead of on every redraw (the transcript list redraws
/// with the player clock).
@MainActor
final class VideoDetailStore: ObservableObject {
    static let shared = VideoDetailStore()

    struct Detail {
        var id: String
        var paragraphs: [VideoStore.Paragraph]
        /// Start of each paragraph that is text (nil for chapter headings), for the current-line highlight.
        var starts: [Double?]
        var slides: [VideoSlide]
        var summary: String
        var snapshots: [VideoMediaItem]
        var clips: [VideoMediaItem]
        var hasVideo: Bool
        /// The transcript is long enough for a summary ("Shrnout" is offered).
        var canSummarize: Bool
    }

    @Published private(set) var detail: Detail?

    func load(_ record: VideoRecord, folder: URL) {
        let segments = VideoStore.segments(in: folder)
        let paragraphs = VideoStore.paragraphs(of: segments, chapters: record.chapters)
        let starts = paragraphs.map { item -> Double? in
            if case .text(let start, _) = item { return start }
            return nil
        }
        let summary = (try? String(contentsOf: VideoStore.summaryURL(folder), encoding: .utf8)) ?? ""
        detail = Detail(id: record.id, paragraphs: paragraphs, starts: starts,
                        slides: MCPConnector.safeSlides(in: folder),
                        summary: summary.trimmingCharacters(in: .whitespacesAndNewlines),
                        snapshots: VideoStore.mediaItems(in: VideoStore.snapshotsFolder(folder), pathExtension: "jpg"),
                        clips: VideoStore.mediaItems(in: VideoStore.clipsFolder(folder), pathExtension: "mp4"),
                        hasVideo: FileManager.default.fileExists(atPath: VideoStore.videoURL(folder).path),
                        canSummarize: MeetingSummarizer.hasEnoughContent(VideoStore.summaryTranscript(segments)))
    }

    func clear() { detail = nil }
}

/// One player for the page: the open video's picture and sound as one composition. Nothing loads until play or a
/// click on a transcript line, so opening a video costs nothing.
@MainActor
final class VideoPlayback: ObservableObject {
    static let shared = VideoPlayback()

    let player = AVPlayer()
    @Published private(set) var videoID: String?
    @Published private(set) var loaded = false
    @Published private(set) var time: Double = 0
    @Published private(set) var failure: String?
    private var observer: Any?
    private var loading: Task<Void, Never>?

    private init() {
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 4), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, self.loaded else { return }
                let seconds = time.seconds.isFinite ? time.seconds : 0
                if abs(seconds - self.time) >= 0.2 { self.time = seconds }
            }
        }
    }

    /// Shows another video: the one playing stops and is unloaded.
    func show(_ id: String?) {
        guard id != videoID else { return }
        loading?.cancel()
        player.pause()
        player.replaceCurrentItem(with: nil)
        videoID = id
        loaded = false
        time = 0
        failure = nil
    }

    /// Plays from `t` (or where it is), loading the video first when needed.
    func play(folder: URL, at t: Double? = nil) {
        if loaded {
            if let t { seek(t) }
            player.play()
            return
        }
        let id = videoID
        loading?.cancel()
        failure = nil
        loading = Task { [weak self] in
            do {
                let composition = try await VideoAnalysis.composition(video: VideoStore.videoURL(folder),
                                                                      audio: VideoStore.audioURL(folder))
                guard let self, !Task.isCancelled, id == self.videoID else { return }
                self.player.replaceCurrentItem(with: AVPlayerItem(asset: composition))
                self.loaded = true
                if let t { self.seek(t) }
                self.player.play()
            } catch {
                // A load of a video no longer open (or cancelled) says nothing about the one shown now.
                guard let self, !Task.isCancelled, id == self.videoID, !VideoTools.isCancellation(error) else { return }
                self.failure = error.localizedDescription
            }
        }
    }

    /// The player's own position, read when asked: `time` is throttled for the transcript highlight and can lag the
    /// frame on screen by a few frames after a pause or a frame step.
    var currentSeconds: Double {
        let seconds = player.currentTime().seconds
        return seconds.isFinite ? max(0, seconds) : time
    }

    func seek(_ t: Double) {
        player.seek(to: CMTime(seconds: max(0, t), preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        time = max(0, t)
    }

    func pause() { player.pause() }
}

/// Small cached thumbnails of the saved images (full-size slides are large).
@MainActor
enum VideoImages {
    /// About 96 MB of decoded thumbnails at most; NSCache alone keeps everything until the system runs short.
    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.totalCostLimit = 96 << 20
        return cache
    }()

    static func image(_ url: URL, maxPixel: Int) -> NSImage? {
        let key = "\(url.path)#\(maxPixel)" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                       kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
        let result = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        cache.setObject(result, forKey: key, cost: image.width * image.height * 4)
        return result
    }
}

// MARK: - Page

/// "Videa" (experimental): YouTube links on the left, the open video on the right with its player, transcript,
/// slides, summary, snapshots and clips. Everything is in the video's folder on this Mac.
struct VideosView: View {
    @ObservedObject var library: VideoLibrary
    @ObservedObject private var tools: VideoTools
    @ObservedObject private var state = VideosViewState.shared
    @ObservedObject private var store = VideoDetailStore.shared

    init(library: VideoLibrary) {
        self.library = library
        _tools = ObservedObject(wrappedValue: library.tools)
    }

    var body: some View {
        HStack(spacing: 0) {
            listColumn
                .frame(minWidth: 240, idealWidth: 280, maxWidth: 300)
                .frame(maxHeight: .infinity)
            Rectangle()
                .fill(Color.secondary.opacity(0.12))
                .frame(width: 1)
            detailColumn
                .frame(minWidth: 340, maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear {
            if state.selectedID == nil || library.record(state.selectedID ?? "") == nil {
                state.select(library.videos.first?.id)
            }
            VideoPlayback.shared.show(state.selectedID)
        }
        .onDisappear { VideoPlayback.shared.pause() }
        .onChange(of: state.selectedID) { _, id in VideoPlayback.shared.show(id) }
        .alert(L10n.t("Smazat video?"), isPresented: Binding(
            get: { state.pendingDelete != nil },
            set: { if !$0 { state.pendingDelete = nil } }
        ), presenting: state.pendingDelete.flatMap { library.record($0) }) { record in
            Button(L10n.t("Přesunout do Koše"), role: .destructive) { delete(record.id) }
            Button(L10n.t("Zrušit"), role: .cancel) { state.pendingDelete = nil }
        } message: { record in
            Text(L10n.f("„%@“: video, přepis, slidy, snímky i výstřižky se přesunou do Koše.", record.displayTitle))
        }
    }

    // MARK: Left column

    private var listColumn: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(L10n.t("Videa"))
                    .font(.fig(30, .bold))
                    .lineLimit(1)
                    .fixedSize()
                Text(L10n.t("experimentální"))
                    .font(.fig(10, .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.secondary.opacity(0.12)))
                Spacer(minLength: 0)
            }
            .padding(.top, 6)

            linkField
            // Installed tools show the card only while they work; a failed update is reported in Settings.
            if !tools.isInstalled || tools.phase.isActive {
                toolsCard
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if library.videos.isEmpty {
                        Text(L10n.t("Zatím žádná videa. Vlož odkaz na YouTube nahoře nebo ho sem přetáhni."))
                            .font(.fig(13))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 8)
                    }
                    ForEach(library.videos) { record in
                        row(record)
                    }
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 18)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Theme.accentDeep.opacity(state.dropTargeted ? 0.6 : 0), style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                .padding(6)
        )
        .onDrop(of: [.url, .plainText], isTargeted: $state.dropTargeted) { providers in
            handleDrop(providers)
        }
        // Delete key (⌘⌫ in the Edit menu) asks to delete the open video, like the menu item.
        .onDeleteCommand {
            if let id = state.selectedID, library.record(id) != nil { state.pendingDelete = id }
        }
    }

    private var linkField: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                TextField(L10n.t("Odkaz na YouTube video"), text: $state.link)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        if !state.link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { add(state.link) }
                    }
                    // The message was about the text before the edit.
                    .onChange(of: state.link) { _, _ in state.linkError = nil }
                Button(L10n.t("Přidat")) { add(state.link) }
                    .buttonStyle(PaletteButtonStyle(prominent: true))
                    .disabled(state.link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if let error = state.linkError {
                Text(error)
                    .font(.fig(12))
                    .foregroundStyle(Theme.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// First use: yt-dlp and deno are downloaded on request (or with the first video), with their progress.
    private var toolsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "shippingbox")
                    .foregroundStyle(Theme.accentDeep)
                Text(L10n.t("Nástroje pro videa"))
                    .font(.fig(14, .semibold))
            }
            if !tools.isInstalled {
                Text(L10n.t("Pro videa potřebuju stáhnout nástroje yt-dlp a deno (asi 80 MB). Stahují se jen z GitHubu a před každým spuštěním se ověří kontrolním součtem."))
                    .font(.fig(12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if case .downloading(_, let fraction) = tools.phase {
                ProgressView(value: fraction).tint(Theme.accentDeep)
            } else if tools.phase.isActive {
                ProgressView().controlSize(.small)
            }
            if let label = tools.phase.label {
                Text(label)
                    .font(.fig(12))
                    .foregroundStyle(isFailed(tools.phase) ? Theme.red : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !tools.isInstalled && !tools.phase.isActive {
                Button(isFailed(tools.phase) ? L10n.t("Zkusit znovu") : L10n.t("Stáhnout nástroje")) {
                    Task { try? await tools.ensureInstalled() }
                }
                .buttonStyle(PaletteButtonStyle(prominent: true))
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.accent.opacity(0.12)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Theme.accentDeep.opacity(0.15), lineWidth: 1))
    }

    private func isFailed(_ phase: VideoTools.Phase) -> Bool {
        if case .failed = phase { return true }
        return false
    }

    private func row(_ record: VideoRecord) -> some View {
        let selected = state.selectedID == record.id
        let hovered = state.hoveredID == record.id
        return Button {
            state.select(record.id)
        } label: {
            HStack(alignment: .top, spacing: 10) {
                thumbnail(record)
                    .frame(width: 72, height: 41)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    Text(record.displayTitle)
                        .font(.fig(13, selected ? .semibold : .medium))
                        .foregroundStyle(selected ? Theme.accentDeep : .primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    let details = [record.channel, record.duration > 0 ? VideoTime.clock(record.duration) : nil]
                        .compactMap { $0 }.joined(separator: " · ")
                    // No metadata yet: no empty line under the title.
                    if !details.isEmpty {
                        Text(details)
                            .font(.fig(11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    if record.status != .done {
                        statusChip(record)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(selected ? Theme.accentDeep.opacity(0.13) : (hovered ? Color.primary.opacity(0.05) : Color.clear))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside { state.hoveredID = record.id } else if state.hoveredID == record.id { state.hoveredID = nil }
        }
        .contextMenu { VideoActions(record: record, library: library, state: state) }
    }

    @ViewBuilder
    private func thumbnail(_ record: VideoRecord) -> some View {
        if let folder = library.folder(record.id), let image = VideoImages.image(VideoStore.thumbURL(folder), maxPixel: 240) {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fill)
        } else {
            ZStack {
                Color.primary.opacity(0.06)
                Image(systemName: record.status == .failed ? "exclamationmark.triangle"
                      : record.status == .stopped ? "pause.rectangle" : "play.rectangle")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// "Stahuji 42 %", "Přepisuji 3/12 · čeká na schůzku", "Selhalo".
    private func statusChip(_ record: VideoRecord) -> some View {
        let progress = library.progress[record.id]
        var text = record.status.label
        if let fraction = progress?.fraction, record.status.isActive { text += " \(Int(fraction * 100)) %" }
        if progress?.waitingForRecording == true { text += " · " + L10n.t("čeká na schůzku") }
        // Failed in red; stopped by the user in gray (not an error); working in the accent.
        let color: Color = record.status == .failed ? Theme.red : (record.status == .stopped ? .secondary : Theme.accentDeep)
        return HStack(spacing: 5) {
            if record.status.isActive && record.status != .queued {
                ProgressView().controlSize(.mini)
            }
            Text(text)
                .font(.fig(10, .semibold))
                .lineLimit(1)
        }
        .foregroundStyle(color)
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(Capsule().fill(color.opacity(0.12)))
    }

    // MARK: Right column

    @ViewBuilder
    private var detailColumn: some View {
        if let id = state.selectedID, let record = library.record(id), let folder = library.folder(id) {
            VideoDetail(record: record, folder: folder, library: library, state: state, store: store)
                .id(id)
        } else if library.videos.isEmpty {
            ContentUnavailableView(
                L10n.t("Přidej první video"),
                systemImage: "play.rectangle",
                description: Text(L10n.t("Vlož vlevo odkaz na video na YouTube. Dictum ho stáhne, přepíše, najde v něm slidy a napíše shrnutí, všechno na tomto Macu."))
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView(
                L10n.t("Vyber video"),
                systemImage: "play.rectangle",
                description: Text(L10n.t("Přehrávač, přepis, slidy a shrnutí se zobrazí tady."))
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: Actions

    private func add(_ text: String) {
        do {
            // Pasted or dropped with words around it ("Koukni: https://youtu.be/…"): the link alone.
            let id = try library.add(url: YouTubeLink.extract(text))
            state.link = ""
            state.linkError = nil
            state.select(id)
        } catch {
            state.linkError = error.localizedDescription
        }
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first else { return false }
        if provider.canLoadObject(ofClass: URL.self) {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let text = url?.absoluteString else { return }
                Task { @MainActor in add(text) }
            }
            return true
        }
        if provider.canLoadObject(ofClass: String.self) {
            _ = provider.loadObject(ofClass: String.self) { text, _ in
                guard let text else { return }
                Task { @MainActor in add(text) }
            }
            return true
        }
        return false
    }

    private func delete(_ id: String) {
        state.pendingDelete = nil
        if state.selectedID == id {
            VideoPlayback.shared.show(nil)
            store.clear()
        }
        Task {
            do {
                try await library.delete(id: id)
                if state.selectedID == id { state.select(library.videos.first?.id) }
            } catch {
                // Still there and still open: its page comes back (it was cleared for the delete).
                if state.selectedID == id, let record = library.record(id), let folder = library.folder(id) {
                    VideoPlayback.shared.show(id)
                    store.load(record, folder: folder)
                }
                state.notice = .init(text: L10n.f("Video se nepodařilo smazat: %@", error.localizedDescription), isError: true)
            }
        }
    }
}

/// What can be done with one video: in its row's context menu and in the "…" menu of its page.
private struct VideoActions: View {
    let record: VideoRecord
    @ObservedObject var library: VideoLibrary
    @ObservedObject var state: VideosViewState

    var body: some View {
        Button(L10n.t("Otevřít na YouTube")) {
            // Rebuilt from the validated id, never the URL stored in video.json.
            if YouTubeLink.isValidID(record.id), let url = URL(string: YouTubeLink(id: record.id).url) { NSWorkspace.shared.open(url) }
        }
        Button(L10n.t("Zobrazit ve Finderu")) {
            if let folder = library.folder(record.id) { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
        }
        if record.status == .failed {
            Button(L10n.t("Zkusit znovu")) { library.retry(id: record.id) }
        }
        if record.status == .stopped {
            Button(L10n.t("Pokračovat")) { library.retry(id: record.id) }
        }
        if record.status.isActive {
            Button(L10n.t("Zastavit zpracování")) { library.cancel(id: record.id) }
        }
        Divider()
        Button(L10n.t("Smazat video…"), role: .destructive) { state.pendingDelete = record.id }
    }
}

extension VideoRecord.Kind {
    /// "1 slide, …", "3 slidy, …", "5 slidů, …" (key frames for a screen recording).
    func slideCountLine(_ count: Int) -> String {
        let number = self == .screen
            ? MeetingInsightsPage.plural(count, "klíčový záběr", "klíčové záběry", "klíčových záběrů")
            : MeetingInsightsPage.plural(count, "slide", "slidy", "slidů")
        return number + ", " + L10n.t("klikni pro přehrání od toho místa")
    }
}

// MARK: - Detail

private struct VideoDetail: View {
    let record: VideoRecord
    let folder: URL
    @ObservedObject var library: VideoLibrary
    @ObservedObject var state: VideosViewState
    @ObservedObject var store: VideoDetailStore

    /// Files are read again when the video moves on a step or a snapshot/clip is saved.
    private var reloadKey: String {
        "\(record.id)|\(record.status.rawValue)|\(record.transcriptSource ?? "")|\(record.kind.rawValue)|\(state.revision)"
    }

    var body: some View {
        let detail = store.detail?.id == record.id ? store.detail : nil
        VStack(alignment: .leading, spacing: 0) {
            header
            PlayerPane(record: record, folder: folder, hasVideo: detail?.hasVideo ?? false)
                .padding(.top, 14)
            VideoActionRow(record: record, folder: folder, hasVideo: detail?.hasVideo ?? false, library: library, state: state)
                .padding(.top, 10)
            if let notice = state.notice {
                noticeLine(notice)
                    .padding(.top, 6)
            }
            tabs(detail)
                .padding(.top, 16)
            ScrollView {
                tabContent(detail)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .padding(.top, 14)
                    .padding(.bottom, 8)
            }
            .frame(maxHeight: .infinity)
        }
        .padding(.horizontal, 26)
        .padding(.top, 22)
        .padding(.bottom, 12)
        .onChange(of: reloadKey, initial: true) { _, _ in store.load(record, folder: folder) }
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(record.displayTitle)
                    .font(.fig(22, .semibold))
                    .lineLimit(2)
                    .textSelection(.enabled)
                Spacer(minLength: 0)
                // The row's context menu, for whoever does not right-click.
                Menu {
                    VideoActions(record: record, library: library, state: state)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(L10n.t("Další akce"))
                .accessibilityLabel(L10n.t("Další akce"))
            }
            HStack(spacing: 8) {
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.fig(12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if record.status != .done {
                    statusLine
                }
                Spacer(minLength: 0)
            }
            if record.status == .failed, let error = record.error {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(error)
                        .font(.fig(12))
                        .lineLimit(3)
                        .textSelection(.enabled)
                    Spacer(minLength: 0)
                    // Trying again cannot open a private or blocked video (the row's menu still offers it).
                    if record.errorIsPermanent != true {
                        Button(L10n.t("Zkusit znovu")) { library.retry(id: record.id) }
                            .buttonStyle(PaletteButtonStyle(prominent: true))
                    }
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.orange.opacity(0.08)))
            }
        }
    }

    private var subtitle: String {
        var parts: [String] = []
        if let channel = record.channel { parts.append(channel) }
        if let date = Self.uploadDate(record.uploadDate) { parts.append(date) }
        if record.duration > 0 { parts.append(VideoTime.clock(record.duration)) }
        if let source = record.transcriptSourceLabel { parts.append(source) }
        return parts.joined(separator: " · ")
    }

    /// yyyyMMdd → "d. M. yyyy" (Czech) or "MMM d, yyyy".
    static func uploadDate(_ raw: String?) -> String? {
        guard let raw, raw.count == 8 else { return nil }
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.dateFormat = "yyyyMMdd"
        guard let date = parser.date(from: raw) else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: L10n.language == "en" ? "en_US" : "cs_CZ")
        formatter.dateFormat = L10n.language == "en" ? "MMM d, yyyy" : "d. M. yyyy"
        return formatter.string(from: date)
    }

    private var statusLine: some View {
        let progress = library.progress[record.id]
        var text = record.status.label
        if let fraction = progress?.fraction, record.status.isActive { text += " \(Int(fraction * 100)) %" }
        if progress?.waitingForRecording == true { text += " · " + L10n.t("čeká na schůzku") }
        return HStack(spacing: 8) {
            if record.status.isActive {
                ProgressView().controlSize(.mini)
            }
            Text(text)
                .font(.fig(11, .semibold))
                .foregroundStyle(record.status == .failed ? Theme.red : (record.status == .stopped ? .secondary : Theme.accentDeep))
            if record.status.isActive {
                Button(L10n.t("Zastavit")) { library.cancel(id: record.id) }
                    .buttonStyle(.borderless)
                    .font(.fig(11, .medium))
            }
            if record.status == .stopped {
                Button(L10n.t("Pokračovat")) { library.retry(id: record.id) }
                    .buttonStyle(.borderless)
                    .font(.fig(11, .medium))
            }
        }
    }

    /// "00:10 – 00:25 (15 s)", or "od 00:10" while the end is not marked.
    static func clipLabel(start: Double, end: Double?) -> String {
        guard let end else { return L10n.f("od %@", VideoTime.clock(start)) }
        return "\(VideoTime.clock(start)) – \(VideoTime.clock(end)) (\(Int((end - start).rounded())) s)"
    }

    private func noticeLine(_ notice: VideosViewState.Notice) -> some View {
        HStack(spacing: 8) {
            Image(systemName: notice.isError ? "exclamationmark.circle" : "checkmark.circle")
                .foregroundStyle(notice.isError ? Theme.red : Theme.live)
            Text(notice.text)
                .font(.fig(12))
                .foregroundStyle(notice.isError ? Theme.red : .secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            if let file = notice.file {
                Button(L10n.t("Zobrazit ve Finderu")) { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                    .buttonStyle(.borderless)
                    .font(.fig(12, .medium))
            }
            Spacer(minLength: 0)
        }
    }

    // MARK: Tabs

    private func currentTab(_ detail: VideoDetailStore.Detail?) -> VideosViewState.Tab {
        if let chosen = state.tabs[record.id] { return chosen }
        return detail?.summary.isEmpty == false ? .summary : .transcript
    }

    private func tabs(_ detail: VideoDetailStore.Detail?) -> some View {
        let current = currentTab(detail)
        let slideCount = detail?.slides.count ?? 0
        let mediaCount = (detail?.snapshots.count ?? 0) + (detail?.clips.count ?? 0)
        return HStack(alignment: .bottom, spacing: 22) {
            tabButton(L10n.t("Shrnutí"), symbol: "sparkles", tab: .summary, current: current)
            tabButton(L10n.t("Přepis"), symbol: nil, tab: .transcript, current: current)
            tabButton(record.kind.slidesTitle + (slideCount > 0 ? " \(slideCount)" : ""), symbol: nil, tab: .slides, current: current)
            tabButton(L10n.t("Snímky a výstřižky") + (mediaCount > 0 ? " \(mediaCount)" : ""), symbol: nil, tab: .media, current: current)
            Spacer(minLength: 0)
        }
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.secondary.opacity(0.14)).frame(height: 1)
        }
    }

    private func tabButton(_ title: String, symbol: String?, tab: VideosViewState.Tab, current: VideosViewState.Tab) -> some View {
        let selected = tab == current
        return Button {
            state.tabs[record.id] = tab
        } label: {
            VStack(spacing: 8) {
                HStack(spacing: 5) {
                    if let symbol {
                        Image(systemName: symbol).font(.system(size: 11, weight: .semibold))
                    }
                    Text(title).font(.fig(14, selected ? .semibold : .medium))
                }
                .foregroundStyle(selected ? Color.primary : Color.secondary)
                Rectangle()
                    .fill(selected ? Theme.accentDeep : Color.clear)
                    .frame(height: 2)
            }
            .fixedSize()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func tabContent(_ detail: VideoDetailStore.Detail?) -> some View {
        switch currentTab(detail) {
        case .summary:
            if let summary = detail?.summary, !summary.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    summaryError
                    SummaryCards(markdown: summary)
                    if record.status == .done {
                        summaryButton(L10n.t("Znovu shrnout"), prominent: false)
                    }
                }
            } else if record.status.isActive || record.status == .stopped {
                placeholder(L10n.t("Shrnutí se napíše, až bude video zpracované."))
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    if record.status == .done, record.error != nil {
                        summaryError
                    } else {
                        placeholder(L10n.t("Shrnutí není: video je na shrnutí moc krátké, nebo model pro souhrny nebyl dostupný."))
                    }
                    if record.status == .done, detail?.canSummarize == true {
                        summaryButton(L10n.t("Shrnout"), prominent: true)
                    }
                }
            }
        case .transcript:
            if let detail, !detail.paragraphs.isEmpty {
                VideoTranscriptList(detail: detail, folder: folder, hasVideo: detail.hasVideo)
            } else {
                placeholder(record.status.isActive ? L10n.t("Přepis se připravuje.") : L10n.t("Video nemá přepis."))
            }
        case .slides:
            slidesTab(detail)
        case .media:
            mediaTab(detail)
        }
    }

    /// Why the last summary attempt failed (a done video keeps its message until a summary is written).
    @ViewBuilder
    private var summaryError: some View {
        if record.status == .done, let error = record.error {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "exclamationmark.circle").foregroundStyle(Theme.red)
                Text(error)
                    .font(.fig(12))
                    .foregroundStyle(Theme.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
    }

    private func summaryButton(_ title: String, prominent: Bool) -> some View {
        Button(title) { library.summarize(id: record.id) }
            .buttonStyle(PaletteButtonStyle(prominent: prominent))
            .fixedSize()
            .help(L10n.t("Shrnutí se napíše na tomto Macu"))
    }

    private func placeholder(_ text: String) -> some View {
        Text(text)
            .font(.fig(13))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 6)
    }

    // MARK: Slides

    @ViewBuilder
    private func slidesTab(_ detail: VideoDetailStore.Detail?) -> some View {
        let slides = detail?.slides ?? []
        if slides.isEmpty, let error = record.analysisError, !record.status.isActive {
            // The search failed; the rest of the video is done. A retry runs only the search.
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "exclamationmark.circle").foregroundStyle(Theme.red)
                    Text(L10n.f("Slidy se nepodařilo najít: %@", error))
                        .font(.fig(12))
                        .foregroundStyle(Theme.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                if detail?.hasVideo == true {
                    Button(L10n.t("Znovu hledat slidy")) { library.retry(id: record.id) }
                        .buttonStyle(PaletteButtonStyle(prominent: true))
                        .fixedSize()
                }
            }
        } else if slides.isEmpty {
            placeholder(record.status.isActive
                        ? L10n.t("Slidy se hledají, až se video stáhne.")
                        : L10n.t("Ve videu nejsou nehybné obrazovky (slidy)."))
        } else {
            VStack(alignment: .leading, spacing: 12) {
                let count = Text(record.kind.slideCountLine(slides.count))
                    .font(.fig(12))
                    .foregroundStyle(.secondary)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        count.lineLimit(1).fixedSize()
                        Spacer(minLength: 0)
                        slideButtons
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        count.fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 8) { slideButtons }
                    }
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 190, maximum: 320), spacing: 12, alignment: .top)],
                          alignment: .leading, spacing: 14) {
                    ForEach(slides, id: \.file) { slide in
                        slideCard(slide, hasVideo: detail?.hasVideo ?? false)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var slideButtons: some View {
        Button(L10n.t("Exportovat PDF")) { exportPDF() }
            .buttonStyle(PaletteButtonStyle(prominent: false))
            .fixedSize()
            .disabled(state.isWorking(record.id, "pdf"))
        Button(L10n.t("Zobrazit ve Finderu")) {
            NSWorkspace.shared.activateFileViewerSelecting([VideoStore.slidesFolder(folder)])
        }
        .buttonStyle(PaletteButtonStyle(prominent: false))
        .fixedSize()
    }

    private func slideCard(_ slide: VideoSlide, hasVideo: Bool) -> some View {
        let expanded = state.expandedSlide == slide.file
        let text = slide.ocrText.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading, spacing: 6) {
            Button {
                if hasVideo { VideoPlayback.shared.play(folder: folder, at: slide.t) }
            } label: {
                ZStack(alignment: .bottomLeading) {
                    if let image = VideoImages.image(folder.appendingPathComponent(slide.file), maxPixel: 640) {
                        Image(nsImage: image)
                            .resizable()
                            .aspectRatio(16 / 9, contentMode: .fit)
                    } else {
                        Color.primary.opacity(0.06).aspectRatio(16 / 9, contentMode: .fit)
                    }
                    Text(slide.time)
                        .font(.fig(11, .semibold))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.black.opacity(0.6)))
                        .padding(6)
                }
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(Color.primary.opacity(0.08), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .help(text.isEmpty ? L10n.t("Přehrát od tohoto místa") : text)
            .contextMenu {
                Button(L10n.t("Otevřít obrázek")) { NSWorkspace.shared.open(folder.appendingPathComponent(slide.file)) }
                Button(L10n.t("Zobrazit ve Finderu")) {
                    NSWorkspace.shared.activateFileViewerSelecting([folder.appendingPathComponent(slide.file)])
                }
                if !text.isEmpty {
                    Button(L10n.t("Kopírovat text")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                    }
                }
            }
            if !slide.alsoAt.isEmpty {
                Text(L10n.f("Znovu v %@", slide.alsoAt.joined(separator: ", ")))
                    .font(.fig(11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if !text.isEmpty {
                Text(text)
                    .font(.fig(11))
                    .foregroundStyle(.secondary)
                    .lineLimit(expanded ? nil : 2)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Button(expanded ? L10n.t("Méně") : L10n.t("Celý text")) {
                    state.expandedSlide = expanded ? nil : slide.file
                }
                .buttonStyle(.borderless)
                .font(.fig(11, .medium))
            }
        }
    }

    /// Written off the main thread; the button is off and the spinner shows meanwhile.
    private func exportPDF() {
        let id = record.id
        let key = VideosViewState.key(id, "pdf")
        state.working.insert(key)
        Task {
            defer { state.working.remove(key) }
            do {
                let url = try await library.exportPDF(id: id)
                guard state.selectedID == id else { return }
                state.notice = .init(text: L10n.f("PDF uloženo: %@", url.lastPathComponent), isError: false, file: url)
                NSWorkspace.shared.open(url)
            } catch {
                guard state.selectedID == id else { return }
                state.notice = .init(text: L10n.f("PDF se nepodařilo uložit: %@", error.localizedDescription), isError: true)
            }
        }
    }

    // MARK: Snapshots and clips

    @ViewBuilder
    private func mediaTab(_ detail: VideoDetailStore.Detail?) -> some View {
        let snapshots = detail?.snapshots ?? [], clips = detail?.clips ?? []
        if snapshots.isEmpty && clips.isEmpty {
            placeholder(L10n.t("Zatím žádné snímky ani výstřižky. Tlačítkem Snímek uložíš aktuální záběr, výstřižek označíš začátkem a koncem."))
        } else {
            VStack(alignment: .leading, spacing: 16) {
                if !snapshots.isEmpty {
                    sectionTitle(L10n.t("Snímky"), folder: VideoStore.snapshotsFolder(folder))
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 150, maximum: 240), spacing: 10, alignment: .top)],
                              alignment: .leading, spacing: 10) {
                        ForEach(snapshots, id: \.url) { item in
                            snapshotCard(item, hasVideo: detail?.hasVideo ?? false)
                        }
                    }
                }
                if !clips.isEmpty {
                    sectionTitle(L10n.t("Výstřižky"), folder: VideoStore.clipsFolder(folder))
                    VStack(spacing: 6) {
                        ForEach(clips, id: \.url) { item in
                            clipRow(item)
                        }
                    }
                }
            }
        }
    }

    private func sectionTitle(_ title: String, folder: URL) -> some View {
        HStack {
            Text(title)
                .font(.fig(11, .semibold))
                .tracking(0.8)
                .textCase(.uppercase)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Button(L10n.t("Zobrazit ve Finderu")) { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
                .buttonStyle(.borderless)
                .font(.fig(12, .medium))
        }
    }

    private func snapshotCard(_ item: VideoMediaItem, hasVideo: Bool) -> some View {
        Button {
            if hasVideo { VideoPlayback.shared.play(folder: folder, at: item.t) }
        } label: {
            ZStack(alignment: .bottomLeading) {
                if let image = VideoImages.image(item.url, maxPixel: 480) {
                    Image(nsImage: image).resizable().aspectRatio(16 / 9, contentMode: .fit)
                } else {
                    Color.primary.opacity(0.06).aspectRatio(16 / 9, contentMode: .fit)
                }
                Text(VideoTime.clock(item.t))
                    .font(.fig(11, .semibold))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.black.opacity(0.6)))
                    .padding(6)
            }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(item.url.lastPathComponent)
        .contextMenu {
            Button(L10n.t("Otevřít obrázek")) { NSWorkspace.shared.open(item.url) }
            Button(L10n.t("Zobrazit ve Finderu")) { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
        }
    }

    private func clipRow(_ item: VideoMediaItem) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "film")
                .foregroundStyle(Theme.accentDeep)
                .frame(width: 22)
            Text(Self.clipLabel(start: item.t, end: item.end ?? item.t))
                .font(.fig(13, .medium))
                .monospacedDigit()
            Text(item.url.lastPathComponent)
                .font(.fig(11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 0)
            Button(L10n.t("Přehrát")) { NSWorkspace.shared.open(item.url) }
                .buttonStyle(.borderless)
                .font(.fig(12, .medium))
            Button(L10n.t("Zobrazit ve Finderu")) { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
                .buttonStyle(.borderless)
                .font(.fig(12, .medium))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.035)))
    }
}

// MARK: - Snapshot and clip

/// Snímek and the clip marks. They read the player's own clock when clicked, so they need the video playing (or
/// paused) in the player: before that there is no frame on screen to take, only the poster.
private struct VideoActionRow: View {
    let record: VideoRecord
    let folder: URL
    let hasVideo: Bool
    @ObservedObject var library: VideoLibrary
    @ObservedObject var state: VideosViewState
    @ObservedObject private var playback = VideoPlayback.shared

    /// The video is loaded in the player, so the frame on screen is the player's.
    private var ready: Bool { hasVideo && playback.loaded && playback.videoID == record.id }

    /// Why the buttons are off: no file yet, or no frame on screen yet.
    private func help(_ text: String) -> String {
        if !hasVideo { return text }
        return ready ? text : L10n.t("Nejdřív spusť přehrávání")
    }

    /// The buttons stay on one line each; when the column is narrow, the clip range and the spinner go under them.
    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                actionButtons
                clipStatus
                Spacer(minLength: 0)
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    actionButtons
                    Spacer(minLength: 0)
                }
                HStack(spacing: 8) {
                    clipStatus
                    Spacer(minLength: 0)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    snapshotButton
                    clipStatus
                    Spacer(minLength: 0)
                }
                HStack(spacing: 8) {
                    clipButtons()
                    Spacer(minLength: 0)
                }
            }
            // Narrowest: the clip buttons as symbols (their full names in the tooltips and for VoiceOver).
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    snapshotButton
                    clipButtons(compact: true)
                    Spacer(minLength: 0)
                }
                HStack(spacing: 8) {
                    clipStatus
                    Spacer(minLength: 0)
                }
            }
        }
    }

    @ViewBuilder
    private var actionButtons: some View {
        snapshotButton
        clipButtons()
    }

    private var snapshotButton: some View {
        Button {
            snapshot()
        } label: {
            Label(L10n.t("Snímek"), systemImage: "camera").lineLimit(1)
        }
        .buttonStyle(PaletteButtonStyle(prominent: false))
        .fixedSize()
        .disabled(!ready || state.isWorking(record.id, "snapshot"))
        .help(help(L10n.t("Uloží aktuální záběr v plném rozlišení")))
    }

    @ViewBuilder
    private func clipButtons(compact: Bool = false) -> some View {
        Button {
            let now = playback.currentSeconds
            state.clipStart = now
            if let end = state.clipEnd, end <= now { state.clipEnd = nil }
        } label: {
            if compact { Image(systemName: "flag") } else { Text(L10n.t("Začátek výstřižku")).lineLimit(1) }
        }
        .buttonStyle(PaletteButtonStyle(prominent: false))
        .fixedSize()
        .disabled(!ready)
        .help(help(L10n.t("Začátek výstřižku")))
        .accessibilityLabel(L10n.t("Začátek výstřižku"))
        Button {
            state.clipEnd = playback.currentSeconds
        } label: {
            if compact { Image(systemName: "flag.checkered") } else { Text(L10n.t("Konec výstřižku")).lineLimit(1) }
        }
        .buttonStyle(PaletteButtonStyle(prominent: false))
        .fixedSize()
        .disabled(!ready || state.clipStart == nil)
        .help(help(L10n.t("Konec výstřižku")))
        .accessibilityLabel(L10n.t("Konec výstřižku"))
        Button {
            saveClip()
        } label: {
            if compact {
                Image(systemName: "scissors")
            } else {
                Label(L10n.t("Uložit výstřižek"), systemImage: "scissors").lineLimit(1)
            }
        }
        .help(L10n.t("Uložit výstřižek"))
        .accessibilityLabel(L10n.t("Uložit výstřižek"))
        .buttonStyle(PaletteButtonStyle(prominent: true))
        .fixedSize()
        .disabled(!hasVideo || state.clipStart == nil || state.clipEnd == nil || clipProblem != nil
                  || state.isWorking(record.id, "clip"))
    }

    /// What is wrong with the marked range (too long, end before start), before the save is clicked.
    private var clipProblem: String? {
        guard let start = state.clipStart, let end = state.clipEnd else { return nil }
        if case .failure(let problem) = ClipRange.validate(start: start, end: end, duration: record.duration) {
            return problem.localizedDescription
        }
        return nil
    }

    @ViewBuilder
    private var clipStatus: some View {
        if let start = state.clipStart {
            Text(VideoDetail.clipLabel(start: start, end: state.clipEnd))
                .font(.fig(12))
                .foregroundStyle(clipProblem == nil ? Color.secondary : Theme.red)
                .lineLimit(1)
                .monospacedDigit()
                .fixedSize()
                .help(clipProblem ?? "")
            if let clipProblem {
                Text(clipProblem)
                    .font(.fig(12))
                    .foregroundStyle(Theme.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        if state.isWorking(record.id) {
            ProgressView().controlSize(.small)
        }
    }

    private func snapshot() {
        let id = record.id, t = playback.currentSeconds
        let key = VideosViewState.key(id, "snapshot")
        state.working.insert(key)
        Task {
            defer { state.working.remove(key) }
            do {
                let url = try await library.snapshot(id: id, at: t)
                // Another video opened meanwhile: its page is left alone.
                guard state.selectedID == id else { return }
                state.notice = .init(text: L10n.f("Snímek uložen: %@", url.lastPathComponent), isError: false, file: url)
                state.revision += 1
            } catch {
                guard state.selectedID == id else { return }
                state.notice = .init(text: L10n.f("Snímek se nepodařilo uložit: %@", error.localizedDescription), isError: true)
            }
        }
    }

    private func saveClip() {
        guard let start = state.clipStart, let end = state.clipEnd else { return }
        if case .failure(let problem) = ClipRange.validate(start: start, end: end, duration: record.duration) {
            state.notice = .init(text: problem.localizedDescription, isError: true)
            return
        }
        let id = record.id
        let key = VideosViewState.key(id, "clip")
        state.working.insert(key)
        Task {
            defer { state.working.remove(key) }
            do {
                let url = try await library.exportClip(id: id, from: start, to: end)
                // Another video opened meanwhile: its clip marks and notice are left alone.
                guard state.selectedID == id else { return }
                state.notice = .init(text: L10n.f("Výstřižek uložen: %@", url.lastPathComponent), isError: false, file: url)
                state.clipStart = nil
                state.clipEnd = nil
                state.revision += 1
            } catch {
                guard state.selectedID == id else { return }
                state.notice = .init(text: L10n.f("Výstřižek se nepodařilo uložit: %@", error.localizedDescription), isError: true)
            }
        }
    }
}

// MARK: - Player

/// The player, or before the first play the thumbnail with a play button (nothing loads until then).
private struct PlayerPane: View {
    let record: VideoRecord
    let folder: URL
    let hasVideo: Bool
    @ObservedObject private var playback = VideoPlayback.shared

    var body: some View {
        ZStack {
            Color.black
            if playback.loaded && playback.videoID == record.id {
                PlayerSurface(player: playback.player)
            } else {
                poster
            }
        }
        .aspectRatio(16 / 9, contentMode: .fit)
        .frame(maxWidth: .infinity, maxHeight: 300)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var poster: some View {
        ZStack {
            if let image = VideoImages.image(VideoStore.thumbURL(folder), maxPixel: 1280) {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .opacity(0.85)
            }
            if hasVideo {
                Button {
                    VideoPlayback.shared.play(folder: folder)
                } label: {
                    Image(systemName: "play.fill")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 64, height: 64)
                        .background(Circle().fill(Color.black.opacity(0.55)))
                }
                .buttonStyle(.plain)
                .help(L10n.t("Přehrát"))
                .accessibilityLabel(L10n.t("Přehrát"))
            } else {
                Text(record.status.isActive ? L10n.t("Video se připravuje…") : L10n.t("Video není stažené."))
                    .font(.fig(13, .medium))
                    .foregroundStyle(.white.opacity(0.85))
            }
            if let failure = playback.failure, playback.videoID == record.id {
                VStack {
                    Spacer()
                    Text(failure)
                        .font(.fig(12))
                        .foregroundStyle(.white)
                        .padding(8)
                        .background(Capsule().fill(Color.black.opacity(0.6)))
                        .padding(10)
                }
            }
        }
    }
}

private struct PlayerSurface: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .inline
        view.showsFullScreenToggleButton = true
        view.videoGravity = .resizeAspect
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }
}

// MARK: - Transcript

/// The transcript in paragraphs with the chapter headings; a click plays from that line, and the line being
/// played is marked.
private struct VideoTranscriptList: View {
    let detail: VideoDetailStore.Detail
    let folder: URL
    let hasVideo: Bool
    @ObservedObject private var playback = VideoPlayback.shared

    private var currentIndex: Int? {
        guard playback.loaded, playback.videoID == detail.id else { return nil }
        let t = playback.time + 0.3
        return detail.starts.lastIndex { start in start.map { $0 <= t } ?? false }
    }

    @ObservedObject private var state = VideosViewState.shared

    var body: some View {
        let current = currentIndex
        // Inside the page's scroll view: the reader scrolls that one.
        ScrollViewReader { proxy in
            VStack(alignment: .leading, spacing: 6) {
                if playback.loaded, playback.videoID == detail.id {
                    Toggle(L10n.t("Posouvat s přehráváním"), isOn: $state.followPlayback)
                        .toggleStyle(.checkbox)
                        .font(.fig(12))
                        .foregroundStyle(.secondary)
                }
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(detail.paragraphs.enumerated()), id: \.offset) { index, item in
                        Group {
                            switch item {
                            case .chapter(let chapter):
                                chapterHeading(chapter, silent: false)
                            case .silentChapter(let chapter):
                                chapterHeading(chapter, silent: true)
                            case .text(let start, let text):
                                line(start: start, text: text, current: index == current)
                            }
                        }
                        .id(index)
                    }
                }
            }
            // The line being played stays in view (it moves on about every half minute).
            .onChange(of: current) { _, index in
                guard let index, state.followPlayback else { return }
                withAnimation(.easeInOut(duration: 0.25)) { proxy.scrollTo(index, anchor: .center) }
            }
        }
    }

    private func chapterHeading(_ chapter: VideoRecord.Chapter, silent: Bool) -> some View {
        Button {
            if hasVideo { playback.play(folder: folder, at: chapter.start) }
        } label: {
            HStack(spacing: 8) {
                Text(VideoTime.clock(chapter.start))
                    .font(.fig(12, .semibold))
                    .monospacedDigit()
                    .foregroundStyle(Theme.accentDeep)
                Text(chapter.title)
                    .font(.fig(15, .semibold))
                if silent {
                    Text(L10n.t("bez řeči"))
                        .font(.fig(11))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.top, 12)
            .padding(.bottom, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func line(start: Double, text: String, current: Bool) -> some View {
        Button {
            if hasVideo { playback.play(folder: folder, at: start) }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(VideoTime.clock(start))
                    .font(.fig(11, .semibold))
                    .monospacedDigit()
                    .foregroundStyle(current ? Theme.accentDeep : .secondary)
                    .frame(width: 52, alignment: .leading)
                Text(text)
                    .font(.fig(13))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(current ? Theme.accent.opacity(0.22) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(hasVideo ? L10n.t("Přehrát od tohoto místa") : "")
    }
}
