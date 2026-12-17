import SwiftUI
import UIKit

/// Which kind of screen the app is on, to notice the iPhone Duo being unfolded (docs/DESIGN-IPHONE-DUO.md).
///
/// The Duo's outer screen is 466 × 678 pt, its inner screen about 669 × 951 pt. Flat iPhones are at most 440 pt on their
/// short side, so a phone window with a short side of 560 or more is the inner screen. The Duo reports the phone idiom
/// on both screens. The layout itself needs no switch: the system moves the tab bar and toolbar into the inner screen's
/// reserved bar on the right edge, below the camera.
enum ScreenKind: Equatable {
    case phone       // flat iPhones and the Duo's outer screen
    case foldInner   // the Duo's inner screen

    static let innerShortSide: CGFloat = 560

    static func of(_ size: CGSize) -> ScreenKind {
        guard UIDevice.current.userInterfaceIdiom == .phone, size.width > 0, size.height > 0 else { return .phone }
        return min(size.width, size.height) >= innerShortSide ? .foldInner : .phone
    }
}

extension View {
    /// Counts unfolds (outer screen -> inner screen) into `unfolds`; not at launch.
    func watchUnfolds(_ screen: Binding<ScreenKind?>, _ unfolds: Binding<Int>) -> some View {
        background {
            GeometryReader { geo in
                Color.clear
                    .onAppear { screen.wrappedValue = ScreenKind.of(geo.size) }
                    .onChange(of: geo.size) { _, size in
                        let kind = ScreenKind.of(size)
                        guard kind != screen.wrappedValue else { return }
                        if kind == .foldInner && screen.wrappedValue != nil { unfolds.wrappedValue += 1 }
                        screen.wrappedValue = kind
                    }
            }
        }
    }

    /// Each unfold: the page opens out from the middle (0.94 -> 1, soft spring) and a cool light runs from the crease
    /// to both edges, while the system moves the tabs and buttons into the bar. Off with Reduce Motion.
    func unfoldEffect(trigger: Int, enabled: Bool) -> some View {
        modifier(UnfoldEffect(trigger: trigger, enabled: enabled))
    }

    /// The tab bar shrinks while you scroll down (iOS 26 and later), as in MailHub.
    @ViewBuilder func minimizingTabBar() -> some View {
        if #available(iOS 26.0, *) {
            tabBarMinimizeBehavior(.onScrollDown)
        } else {
            self
        }
    }
}

struct UnfoldEffect: ViewModifier {
    let trigger: Int
    let enabled: Bool

    func body(content: Content) -> some View {
        content
            .keyframeAnimator(initialValue: CGFloat(1), trigger: trigger) { view, scale in
                view.scaleEffect(enabled ? scale : 1, anchor: .center)
            } keyframes: { _ in
                KeyframeTrack {
                    MoveKeyframe(0.94)
                    SpringKeyframe(1, duration: 0.55, spring: .init(duration: 0.55, bounce: 0.16))
                }
            }
            .overlay { if enabled { CreaseLight(trigger: trigger) } }
    }
}

/// A soft vertical light at the crease, in DeskWidget's blue, that widens to both edges and fades.
struct CreaseLight: View {
    let trigger: Int

    var body: some View {
        LinearGradient(colors: [.clear, Palette.accent.opacity(0.30), Color.white.opacity(0.14), .clear],
                       startPoint: .leading, endPoint: .trailing)
            .keyframeAnimator(initialValue: CGFloat(1), trigger: trigger) { light, t in
                light
                    .scaleEffect(x: max(0.02, t), y: 1, anchor: .center)
                    .opacity(Double(1 - t))
            } keyframes: { _ in
                KeyframeTrack {
                    MoveKeyframe(0)
                    CubicKeyframe(1, duration: 0.8)
                }
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}
