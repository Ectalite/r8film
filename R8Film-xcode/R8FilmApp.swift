import SwiftUI

@main
struct R8FilmApp: App {
    @State private var model = CameraViewModel()
    @State private var lab = FilmLabModel()
    @State private var router = AppRouter()

    init() {
        DownloadCache.shared.launch()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .environment(lab)
                .environment(router)
        }
    }
}
