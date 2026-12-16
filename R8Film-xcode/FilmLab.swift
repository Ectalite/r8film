import SwiftUI
import PhotosUI
import Observation
internal import UniformTypeIdentifiers

enum AppTab: Hashable {
    case camera, lab, settings
}

/// Shared navigation state (lets the camera screen hand an image over to the Film Lab).
@MainActor @Observable
final class AppRouter {
    var tab: AppTab = .camera
}

/// State of the Film Lab page: one source image, its film settings and the rendered preview.
@MainActor @Observable
final class FilmLabModel {
    struct Source: Equatable {
        let url: URL
        let name: String
        let isRAW: Bool
    }

    var source: Source?
    /// Undeveloped (original) preview bitmap.
    var original: CGImage? { base?.display }
    /// Decoded source the previews are rendered from.
    var base: PreviewBase?
    /// Preview with the current film settings.
    var preview: CGImage?
    /// Small renders of every look, for the look picker.
    var lookThumbnails: [String: CGImage] = [:]
    /// Settings being edited (sliders move this).
    var settings = FilmSettings()
    /// Settings the preview is rendered with (updated as a slider moves or a look is tapped).
    private(set) var committed = FilmSettings()
    var isLoading = false
    var isExporting = false
    var statusMessage: String?

    let processor = FilmProcessor()
    @ObservationIgnored private var thumbBase: PreviewBase?
    @ObservationIgnored private var rendering = false

    // MARK: Loading

    /// Opens an image file. Files in the temp directory are owned by the lab and deleted when
    /// replaced; others (camera downloads in the cache) are left alone.
    func load(fileURL: URL, name: String? = nil, settings newSettings: FilmSettings? = nil) async {
        if let newSettings {
            settings = newSettings
            commit()
        } else if settings.crop != nil {
            settings.crop = nil   // a crop belongs to one image; the look carries over
            commit()
        }
        if let old = source?.url, old != fileURL, Self.isTemporary(old) { try? FileManager.default.removeItem(at: old) }
        let isRAW = UTType(filenameExtension: fileURL.pathExtension)?.conforms(to: .rawImage) ?? false
        source = Source(url: fileURL, name: name ?? fileURL.lastPathComponent, isRAW: isRAW)
        base = nil
        thumbBase = nil // else the thumbnail task would render the previous image
        preview = nil
        lookThumbnails = [:]
        statusMessage = nil
        isLoading = true
        defer { isLoading = false }
        let current = source
        do {
            // thumbBase first: setting `base` starts the thumbnail task, which needs it
            let thumb = try await processor.previewBase(fileURL: fileURL, isRAW: isRAW, maxSide: 180)
            let full = try await processor.previewBase(fileURL: fileURL, isRAW: isRAW)
            guard source == current else { return } // another image was opened meanwhile
            thumbBase = thumb
            base = full
            await refresh()
        } catch {
            if source == current { statusMessage = error.localizedDescription }
        }
    }

    func load(pickerItem: PhotosPickerItem) async {
        isLoading = true
        do {
            guard let data = try await pickerItem.loadTransferable(type: Data.self) else {
                throw AppError.renderFailed
            }
            // Keep the real file type (e.g. DNG for ProRAW) so RAW files are developed properly.
            let type = pickerItem.supportedContentTypes.first { $0.conforms(to: .rawImage) }
                ?? pickerItem.supportedContentTypes.first
            let ext = type?.preferredFilenameExtension ?? "jpg"
            let url = Self.tempURL(stem: "Photo", ext: ext)
            try data.write(to: url)
            await load(fileURL: url, name: "Photo.\(ext)")
        } catch {
            isLoading = false
            statusMessage = error.localizedDescription
        }
    }

