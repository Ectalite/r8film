import SwiftUI
import CoreGraphics

// MARK: - Export options

/// JPEG export settings, stored in UserDefaults and edited in the Settings tab.
nonisolated struct ExportOptions: Sendable {
    enum Size: String, CaseIterable, Identifiable, Sendable {
        case full, large, medium, small
        var id: String { rawValue }

        /// Longest edge in pixels; nil keeps the original resolution.
        var maxLongEdge: CGFloat? {
            switch self {
            case .full: nil
            case .large: 4096
            case .medium: 3000
            case .small: 2048
            }
        }

        var label: String {
            switch self {
            case .full: "Original"
            case .large: "4096 px"
            case .medium: "3000 px"
            case .small: "2048 px"
            }
        }
    }

    enum ColorSpace: String, CaseIterable, Identifiable, Sendable {
        case sRGB, displayP3
        var id: String { rawValue }

        var label: String {
            switch self {
            case .sRGB: "sRGB"
            case .displayP3: "Display P3"
            }
        }

        var cgColorSpace: CGColorSpace {
            CGColorSpace(name: self == .sRGB ? CGColorSpace.sRGB : CGColorSpace.displayP3)!
        }
    }

    /// File type of saved images.
    enum Format: String, CaseIterable, Identifiable, Sendable {
        case heic, jpeg
        var id: String { rawValue }

        var label: String {
            switch self {
            case .heic: "HEIF (HEVC)"
            case .jpeg: "JPEG"
            }
        }

        var fileExtension: String {
            switch self {
            case .heic: "heic"
            case .jpeg: "jpg"
            }
        }
    }

    static let formatKey = "export.format"
    static let qualityKey = "export.quality"
    static let sizeKey = "export.size"
    static let colorSpaceKey = "export.colorSpace"
    static let defaultQuality = 0.93

    /// JPEG quality, 0...1.
    var quality: Double
    var size: Size
    var colorSpace: ColorSpace
    var format: Format

    /// The options currently saved in Settings.
    static var current: ExportOptions {
        let defaults = UserDefaults.standard
        let quality = defaults.object(forKey: qualityKey) as? Double ?? defaultQuality
        return ExportOptions(
            quality: min(max(quality, 0.5), 1),
            size: defaults.string(forKey: sizeKey).flatMap(Size.init) ?? .full,
            colorSpace: defaults.string(forKey: colorSpaceKey).flatMap(ColorSpace.init) ?? .sRGB,
            format: defaults.string(forKey: formatKey).flatMap(Format.init) ?? .heic)
    }
}

// MARK: - Settings tab

struct SettingsView: View {
    /// Where the corresponding source code is published (GPLv3 §6).
    static let sourceURL: URL? = URL(string: "https://github.com/Ectalite/r8film")

