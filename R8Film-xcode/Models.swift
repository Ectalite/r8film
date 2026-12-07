import Foundation

/// One file on the camera's card, identified by its path: a CCAPI path such as
/// /ccapi/ver110/contents/sd/100CANON/IMG_0001.CR3, or /DCIM/100CANON/IMG_0001.CR3 over PTP/IP.
nonisolated struct CameraFile: Identifiable, Hashable, Sendable {
    let path: String

    var id: String { path }
    var name: String { URL(fileURLWithPath: path).lastPathComponent }
    var ext: String { URL(fileURLWithPath: path).pathExtension.lowercased() }
    var isRAW: Bool { ["cr3", "cr2", "crw"].contains(ext) }
    var isStill: Bool { ["jpg", "jpeg", "cr3", "cr2", "hif", "heif", "heic"].contains(ext) }
}

/// {"path": ["/ccapi/ver110/contents/sd/100CANON", ...]}
nonisolated struct PathList: Decodable, Sendable {
    let path: [String]
}

/// Response of `?kind=number` on a directory.
nonisolated struct PageInfo: Decodable, Sendable {
    let contentsnumber: Int?
    let pagenumber: Int?
}

nonisolated enum AppError: LocalizedError {
    case badAddress
    case noContentsAPI
    case http(Int)
    case unsupportedRAW
    case renderFailed
    case photosDenied
    case badLUT(String)

    var errorDescription: String? {
        switch self {
        case .badAddress: "That doesn't look like a valid camera address."
        case .noContentsAPI: "The camera answered, but no usable CCAPI 'contents' endpoint was found."
        case .http(let code): "The camera answered with HTTP \(code)."
        case .unsupportedRAW: "This iOS version can't decode this RAW file."
        case .renderFailed: "Rendering the image failed."
        case .photosDenied: "Permission to add photos to your library was denied."
        case .badLUT(let why): "Invalid .cube file: \(why)"
        }
    }
}
