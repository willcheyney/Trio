import Observation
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

/// Which side of the screen the camera is on while the phone is sideways. The safe area keeps
/// both sides clear of it, so a full-screen view needs this to run to the edge without one.
@MainActor @Observable final class LandscapeCameraSide {
    enum Side { case left, right }

    private(set) var side: Side?
    @ObservationIgnored private var observation: NSKeyValueObservation?

    func start() {
        guard observation == nil,
              let scene = UIApplication.shared.connectedScenes.lazy.compactMap({ $0 as? UIWindowScene }).first
        else { return }
        update(scene.effectiveGeometry.interfaceOrientation)
        // Size and size class stay the same when the phone turns from one side to the other.
        observation = scene.observe(\.effectiveGeometry) { [weak self] scene, _ in
            MainActor.assumeIsolated { self?.update(scene.effectiveGeometry.interfaceOrientation) }
        }
    }

    private func update(_ orientation: UIInterfaceOrientation) {
        switch orientation {
        // named after the home button side, so the top of the phone is on the other one
        case .landscapeRight: side = .left
        case .landscapeLeft: side = .right
        default: side = nil
        }
    }
}
