import UIKit

/// The orientations the iPhone app allows at any moment: portrait, plus landscape while the
/// Home tab is showing with nothing presented over it, where it becomes a full-screen chart.
/// iPad keeps every orientation, as its Info.plist always has.
@MainActor enum InterfaceOrientationPolicy {
    private static var homeAllowsLandscape = false

    static func setHomeAllowsLandscape(_ allowed: Bool) {
        guard allowed != homeAllowsLandscape else { return }
        homeAllowsLandscape = allowed
        // Asks UIKit to re-read the mask, which turns a landscape Home back to portrait.
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            for window in scene.windows {
                window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            }
        }
    }

    static func supportedOrientations(for window: UIWindow?) -> UIInterfaceOrientationMask {
        if UIDevice.current.userInterfaceIdiom == .pad { return .all }
        let portrait: UIInterfaceOrientationMask = [.portrait, .portraitUpsideDown]
        // A sheet (treatments, settings pickers...) must not turn with the phone.
        guard homeAllowsLandscape, window?.rootViewController?.presentedViewController == nil else {
            return portrait
        }
        return portrait.union(.landscape)
    }
}