    func load(importedFile url: URL) async {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let copy = Self.tempURL(stem: url.deletingPathExtension().lastPathComponent, ext: url.pathExtension)
            try FileManager.default.copyItem(at: url, to: copy)
            await load(fileURL: copy, name: url.lastPathComponent)
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    private static func isTemporary(_ url: URL) -> Bool {
        let temp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        return url.resolvingSymlinksInPath().path.hasPrefix(temp + "/")
    }

    private static func tempURL(stem: String, ext: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("lab-\(UUID().uuidString.prefix(8))-\(stem)")
            .appendingPathExtension(ext)
    }

    // MARK: Rendering

    /// Only an actual change re-renders.
    func commit() { if committed != settings { committed = settings } }

    /// Renders the preview with the latest settings. While a slider moves, changes arrive faster than
    /// renders finish: one render runs at a time, and when it's done the next one uses whatever the
    /// settings are by then, so the preview follows the finger without a backlog.
    func refresh() async {
        guard !rendering else { return }   // the running loop picks up the newest settings
        rendering = true
        defer { rendering = false }
        var rendered: (FilmSettings, Source?)?
        while let base, rendered.map({ $0.0 != committed || $0.1 != source }) ?? true {
            let settings = committed, current = source
            rendered = (settings, current)
            do {
                let image = try await processor.preview(base: base, settings: settings)
                guard source == current else { continue }   // another image was opened meanwhile
                preview = image
            } catch {
                if source == current, committed == settings { statusMessage = error.localizedDescription }
            }
        }
    }

    /// Renders one small thumbnail per look (strength 100%, no grain/vignette).
    func renderThumbnails(for looks: [FilmLook]) async {
        guard let thumbBase else { return }
        let current = source
        for look in looks where lookThumbnails[look.id] == nil {
            if Task.isCancelled { return }
            let image = try? await processor.preview(base: thumbBase, settings: FilmLook.thumbnailSettings(look))
            guard source == current else { return } // another image was opened meanwhile
            if let image { lookThumbnails[look.id] = image }
        }
    }

    func reset() {
        settings = FilmSettings()
        commit()
    }

    // MARK: Export

    func save() async {
        guard let source else { return }
        isExporting = true
        defer { isExporting = false }
        do {
            let file = try await processor.render(fileURL: source.url, isRAW: source.isRAW, settings: settings)
            let stem = (source.name as NSString).deletingPathExtension
            let suffix = settings.look.map { "_" + $0.name.replacingOccurrences(of: " ", with: "") } ?? "_film"
            let name = "\(stem)\(suffix).\(file.format.fileExtension)"
            try await PhotoSaver.save(image: file.data, name: name)
            statusMessage = "Saved \(name) to Photos."
        } catch {
            statusMessage = error.localizedDescription
        }
    }
}

// MARK: - Film Lab page

struct FilmLabView: View {
    @Environment(FilmLabModel.self) private var lab
    @Environment(CameraViewModel.self) private var camera
    @State private var pickerItem: PhotosPickerItem?
    @State private var importing = false
    @State private var showOriginal = false
    @State private var pickingPhoto = false
    @State private var browsingDownloads = false
    @State private var cropping = false

