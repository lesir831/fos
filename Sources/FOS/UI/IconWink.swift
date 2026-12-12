import AppKit
import QuartzCore

/// Both icons rest with the right eye closed. Open it briefly, then snap back to the wink.
@MainActor
final class IconWink {
    private var timer: Timer?
    private var render: ((CGFloat) -> Void)?
    private var openness: CGFloat = 0

    func play(on button: NSStatusBarButton?) {
        guard let button, let original = button.image else { return }
        play { [weak button] openness in
            button?.image = openness == 0 ? original : FOSTheme.menuBarIconImage(eyeOpenness: openness)
        }
    }

    func play(_ render: @escaping (CGFloat) -> Void) {
        guard timer == nil, !FOSTheme.prefersReducedMotion else { return }
        self.render = render
        let start = CACurrentMediaTime()
        let duration = 0.40
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
            guard let self else {
                timer.invalidate()
                return
            }
            MainActor.assumeIsolated {
                let elapsed = CACurrentMediaTime() - start
                if elapsed >= duration {
                    self.stop()
                    return
                }
                // Ease both directions and avoid redrawing during the open hold.
                let t = min(elapsed / 0.14, 1, (duration - elapsed) / 0.10)
                let next = t * t * (3 - 2 * t)
                guard next != self.openness else { return }
                self.openness = next
                self.render?(next)
            }
        }
        self.timer = timer
        // NSMenu tracks in a nested event loop while the pop-up is visible.
        RunLoop.main.add(timer, forMode: .common)
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        openness = 0
        render?(0)
        render = nil
    }

    /// Interpolate the original broad cutout into an oval matching the left eye, in 18pt coordinates.
    nonisolated static func addEye(to context: CGContext, openness: CGFloat) {
        func point(_ x: CGFloat, _ y: CGFloat, _ openX: CGFloat, _ openY: CGFloat) -> CGPoint {
            CGPoint(x: x + (openX - x) * openness, y: y + (openY - y) * openness)
        }
        let start = point(9.4, 7.9, 9.8, 7.3)
        context.move(to: start)
        context.addQuadCurve(to: point(11.0, 6.0, 10.73, 5.49), control: point(9.8, 6.4, 9.8, 5.92))
        context.addQuadCurve(to: point(12.9, 6.9, 12.24, 6.18), control: point(12.2, 5.7, 11.67, 5.07))
        context.addQuadCurve(to: point(12.0, 7.8, 12.24, 8.42), control: point(13.5, 8.3, 12.82, 7.3))
        context.addQuadCurve(to: point(10.6, 8.3, 10.73, 9.11), control: point(11.2, 7.2, 11.67, 9.53))
        context.addQuadCurve(to: start, control: point(9.0, 9.4, 9.8, 8.68))
        context.closePath()
    }
}
