import SwiftUI

@main
struct ShaiCamApp: App {
    @StateObject private var camera = CameraController()
    @StateObject private var luts = LUTStore()
    @StateObject private var gallery = GalleryModel()
    @StateObject private var edits = EditStore()

    var body: some Scene {
        WindowGroup {
            CameraView()
                .environmentObject(camera)
                .environmentObject(luts)
                .environmentObject(gallery)
                .environmentObject(edits)
                .preferredColorScheme(.dark)
                .statusBarHidden()
                .onOpenURL { url in
                    // AirDrop / "Open in ShaiCam" for .cube files
                    if url.pathExtension.lowercased() == "cube" {
                        luts.importFiles([url])
                    }
                }
        }
    }
}

extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
