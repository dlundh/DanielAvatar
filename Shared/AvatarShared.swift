import Foundation

/// Values shared by the app and the DanielAvatar Camera system extension.
enum AvatarShared {
    static let cameraName = "DanielAvatar Camera"
    static let cameraModel = "DanielAvatar Virtual Camera"
    static let extensionBundleID = "com.dlundh.DanielAvatar.CameraExtension"
    static let width: Int32 = 1280
    static let height: Int32 = 720
    static let frameRate = 30
    /// Custom camera property: how many apps (e.g. Teams) are showing the camera right now — the app's own feed doesn't count.
    static let viewersProperty = "4cc_view_glob_0000"
    static let viewersSelector: UInt32 = 0x76696577   // 'view'
}