    var body: some View {
        @Bindable var lab = lab
        NavigationStack {
            Group {
                if lab.source == nil && !lab.isLoading {
                    emptyState
                } else {
                    editor
                }
            }
            .navigationTitle("Film Lab")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                // the empty state has its own buttons
                if lab.source != nil || lab.isLoading {
                    ToolbarItem(placement: .topBarLeading) {
                        Menu("Open", systemImage: "photo.badge.plus") {
                            // A PhotosPicker inside a Menu is torn down with the menu: present it instead.
                            Button("From Photos", systemImage: "photo.on.rectangle") { pickingPhoto = true }
                            Button("From Files", systemImage: "folder") { importing = true }
                            Button("Camera downloads", systemImage: "arrow.down.circle") { browsingDownloads = true }
                        }
                    }
                }
                if lab.source != nil {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Crop", systemImage: "crop") { cropping = true }
                            .disabled(lab.original == nil)
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Reset", systemImage: "arrow.counterclockwise") { lab.reset() }
                        .disabled(lab.settings.isNeutral)
                    }
                }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.image, .rawImage]) { result in
                if case .success(let url) = result { Task { await lab.load(importedFile: url) } }
            }
            .onChange(of: pickerItem) { _, item in
                guard let item else { return }
                pickerItem = nil
                Task { await lab.load(pickerItem: item) }
            }
            .photosPicker(isPresented: $pickingPhoto, selection: $pickerItem, matching: .images)
            .sheet(isPresented: $browsingDownloads) {
                DownloadsView { item in
                    browsingDownloads = false
                    Task { await lab.load(fileURL: item.url, name: item.name) }
                }
            }
            .fullScreenCover(isPresented: $cropping) {
                if let original = lab.original {
                    CropEditor(image: original, crop: lab.settings.crop) { crop in
                        lab.settings.crop = crop
                        lab.commit()
                    }
                }
            }
            .task(id: lab.committed) { await lab.refresh() }
            .task(id: "\(lab.source?.url.path ?? "")|\(lab.original == nil)|\(camera.looks.count)") {
                await lab.renderThumbnails(for: camera.looks)
            }
        }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("Film Lab", systemImage: "camera.filters")
        } description: {
            Text("Pick a photo from your library, a RAW file from Files, or an image downloaded from the camera, and give it a film look.")
        } actions: {
            PhotosPicker(selection: $pickerItem, matching: .images) {
                Text("Choose from Photos")
            }
            .buttonStyle(.borderedProminent)
            Button("Import from Files") { importing = true }
                .buttonStyle(.bordered)
            Button("Open camera downloads") { browsingDownloads = true }
                .buttonStyle(.bordered)
            if let message = lab.statusMessage {
                Text(message).font(.footnote).foregroundStyle(.red)
            }
        }
    }

    private var editor: some View {
        @Bindable var lab = lab
        return VStack(spacing: 12) {
            ZStack(alignment: .topLeading) {
                Color.black.opacity(0.04)
                if let image = showOriginal || lab.preview == nil
                    ? lab.original?.cropped(to: lab.committed.crop) : lab.preview {
                    ZoomableImage(image: image, isZoomed: .constant(false))
                        .id(lab.source?.url)   // a new image starts unzoomed
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if showOriginal {
                    Text("Original")
                        .font(.caption.bold())
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(.black.opacity(0.6), in: Capsule())
                        .foregroundStyle(.white)
                        .padding(8)
                }
            }
            .contentShape(Rectangle())
            .onLongPressGesture(minimumDuration: 0.15, perform: {}, onPressingChanged: { showOriginal = $0 })
            .accessibilityHint("Touch and hold to compare with the original")

            HStack {
                if let source = lab.source {
                    Label(source.name, systemImage: source.isRAW ? "camera.aperture" : "photo")
                        .lineLimit(1)
                    if source.isRAW { Text("RAW").font(.caption2.bold()).foregroundStyle(.secondary) }
                }
                Spacer()
                Text("Hold to compare · pinch to zoom").foregroundStyle(.secondary)
            }
            .font(.caption)
            .padding(.horizontal)

            FilmControls(settings: $lab.settings, looks: camera.looks, thumbnails: lab.lookThumbnails) {
                lab.commit()
            }

            if let message = lab.statusMessage {
                Text(message).font(.footnote).foregroundStyle(.secondary).padding(.horizontal)
            }

            Button {
                Task { await lab.save() }
            } label: {
                if lab.isExporting {
                    ProgressView().frame(maxWidth: .infinity)
                } else {
                    Label("Save to Photos", systemImage: "square.and.arrow.down").frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(lab.isExporting || lab.original == nil)
            .padding([.horizontal, .bottom])
        }
    }
}

// MARK: - Camera downloads

/// Originals downloaded from the camera (kept in the app's cache, not in Photos).
struct DownloadsView: View {
    let open: (DownloadCache.Item) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var confirmingClear = false
    private var cache: DownloadCache { .shared }
    private let columns = [GridItem(.adaptive(minimum: 100), spacing: 2)]

    var body: some View {
        NavigationStack {
            Group {
                if cache.items.isEmpty {
                    ContentUnavailableView("No camera downloads", systemImage: "arrow.down.circle",
                                           description: Text("Images you download in the Camera tab are kept here, outside your photo library."))
                } else {
                    ScrollView {
                        LazyVGrid(columns: columns, spacing: 2) {
                            ForEach(cache.items) { item in
                                Button { open(item) } label: { DownloadThumbnail(item: item) }
                                    .buttonStyle(.plain)
                                    .contextMenu {
                                        Button("Delete", systemImage: "trash", role: .destructive) { cache.delete(item) }
                                    }
                            }
                        }
                        Text("\(cache.items.count) images · \(ByteCountFormatter.string(fromByteCount: cache.totalSize, countStyle: .file)). Touch and hold an image to delete it. iOS may clear these when storage runs low.")
                            .font(.footnote).foregroundStyle(.secondary).padding()
                    }
                }
            }
            .navigationTitle("Camera downloads")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .destructiveAction) {
                    Button("Clear", role: .destructive) { confirmingClear = true }
                        .disabled(cache.items.isEmpty)
                }
            }
            .confirmationDialog("Delete all camera downloads?", isPresented: $confirmingClear, titleVisibility: .visible) {
                Button("Delete \(cache.items.count) images", role: .destructive) { cache.clear() }
            } message: {
                Text("They stay on the camera's card.")
            }
            .onAppear { cache.reload() }
        }
    }
}

