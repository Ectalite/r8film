import Photos

enum PhotoSaver {
    /// Saves an encoded HEIF or JPEG as a new photo.
    static func save(image: Data, name: String) async throws {
        try await authorize()
        try await PHPhotoLibrary.shared().performChanges {
            let options = PHAssetResourceCreationOptions()
            options.originalFilename = name
            PHAssetCreationRequest.forAsset().addResource(with: .photo, data: image, options: options)
        }
    }

    /// Adds untouched originals to Photos as one photo. With a JPEG/HEIF and a RAW of the same shot,
    /// the JPEG is the main image and the RAW is kept with it (shown as RAW+JPEG in Photos).
    /// The files are copied, the cached originals stay.
    static func save(originals: [URL]) async throws {
        guard !originals.isEmpty else { return }
        try await authorize()
        let isRAW = { (url: URL) in ["cr3", "cr2", "crw", "dng"].contains(url.pathExtension.lowercased()) }
        let main = originals.first { !isRAW($0) } ?? originals[0]
        let raw = originals.first { isRAW($0) && $0 != main }
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            for (url, type) in [(main, PHAssetResourceType.photo), (raw, .alternatePhoto)] {
                guard let url else { continue }
                let options = PHAssetResourceCreationOptions()
                options.originalFilename = url.lastPathComponent
                request.addResource(with: type, fileURL: url, options: options)
            }
        }
    }

    private static func authorize() async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { throw AppError.photosDenied }
    }
}
