import SwiftUI
import UIKit

/// Which ways the app may turn. The Xcode target must also allow Landscape Left and Right
/// (target > General > Deployment Info); this can only narrow that list, never widen it.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        AppDelegate.orientations(isPad: UIDevice.current.userInterfaceIdiom == .pad,
                                 allowLandscape: AppSettings.shared.allowLandscape)
    }

    /// iPad turns every way, like Apple's own apps; on iPhone, Allow Landscape decides (never upside down).
    static func orientations(isPad: Bool, allowLandscape: Bool) -> UIInterfaceOrientationMask {
        if isPad { return .all }
        return allowLandscape ? .allButUpsideDown : .portrait
    }
}

@MainActor
enum Orientation {
    /// After Allow Landscape changes: tells every screen to ask again, and turns the app upright at once
    /// when landscape was just switched off.
    static func update() {
        #if !targetEnvironment(macCatalyst)
        // iPad isn't affected by the setting (it is hidden there).
        guard UIDevice.current.userInterfaceIdiom != .pad else { return }
        let allow = AppSettings.shared.allowLandscape
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            for window in scene.windows {
                var controller = window.rootViewController
                while let c = controller {
                    c.setNeedsUpdateOfSupportedInterfaceOrientations()
                    controller = c.presentedViewController
                }
            }
            if !allow {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in }
            }
        }
        #endif
    }
}
