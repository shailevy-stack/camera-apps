import SwiftUI

@main
struct ErrorApp: App {
    @StateObject private var camera = ErrorCamera()
    @StateObject private var gallery = GalleryModel()

    var body: some Scene {
        WindowGroup {
            CameraView()
                .environmentObject(camera)
                .environmentObject(gallery)
                .preferredColorScheme(.dark)
                .statusBarHidden()
        }
    }
}
