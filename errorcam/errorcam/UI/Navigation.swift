import SwiftUI

/// "Back to the camera" from anywhere: closes every screen stacked over the camera.
private struct GoToCameraKey: EnvironmentKey {
    static let defaultValue: (() -> Void)? = nil
}

extension EnvironmentValues {
    var goToCamera: (() -> Void)? {
        get { self[GoToCameraKey.self] }
        set { self[GoToCameraKey.self] = newValue }
    }
}

/// Small camera button used in the headers of the gallery, photo and process screens.
struct CameraButton: View {
    @Environment(\.goToCamera) private var goToCamera

    var body: some View {
        if let goToCamera {
            Button(action: goToCamera) {
                Image(systemName: "camera")
                    .font(.system(size: 16, weight: .light))
                    .frame(width: 44, height: 44)
            }
            .foregroundStyle(Theme.text)
            .accessibilityLabel("Back to camera")
        }
    }
}
