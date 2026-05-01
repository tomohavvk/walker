import SwiftUI
import Combine
import UIKit

/// Publishes the on-screen keyboard height with an animation whose duration
/// and curve are extracted from `UIResponder.keyboard*` userInfo. Chat
/// views bind their input-bar bottom padding to `height` so the bar rides
/// up locked to the keyboard with no visible lag.
///
/// Rationale: SwiftUI's automatic keyboard avoidance picks its own timing
/// which drifts from the system keyboard's cubic-7 curve. In our sheet we
/// also have a spring driving `expanded`, which compounds the mismatch and
/// produces a visible "input-trails-behind-keyboard" jitter even with
/// `.safeAreaInset(edge:.bottom)`. Driving the padding ourselves from the
/// exact userInfo values makes the two motions indistinguishable.
final class KeyboardObserver: ObservableObject {
    @Published private(set) var height: CGFloat = 0

    private var cancellables = Set<AnyCancellable>()

    init() {
        let willChange = NotificationCenter.default
            .publisher(for: UIResponder.keyboardWillChangeFrameNotification)
        let willHide = NotificationCenter.default
            .publisher(for: UIResponder.keyboardWillHideNotification)

        Publishers.Merge(willChange, willHide)
            .sink { [weak self] note in self?.apply(note) }
            .store(in: &cancellables)
    }

    private func apply(_ note: Notification) {
        guard let info = note.userInfo else { return }
        let endFrame = (info[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect) ?? .zero
        let duration = (info[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0.25
        let curveRaw = (info[UIResponder.keyboardAnimationCurveUserInfoKey] as? Int) ?? 7

        // A will-hide notification, or a will-change whose end-frame sits
        // at or below the screen bottom, both collapse to height 0. This
        // covers autofill/QuickType toolbar edge cases that fire change
        // frames without actually exposing screen space.
        let screenH = UIScreen.main.bounds.height
        let newHeight: CGFloat
        if note.name == UIResponder.keyboardWillHideNotification
            || endFrame.origin.y >= screenH {
            newHeight = 0
        } else {
            newHeight = endFrame.height
        }

        // UIKit exposes raw curve values 0-3 for the public curves
        // (easeInOut/easeIn/easeOut/linear). The system keyboard actually
        // uses a PRIVATE curve whose raw value is 7 — it is NOT easeInOut.
        // Front-loaded (moves fast early, settles softly) so `.easeInOut`
        // visibly trails at the start; the input bar arrives a few frames
        // after the keyboard, producing "клава наїзжає на інпут" feel.
        //
        // Bezier (0.17, 0.17, 0, 1) is the widely-cited reverse-engineered
        // approximation of that private curve — nearly linear acceleration
        // at t=0, asymptotic soft landing at t=1. With the exact duration
        // from userInfo, motion is visually locked to the keyboard.
        let animation: Animation
        switch curveRaw {
        case 1: animation = .easeIn(duration: duration)
        case 2: animation = .easeOut(duration: duration)
        case 3: animation = .linear(duration: duration)
        case 0: animation = .easeInOut(duration: duration)
        default: animation = .timingCurve(0.17, 0.17, 0, 1, duration: duration)
        }

        withAnimation(animation) {
            self.height = newHeight
        }
    }
}
