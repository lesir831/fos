import AppKit

extension FOSTheme {
    /// The winking window rendered as a status-item mask. AppKit chooses its tint and backing scale.
    public static func menuBarIconImage() -> NSImage {
        menuBarIconImage(eyeOpenness: 0)
    }

    static func menuBarIconImage(eyeOpenness: CGFloat) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.saveGState()
            defer { context.restoreGState() }
            context.setFillColor(gray: 0, alpha: 1)

            // E-Split moves each half by 16/1024 of the icon, including the animated eye.
            let offset: CGFloat = 18.0 / 64
            context.translateBy(x: 0, y: -offset)
            // Round the pane before tilting it, as in the app icon.
            var tilt = CGAffineTransform(translationX: 9, y: 7.2).rotated(by: -2.65 * .pi / 180)
            let pane = CGPath(
                roundedRect: CGRect(x: -7.85, y: -4.55, width: 15.7, height: 9.1),
                cornerWidth: 1.4, cornerHeight: 1.4, transform: &tilt
            )
            context.addPath(pane)
            context.addEllipse(in: CGRect(x: 5.5, y: 5.7, width: 2.7, height: 3.8))

            IconWink.addEye(to: context, openness: eyeOpenness)
            context.drawPath(using: .eoFill)

            // Keep clear space between the floating shortcut bar and the lower edge of the pane.
            context.translateBy(x: 0, y: 2 * offset)
            context.move(to: CGPoint(x: 4.8, y: 13.6))
            context.addQuadCurve(to: CGPoint(x: 14.2, y: 12.5), control: CGPoint(x: 10.6, y: 13.9))
            context.addQuadCurve(to: CGPoint(x: 14.9, y: 12.9), control: CGPoint(x: 14.9, y: 12.2))
            context.addQuadCurve(to: CGPoint(x: 13.8, y: 14.7), control: CGPoint(x: 15.0, y: 14.0))
            context.addCurve(to: CGPoint(x: 4.9, y: 15.2), control1: CGPoint(x: 11.1, y: 16.0), control2: CGPoint(x: 7.0, y: 16.0))
            context.addQuadCurve(to: CGPoint(x: 4.8, y: 13.6), control: CGPoint(x: 3.4, y: 14.2))
            context.closePath()
            context.fillPath()
            return true
        }
        image.isTemplate = true
        return image
    }
}