private struct DownloadThumbnail: View {
    let item: DownloadCache.Item
    @State private var image: UIImage?

    var body: some View {
        Color.gray.opacity(0.15)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image { Image(uiImage: image).resizable().scaledToFill() } else { ProgressView() }
            }
            .clipped()
            .overlay(alignment: .bottomTrailing) {
                if item.isRAW {
                    Text("RAW").font(.caption2.bold()).padding(3)
                        .background(.black.opacity(0.6)).foregroundStyle(.white)
                }
            }
            .accessibilityLabel(item.name)
            .task(id: item.url) { image = await DownloadCache.shared.thumbnail(for: item) }
    }
}

// MARK: - Shared controls

/// Look picker + strength / grain / vignette sliders. `commit` is called whenever a setting actually
/// changes (look tapped, slider moved) so the preview follows the slider; the owner renders the latest
/// settings and skips values that were overtaken.
struct FilmControls: View {
    @Binding var settings: FilmSettings
    let looks: [FilmLook]
    var thumbnails: [String: CGImage] = [:]
    let commit: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 10) {
                    lookButton(nil)
                    ForEach(looks) { lookButton($0) }
                }
                .padding(.horizontal)
            }

            switch settings.look {
            case .stock(let stock):
                Text(stock.summary).font(.caption).foregroundStyle(.secondary)
            case .preset(let preset):
                Text(preset.summary).font(.caption).foregroundStyle(.secondary)
            default:
                EmptyView()
            }

            VStack(spacing: 2) {
                slider("Strength", value: $settings.intensity, enabled: settings.look != nil)
                if settings.look?.stock != nil {
                    slider("Exposure", value: $settings.exposure, in: -2...2, format: { String(format: "%+.1f", $0) })
                    slider("Halation", value: $settings.halation)
                }
                slider("Grain", value: $settings.grain)
                slider("Vignette", value: $settings.vignette)
            }
            .padding(.horizontal)
        }
    }

    private func lookButton(_ look: FilmLook?) -> some View {
        let selected = settings.look == look
        return Button {
            let vignette = settings.vignette, crop = settings.crop
            settings = FilmLook.startSettings(look)
            settings.vignette = vignette
            settings.crop = crop
            commit()
        } label: {
            VStack(spacing: 4) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8).fill(Color.gray.opacity(0.2))
                    if let look, let thumb = thumbnails[look.id] {
                        Image(decorative: thumb, scale: 1).resizable().scaledToFill()
                    } else {
                        Image(systemName: look == nil ? "circle.slash" : "camera.filters")
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(width: 64, height: 64)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay {
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 3)
                }
                Text(look?.shortName ?? "None")
                    .font(.caption2)
                    .fontWeight(selected ? .semibold : .regular)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .frame(width: 70)
            }
        }
        .buttonStyle(.plain)
    }

    private func slider(_ title: String, value: Binding<Float>, in range: ClosedRange<Float> = 0...1,
                        format: (Float) -> String = { "\(Int(($0 * 100).rounded()))" },
                        enabled: Bool = true) -> some View {
        HStack {
            Text(title).font(.footnote).frame(width: 64, alignment: .leading)
            Slider(value: Binding(get: { value.wrappedValue }, set: { new in
                guard new != value.wrappedValue else { return }   // no change, no render
                value.wrappedValue = new
                commit()
            }), in: range)
            Text(format(value.wrappedValue))
                .font(.footnote.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 32, alignment: .trailing)
        }
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
    }
}
