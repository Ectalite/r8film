import SwiftUI
import UIKit
internal import UniformTypeIdentifiers

struct RootView: View {
    @Environment(CameraViewModel.self) private var model
    @Environment(AppRouter.self) private var router
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        @Bindable var router = router
        TabView(selection: $router.tab) {
            Group {
                if model.phase == .ready { LibraryView() } else { ConnectView() }
            }
            .tabItem { Label("Camera", systemImage: "camera") }
            .tag(AppTab.camera)

            FilmLabView()
                .tabItem { Label("Film Lab", systemImage: "camera.filters") }
                .tag(AppTab.lab)

            SettingsView()
                .tabItem { Label("Settings", systemImage: "gearshape") }
                .tag(AppTab.settings)
        }
        .task { model.reloadLooks() }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background: model.enteredBackground()
            case .active: Task { await model.becameActive() }
            default: break
            }
        }
    }
}

// MARK: - Connect

struct ConnectView: View {
    @Environment(CameraViewModel.self) private var model

    private var bluetooth: CanonBluetooth { .shared }

    var body: some View {
        @Bindable var model = model
        NavigationStack {
            Form {
                Section {
                    Picker("Connection", selection: $model.link) {
                        Text("Smartphone").tag(CameraViewModel.Link.smartphone)
                        Text("CCAPI").tag(CameraViewModel.Link.ccapi)
                    }
                    .pickerStyle(.segmented)
                } footer: {
                    Text(model.link == .smartphone
                         ? "The camera's own smartphone connection, as used by Canon's Camera Connect. Downloads are much faster."
                         : "Canon's Camera Control API, activated on the camera with Canon's tool.")
                }

                if model.link == .smartphone { pairingSection }

                if model.link == .smartphone {
                    Section {
                        Toggle("Camera's own Wi-Fi", isOn: $model.useCameraWifi)
                    } footer: {
                        Text(model.useCameraWifi
                             ? "R8Film turns on the camera's Wi-Fi over Bluetooth and joins it, like Camera Connect. No address needed."
                             : "Use a Wi-Fi network the camera has joined (for example your home network), and enter its address below.")
                    }
                }

                if needsAddress {
                    Section("Camera address") {
                        TextField("e.g. 192.168.0.28", text: $model.address)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                }

                Section {
                    Button {
                        Task { await model.connect() }
                    } label: {
                        if model.phase == .connecting { ProgressView() } else { Text("Connect") }
                    }
                    .disabled(model.phase == .connecting
                              || (needsAddress && model.address.trimmingCharacters(in: .whitespaces).isEmpty)
                              || (!needsAddress && bluetooth.pairedCamera == nil))
                    if let step = model.connectStep {
                        Text(step).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                if case .failed(let message) = model.phase {
                    Section { Text(message).foregroundStyle(.red) }
                }
                Section("Before connecting") {
                    Text(model.link == .smartphone
                         ? (model.useCameraWifi
                            ? "1. Pair the camera over Bluetooth (once, above).\n2. Keep the camera on with Bluetooth enabled, then tap Connect. iOS asks once to join the camera's network."
                            : "1. Pair the camera over Bluetooth (once, above).\n2. On the camera, start the Wi-Fi connection to a smartphone, choose \"\(PTPIdentity.name)\", and join the same Wi-Fi network as this iPhone.\n3. Enter the camera's IP address (shown in the camera's Wi-Fi details, or in your router) and tap Connect while the camera is waiting for the smartphone.")
                         : "1. CCAPI must be activated on the R8 (one time, from a computer).\n2. On the camera, start Camera Control API and note the address it shows (HTTPS on port 443 or HTTP on port 8080: both work, the port can be left out).\n3. Put the iPhone on the same Wi-Fi as the camera: the camera's own network (stay connected if iOS says there is no internet), or your home network if the camera joined it.")
                        .font(.footnote)
                }
            }
            .navigationTitle("R8Film")
        }
    }

    private var needsAddress: Bool { model.link == .ccapi || !model.useCameraWifi }

    private var pairingSection: some View {
        Section {
            LabeledContent("Paired camera", value: bluetooth.pairedCamera ?? "None")
            Button(bluetooth.pairedCamera == nil ? "Pair over Bluetooth" : "Pair again") { bluetooth.pair() }
                .disabled(bluetooth.state == .searching || bluetooth.state == .pairing)
            switch bluetooth.state {
            case .searching:
                Label("Looking for the camera…", systemImage: "antenna.radiowaves.left.and.right")
                    .foregroundStyle(.secondary)
            case .pairing:
                Label("Accept the pairing on the camera…", systemImage: "camera")
                    .foregroundStyle(.secondary)
            case .failed(let message):
                Text(message).foregroundStyle(.red)
            case .idle:
                EmptyView()
            }
        } header: {
            Text("Bluetooth pairing")
        } footer: {
            Text("Needed once per camera: the camera only answers phones it is paired with. On the camera, open Bluetooth pairing for a smartphone, then tap the button.")
        }
    }
}

// MARK: - Library

struct LibraryView: View {
    @Environment(CameraViewModel.self) private var model
    @State private var importing = false
    /// Select mode: tapping photos ticks them instead of opening them.
    @State private var selecting = false
    @State private var selection: Set<CameraFile.ID> = []
    private let columns = [GridItem(.adaptive(minimum: 100), spacing: 2)]

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: columns, spacing: 2) {
                    ForEach(model.files) { file in
                        tile(file)
                            .task { if file == model.files.last { await model.loadMore() } }
                    }
                }
                if model.isLoadingPage { ProgressView().padding() }
            }
            .safeAreaInset(edge: .bottom) {
                if selecting || model.batchProgress != nil { selectionBar }
            }
            .navigationDestination(for: CameraFile.self) { DetailView(file: $0) }
            .navigationTitle(selecting
                             ? (selection.isEmpty ? "Select photos" : "\(selection.count) selected")
                             : model.selectedDirectory.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "Camera")
            .navigationBarTitleDisplayMode(selecting ? .inline : .automatic)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if selecting {
                        let all = selection.count == model.files.count && !model.files.isEmpty
                        Button(all ? "Deselect all" : "Select all") {
                            selection = all ? [] : Set(model.files.map(\.id))
                        }
                    } else {
                        Menu("Folder", systemImage: "folder") {
                            ForEach(model.directories, id: \.self) { dir in
                                Button(URL(fileURLWithPath: dir).lastPathComponent) {
                                    Task { await model.select(directory: dir) }
                                }
                            }
                            Divider()
                            Button("Import look…", systemImage: "square.and.arrow.down") { importing = true }
                            Button("Disconnect", role: .destructive) { model.disconnect() }
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(selecting ? "Done" : "Select") {
                        selecting.toggle()
                        selection = []
                    }
                    .fontWeight(selecting ? .semibold : .regular)
                }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.data], allowsMultipleSelection: true) { result in
                if case .success(let urls) = result { model.importLooks(urls) }
            }
        }
        .safeAreaInset(edge: .bottom) { connectionBar }   // also over the photo view
    }

    /// Shown while the app reconnects after coming back from the background, or when that failed.
    @ViewBuilder
    private var connectionBar: some View {
        if model.reconnecting || model.connectionLost != nil {
            VStack(spacing: 6) {
                if model.reconnecting {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text(model.connectStep ?? "Reconnecting to the camera…")
                    }
                    if model.link == .smartphone && !model.useCameraWifi {
                        Text("If the camera shows an error, press OK and start its smartphone connection again.")
                            .foregroundStyle(.secondary)
                    }
                } else if let lost = model.connectionLost {
                    Text("Connection to the camera lost: \(lost)").foregroundStyle(.secondary)
                    HStack {
                        Button("Disconnect", role: .destructive) { model.disconnect() }
                        Button("Reconnect") { Task { await model.reconnect() } }
                            .buttonStyle(.borderedProminent)
                    }
                }
            }
            .font(.footnote)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding()
            .background(.bar)
        }
    }

    @ViewBuilder
    private func tile(_ file: CameraFile) -> some View {
        if selecting {
            let picked = selection.contains(file.id)
            Button {
                if picked { selection.remove(file.id) } else { selection.insert(file.id) }
            } label: {
                ThumbnailView(file: file)
                    .opacity(picked ? 0.75 : 1)
                    .overlay(alignment: .bottomLeading) {
                        Image(systemName: picked ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .foregroundStyle(.white, picked ? Color.accentColor : .black.opacity(0.3))
                            .shadow(radius: 2)
                            .padding(4)
                    }
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(picked ? .isSelected : [])
        } else {
            NavigationLink(value: file) { ThumbnailView(file: file) }
        }
    }

    /// Bottom bar in select mode: downloads the ticked photos into the app or saves them to Photos,
    /// then shows the batch's progress.
    private var selectionBar: some View {
        VStack(spacing: 6) {
            if let batch = model.batchProgress {
                Text(batch.toPhotos
                     ? "Saving \(batch.done + 1) of \(batch.total) to Photos…"
                     : "Downloading \(batch.done + 1) of \(batch.total)…").font(.footnote)
                ProgressView(value: (Double(batch.done) + (model.exportProgress ?? 0)) / Double(batch.total))
                Button("Stop", role: .cancel) { model.cancelBatch() }
            } else {
                let picked = model.files.filter { selection.contains($0.id) }
                let pending = picked.filter { !DownloadCache.shared.contains($0) }
                HStack {
                    Button {
                        finish { await model.download(pending) }
                    } label: {
                        Label(pending.isEmpty && !picked.isEmpty ? "Downloaded" : "Download \(pending.count)",
                              systemImage: "arrow.down.circle")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(pending.isEmpty)
                    .accessibilityHint("Keeps the originals in the app, for the Film Lab")

                    Button {
                        finish { await model.saveToPhotos(picked) }
                    } label: {
                        Label("Save \(picked.count) to Photos", systemImage: "photo.badge.arrow.down")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(picked.isEmpty)
                    .accessibilityHint("Adds the untouched originals to your photo library")
                }
                if let message = model.statusMessage {
                    Text(message).font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .padding()
        .background(.bar)
    }

    /// Runs a batch, then leaves select mode (unless something went wrong, so the message stays visible).
    private func finish(_ work: @escaping () async -> Void) {
        Task {
            await work()
            guard model.statusMessage == nil else { return }
            selection = []
            selecting = false
        }
    }
}

struct ThumbnailView: View {
    @Environment(CameraViewModel.self) private var model
    let file: CameraFile
    @State private var image: UIImage?

    var body: some View {
        Color.gray.opacity(0.15)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image { Image(uiImage: image).resizable().scaledToFill() } else { ProgressView() }
            }
            .clipped()
            .overlay(alignment: .topTrailing) {
                if DownloadCache.shared.contains(file) {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.white, .green)
                        .padding(3)
                        .accessibilityLabel("Downloaded")
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if file.isRAW {
                    Text("RAW").font(.caption2.bold()).padding(3)
                        .background(.black.opacity(0.6)).foregroundStyle(.white)
                }
            }
            .task(id: model.generation) {   // a new connection retries thumbnails that failed
                if image == nil { image = await model.thumbnail(for: file) }
            }
    }
}

// MARK: - Detail

struct DetailView: View {
    @Environment(CameraViewModel.self) private var model
    @Environment(FilmLabModel.self) private var lab
    @Environment(AppRouter.self) private var router
    /// The photo shown; swiping the image moves through the library's list.
    @State private var file: CameraFile
    @State private var dragOffset: CGFloat = 0
    /// Zoomed in on the photo: drags pan it instead of moving to another photo.
    @State private var zoomed = false

    init(file: CameraFile) { _file = State(initialValue: file) }

    @State private var base: PreviewBase?
    @State private var thumbBase: PreviewBase?
    @State private var lookThumbnails: [String: CGImage] = [:]
    @State private var preview: CGImage?
    @State private var settings = FilmSettings()
    @State private var committed = FilmSettings()
    @State private var errorText: String?
    /// The preview comes from the downloaded original rather than the camera's display JPEG.
    @State private var fromOriginal = false
    /// The photo whose image finished loading; look previews wait for it.
    @State private var loadedID: CameraFile.ID?
    @State private var rendering = false
    @State private var retry = 0
    @State private var cropping = false

    var body: some View {
        VStack(spacing: 12) {
            ZStack {
                if let image = preview ?? (base?.display ?? thumbBase?.display)?.cropped(to: committed.crop) {
                    ZoomableImage(image: image, isZoomed: $zoomed)
                        .id(file.id)   // a new photo starts unzoomed
                } else if let errorText {
                    Text(errorText).foregroundStyle(.secondary)
                } else {
                    ProgressView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .offset(x: dragOffset)
            .contentShape(Rectangle())
            .gesture(swipe, including: zoomed ? .subviews : .all)
            .accessibilityAction(named: "Next photo") { step(1) }
            .accessibilityAction(named: "Previous photo") { step(-1) }

            let raw = model.preferredSource(for: file)
            Text(raw != file
                 ? "This shot also has a RAW (\(raw.name)): Film Lab and Save with look use it."
                 : fromOriginal
                 ? "Preview from the downloaded original."
                 : file.isRAW
                 ? "Quick preview from the camera's JPEG. The saved file is developed from the RAW — open it in Film Lab for an exact preview."
                 : "Quick preview from the camera's display image.")
                .font(.caption2).foregroundStyle(.secondary).padding(.horizontal)

            FilmControls(settings: $settings, looks: model.looks, thumbnails: lookThumbnails) {
                if committed != settings { committed = settings }
            }

            if let progress = model.exportProgress {
                ProgressView(value: progress).padding(.horizontal)
            }
            if let message = model.statusMessage {
                Text(message).font(.footnote).foregroundStyle(.secondary)
            }

            HStack {
                let cached = DownloadCache.shared.contains(file)
                Button(cached ? "Downloaded" : "Download",
                       systemImage: cached ? "checkmark.circle" : "arrow.down.circle") {
                    Task { await model.download(file) }
                }
                .disabled(cached)
                .accessibilityHint("Keeps the original in the app, for the Film Lab")
                Button("Photos", systemImage: "photo.badge.arrow.down") {
                    Task { await model.saveOriginalToPhotos(file) }
                }
                .accessibilityLabel("Save original to Photos")
                Button("Save with look") {
                    Task { await model.saveWithLook(file, settings: settings) }
                }
                .buttonStyle(.borderedProminent)
            }
            .buttonStyle(.bordered)
            .disabled(model.exportProgress != nil)
            .padding(.bottom)
        }
        .navigationTitle(file.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Crop", systemImage: "crop") { cropping = true }
                    .disabled(base == nil && thumbBase == nil)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("Film Lab", systemImage: "camera.filters") { Task { await openInLab() } }
                    .disabled(model.exportProgress != nil)
            }
        }
        .fullScreenCover(isPresented: $cropping) {
            if let image = base?.display ?? thumbBase?.display {
                CropEditor(image: image, crop: settings.crop) { crop in
                    settings.crop = crop
                    committed = settings
                }
            }
        }
        .onAppear {
            settings = model.detailSettings
            settings.crop = nil   // the look carries over between photos, the crop doesn't
            committed = settings
        }
        .onChange(of: committed) { model.detailSettings = committed }
        .onChange(of: model.generation) {   // the photo failed to load while the camera was away: try again
            if errorText != nil { retry += 1 }
        }
        .task(id: "\(file.id)|\(retry)") {
            zoomed = false
            if settings.crop != nil {   // a new photo starts uncropped
                settings.crop = nil
                committed = settings
            }
            base = nil
            thumbBase = nil
            preview = nil
            errorText = nil
            lookThumbnails = [:]
            fromOriginal = false
            loadedID = nil
            await loadImage()
            if !Task.isCancelled { loadedID = file.id }   // now the look strip may use the processor
        }
        .task(id: "\(file.id)|\(thumbBase == nil)|\(loadedID == file.id)|\(model.looks.count)") {
            // One small render per look for the film strip, as in the Film Lab — only once the
            // photo itself is loaded, so these renders never queue ahead of it in the processor.
            guard let thumbBase, loadedID == file.id else { return }
            for look in model.looks where lookThumbnails[look.id] == nil {
                if Task.isCancelled { return }
                if let image = try? await model.processor.preview(base: thumbBase, settings: FilmLook.thumbnailSettings(look)) {
                    lookThumbnails[look.id] = image
                }
            }
        }
        .task(id: previewKey) { await renderPreview() }
    }

    /// What the preview depends on: the photo, which image it is rendered from, and the look.
    private var previewKey: String {
        "\(file.id)|\(thumbBase == nil)|\(base == nil)|\(fromOriginal)|\(committed.hashValue)"
    }

    /// Renders the preview for the latest look. While a slider moves, one render runs at a time and the
    /// next one uses the settings as they are by then, so the image follows the finger without a backlog.
    private func renderPreview() async {
        guard !rendering else { return }   // the running loop picks up the newest settings
        rendering = true
        defer { rendering = false }
        var done: String?
        while previewKey != done {
            let key = previewKey
            done = key
            // The small thumbnail stands in until the display image arrives.
            guard let source = base ?? thumbBase else { return }
            var look = committed
            if base == nil { look.grain = 0 }   // grain on a tiny thumbnail just looks blotchy
            do {
                let image = try await model.processor.preview(base: source, settings: look)
                if previewKey == key { preview = image }
            } catch {
                if previewKey == key { errorText = error.localizedDescription }
            }
        }
    }

    /// A preview base straight from an already decoded image, without going through the processor's queue.
    private static func instantBase(_ image: UIImage?) -> PreviewBase? {
        guard let cg = image?.cgImage else { return nil }
        return PreviewBase(display: cg, linear: cg, fullLongEdge: CGFloat(max(cg.width, cg.height)))
    }

    /// Loads the photo, fastest source first: downloaded original, display image fetched before,
    /// else the grid thumbnail while the display image comes from the camera.
    private func loadImage() async {
        let processor = model.processor
        let gridThumb = model.cachedThumbnail(for: file)?.jpegData(compressionQuality: 0.95)
        let small = { (data: Data) async -> PreviewBase? in try? await processor.previewBase(data: data, maxSide: 180) }

        if let url = DownloadCache.shared.cachedURL(for: file) {
            if file.isRAW {
                // Developing a RAW takes seconds: show the grid thumbnail at once (no processor
                // needed), then the RAW's own JPEG, then the developed RAW for an exact preview.
                if thumbBase == nil { thumbBase = Self.instantBase(model.cachedThumbnail(for: file)) }
                base = await Task.detached(priority: .userInitiated) { FilmProcessor.embeddedPreview(of: url) }.value
                if Task.isCancelled { return }
            }
            if let full = try? await processor.previewBase(fileURL: url, isRAW: file.isRAW) {
                if Task.isCancelled { return }
                base = full
                fromOriginal = true
                if let gridThumb { thumbBase = await small(gridThumb) }
                if thumbBase == nil {
                    thumbBase = try? await processor.previewBase(fileURL: url, isRAW: file.isRAW, maxSide: 180)
                }
                return
            }
        }
        if let jpeg = model.cachedDisplayJPEG(for: file),
           let full = try? await processor.previewBase(data: jpeg) {
            if Task.isCancelled { return }
            base = full
            thumbBase = await small(gridThumb ?? jpeg)
            return
        }
        thumbBase = Self.instantBase(model.cachedThumbnail(for: file))
        do {
            let jpeg = try await model.displayJPEG(for: file)
            if Task.isCancelled { return }
            let full = try await processor.previewBase(data: jpeg)
            if thumbBase == nil { thumbBase = await small(jpeg) }
            base = full
        } catch {
            if base == nil && thumbBase == nil { errorText = error.localizedDescription }
        }
    }

    /// Horizontal swipe on the image: left for the next (older) photo, right for the previous one.
    private var swipe: some Gesture {
        DragGesture(minimumDistance: 20)
            .onChanged { value in
                guard abs(value.translation.width) > abs(value.translation.height) else { return }
                dragOffset = value.translation.width
            }
            .onEnded { value in
                let width = value.translation.width
                let flick = value.predictedEndTranslation.width
                if width < -80 || flick < -250 {
                    step(1)
                } else if width > 80 || flick > 250 {
                    step(-1)
                } else {
                    withAnimation(.spring(duration: 0.25)) { dragOffset = 0 }
                }
            }
    }

    /// Moves `delta` photos along the library list, keeping the chosen look.
    private func step(_ delta: Int) {
        let files = model.files
        guard let index = files.firstIndex(of: file), files.indices.contains(index + delta) else {
            withAnimation(.spring(duration: 0.25)) { dragOffset = 0 }
            return
        }
        file = files[index + delta]
        dragOffset = delta > 0 ? 120 : -120   // the next photo slides in from the right, the previous from the left
        withAnimation(.spring(duration: 0.3)) { dragOffset = 0 }
        if index + delta >= files.count - 3 {
            Task { await model.loadMore() }   // keep going past the loaded page
        }
    }

    /// Downloads the full original and continues editing it in the Film Lab: the shot's RAW
    /// when the camera recorded RAW+JPEG.
    private func openInLab() async {
        let source = model.preferredSource(for: file)
        do {
            let url = try await model.downloadOriginal(source)
            router.tab = .lab
            await lab.load(fileURL: url, name: source.name, settings: settings)
        } catch {
            model.statusMessage = error.localizedDescription
        }
    }
}