    @AppStorage(ExportOptions.formatKey) private var format = ExportOptions.Format.heic
    @AppStorage(ExportOptions.qualityKey) private var quality = ExportOptions.defaultQuality
    @AppStorage(ExportOptions.sizeKey) private var size = ExportOptions.Size.full
    @AppStorage(ExportOptions.colorSpaceKey) private var colorSpace = ExportOptions.ColorSpace.sRGB
    @State private var confirmingClear = false
    @AppStorage(DownloadCache.clearOnCloseKey) private var clearOnClose = false
    private var downloads: DownloadCache { .shared }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Format", selection: $format) {
                        ForEach(ExportOptions.Format.allCases) { Text($0.label).tag($0) }
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Quality")
                            Spacer()
                            Text("\(Int((quality * 100).rounded())) %")
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $quality, in: 0.5...1, step: 0.01)
                    }
                    Picker("Size", selection: $size) {
                        ForEach(ExportOptions.Size.allCases) { Text($0.label).tag($0) }
                    }
                    Picker("Colour space", selection: $colorSpace) {
                        ForEach(ExportOptions.ColorSpace.allCases) { Text($0.label).tag($0) }
                    }
                } header: {
                    Text("Export")
                } footer: {
                    Text("Used when saving with a look, from the Film Lab and the camera. HEIF files are about half the size of JPEGs at the same quality; choose JPEG for apps or websites that don't open HEIF. Grain and halation keep their size on film at any export size; Display P3 keeps more of the film's saturated colours on Apple screens.")
                }

                Section {
                    LabeledContent("Stored", value: downloads.items.isEmpty ? "None"
                        : "\(downloads.items.count) images, \(ByteCountFormatter.string(fromByteCount: downloads.totalSize, countStyle: .file))")
                    Toggle("Clear when the app closes", isOn: $clearOnClose)
                    Button("Clear camera downloads", role: .destructive) { confirmingClear = true }
                        .disabled(downloads.items.isEmpty)
                } header: {
                    Text("Camera downloads")
                } footer: {
                    Text("Originals downloaded from the camera stay in the app, outside your photo library, and open from Film Lab › Camera downloads. iOS may clear them when storage runs low.\n\nWith \"Clear when the app closes\" on, they are deleted once the app has been closed: swiped away, or ended by iOS after a while in the background. iOS doesn't let the app run at that moment, so the files are removed the next time R8Film starts.")
                }
                .confirmationDialog("Delete all camera downloads?", isPresented: $confirmingClear, titleVisibility: .visible) {
                    Button("Delete \(downloads.items.count) images", role: .destructive) { downloads.clear() }
                } message: {
                    Text("They stay on the camera's card.")
                }

                Section {
                    NavigationLink("GNU General Public License v3") {
                        LicenseText(title: "GPL v3", resource: "GPL-3.0")
                    }
                    NavigationLink("spektrafilm data licence (CC BY-SA 4.0)") {
                        LicenseText(title: "spektrafilm data", resource: "SPEKTRAFILM_LICENSE")
                    }
                    if let url = Self.sourceURL {
                        Link("Source code", destination: url)
                    }
                } header: {
                    Text("Licence")
                } footer: {
                    Text("R8Film is free software under the GNU General Public License, version 3 or later, and comes with no warranty.")
                }

                Section {
                    acknowledgements
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 8, leading: 4, bottom: 8, trailing: 4))
                }

                Section {
                    Text(Self.versionText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .textSelection(.enabled)
                        .listRowBackground(Color.clear)
                }
            }
            .navigationTitle("Settings")
            .onAppear { downloads.reload() }
        }
    }

    /// "R8Film 1.0 (1)": the release version and build number from the app bundle.
    static var versionText: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "R8Film \(version) (\(build))"
    }

    private var acknowledgements: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Acknowledgements").font(.footnote.weight(.semibold))
            Text("The film simulation in R8Film is a port of the spektrafilm module of darktable. Many thanks to the darktable team for their open-source work, and for building and validating the engine, GPU kernels and data packs this app relies on. (https://www.darktable.org)")
            Text("Film modelling is spektrafilm by Andrea Volpato (https://github.com/andreavolpato/spektrafilm, GPLv3). The film and paper profiles are licensed CC BY-SA 4.0 and are redistributed unmodified.")
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
    }
}

/// Full text of a bundled licence file.
private struct LicenseText: View {
    let title: String
    let resource: String

    var body: some View {
        ScrollView {
            Text(Self.reflow(text))
                .font(.footnote)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }

    /// Licence files are hard-wrapped at ~80 columns; rejoin each paragraph's lines so the
    /// text wraps to the screen. Blank lines stay paragraph breaks.
    static func reflow(_ text: String) -> String {
        text.components(separatedBy: "\n\n").map { paragraph in
            paragraph.split(separator: "\n", omittingEmptySubsequences: true)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .joined(separator: " ")
        }
        .filter { !$0.isEmpty }
        .joined(separator: "\n\n")
    }

    private var text: String {
        Bundle.main.url(forResource: resource, withExtension: "txt")
            .flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? "Licence text missing."
    }
}
