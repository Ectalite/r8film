import Photos

enum PhotoSaver {
    static func save(jpeg: Data, name: String) async throws {
        try await authorize()
        try await PHPhotoLibrary.shared().performChanges {
            let options = PHAssetResourceCreationOptions()
            options.originalFilename = name
            PHAssetCreationRequest.forAsset().addResource(with: .photo, data: jpeg, options: options)
        }
    }

    private static func authorize() async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { throw AppError.photosDenied }
    }
}
