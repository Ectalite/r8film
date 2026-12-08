import SwiftUI
import UIKit
internal import UniformTypeIdentifiers

struct RootView: View {
    @Environment(CameraViewModel.self) private var model
    @Environment(AppRouter.self) private var router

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
    private let columns = [GridItem(.adaptive(minimum: 100), spacing: 2)]

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: columns, spacing: 2) {
                    ForEach(model.files) { file in
                        NavigationLink(value: file) { ThumbnailView(file: file) }
                            .task { if file == model.files.last { await model.loadMore() } }
                    }
                }
                if model.isLoadingPage { ProgressView().padding() }
            }
            .navigationDestination(for: CameraFile.self) { DetailView(file: $0) }
            .navigationTitle(model.selectedDirectory.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "Camera")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu("Folder", systemImage: "folder") {
                        ForEach(model.directories, id: \.self) { dir in
                            Button(URL(fileURLWithPath: dir).lastPathComponent) {
                                Task { await model.select(directory: dir) }
                            }
                        }
                        Divider()
                        Button("Disconnect", role: .destructive) { model.disconnect() }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Import look", systemImage: "square.and.arrow.down") { importing = true }
                }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.data], allowsMultipleSelection: true) { result in
                if case .success(let urls) = result { model.importLooks(urls) }
            }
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
            .task { image = await model.thumbnail(for: file) }
    }
}

// MARK: - Detail

struct DetailView: View {
    @Environment(CameraViewModel.self) private var model
    @Environment(FilmLabModel.self) private var lab
    @Environment(AppRouter.self) private var router
    let file: CameraFile

    @State private var base: PreviewBase?
    @State private var thumbBase: PreviewBase?
    @State private var lookThumbnails: [String: CGImage] = [:]
    @State private var preview: CGImage?
    @State private var settings = FilmSettings()
    @State private var committed = FilmSettings()
    @State private var errorText: String?

    var body: some View {
        VStack(spacing: 12) {
            ZStack {
                if let image = preview ?? base?.display {
                    Image(decorative: image, scale: 1).resizable().scaledToFit()
                } else if let errorText {
                    Text(errorText).foregroundStyle(.secondary)
                } else {
                    ProgressView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Text(file.isRAW
                 ? "Quick preview from the camera's JPEG. The saved file is developed from the RAW — open it in Film Lab for an exact preview."
                 : "Quick preview from the camera's display image.")
                .font(.caption2).foregroundStyle(.secondary).padding(.horizontal)

            FilmControls(settings: $settings, looks: model.looks, thumbnails: lookThumbnails) { committed = settings }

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
                Button("Film Lab", systemImage: "camera.filters") { Task { await openInLab() } }
                    .disabled(model.exportProgress != nil)
            }
        }
        .task {
            do {
                let jpeg = try await model.displayJPEG(for: file)
                thumbBase = try await model.processor.previewBase(data: jpeg, maxSide: 180)
                base = try await model.processor.previewBase(data: jpeg)
            } catch {
                errorText = error.localizedDescription
            }
        }
        .task(id: thumbBase == nil ? 0 : model.looks.count) {
            // One small render per look for the film strip, as in the Film Lab.
            guard let thumbBase else { return }
            for look in model.looks where lookThumbnails[look.id] == nil {
                if Task.isCancelled { return }
                if let image = try? await model.processor.preview(base: thumbBase, settings: FilmLook.thumbnailSettings(look)) {
                    lookThumbnails[look.id] = image
                }
            }
        }
        .task(id: "\(base == nil)|\(committed.hashValue)") {
            guard let base else { return }
            do {
                preview = try await model.processor.preview(base: base, settings: committed)
            } catch {
                errorText = error.localizedDescription
            }
        }
    }

    /// Downloads the full original (RAW included) and continues editing it in the Film Lab.
    private func openInLab() async {
        do {
            let url = try await model.downloadOriginal(file)
            router.tab = .lab
            await lab.load(fileURL: url, name: file.name, settings: settings)
        } catch {
            model.statusMessage = error.localizedDescription
        }
    }
}
