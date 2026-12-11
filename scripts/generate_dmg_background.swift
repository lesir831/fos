#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

// Deterministic HiDPI DMG background & showcase preview generator for FOS (Fast Open Save).
// Produces:
//   - Resources/DMG/background.png      (660x420 px @ 72 DPI, 1x logical canvas)
//   - Resources/DMG/background@2x.png   (1320x840 px @ 144 DPI, 2x Retina canvas)
//   - Resources/DMG/background.tiff     (multi-representation HiDPI TIFF via tiffutil -cathidpicheck)
// Optional:
//   - --preview-out <path>              (1320x840 @2x visual preview composited with real icons & Finder labels)

struct Config {
    var outputDir: String
    var version: String = "1.1.2"
    var canvasWidth: CGFloat = 660.0
    var canvasHeight: CGFloat = 420.0
    var leftX: CGFloat = 185.0
    var rightX: CGFloat = 475.0
    var pedestalCenterY: CGFloat = 196.0
    var pedestalWidth: CGFloat = 146.0
    var pedestalHeight: CGFloat = 154.0
    var iconCenterY: CGFloat = 184.0
    var iconSize: CGFloat = 96.0
    var labelTopY: CGFloat = 237.0
    var appLabel: String = "FOS.app"
    var previewOutPath: String? = nil
    var projectRoot: String
}

let scriptURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
let defaultProjectRoot = scriptURL.deletingLastPathComponent().deletingLastPathComponent().path
let defaultPlistVersion: String = {
    let plistPath = "\(defaultProjectRoot)/Resources/Info.plist"
    if let dict = NSDictionary(contentsOfFile: plistPath),
       let ver = dict["CFBundleShortVersionString"] as? String,
       !ver.isEmpty {
        return ver
    }
    return "1.1.2"
}()
var config = Config(
    outputDir: "\(defaultProjectRoot)/Resources/DMG",
    version: defaultPlistVersion,
    projectRoot: defaultProjectRoot
)

var argIdx = 1
let args = CommandLine.arguments
while argIdx < args.count {
    let arg = args[argIdx]
    switch arg {
    case "--output-dir":
        argIdx += 1
        guard argIdx < args.count else { fatalError("--output-dir requires a path") }
        config.outputDir = args[argIdx]
    case "--version":
        argIdx += 1
        guard argIdx < args.count else { fatalError("--version requires a value") }
        config.version = args[argIdx]
    case "--left-x":
        argIdx += 1
        guard argIdx < args.count, let v = Double(args[argIdx]) else { fatalError("--left-x requires a number") }
        config.leftX = CGFloat(v)
    case "--right-x":
        argIdx += 1
        guard argIdx < args.count, let v = Double(args[argIdx]) else { fatalError("--right-x requires a number") }
        config.rightX = CGFloat(v)
    case "--pedestal-y":
        argIdx += 1
        guard argIdx < args.count, let v = Double(args[argIdx]) else { fatalError("--pedestal-y requires a number") }
        config.pedestalCenterY = CGFloat(v)
    case "--pedestal-width":
        argIdx += 1
        guard argIdx < args.count, let v = Double(args[argIdx]) else { fatalError("--pedestal-width requires a number") }
        config.pedestalWidth = CGFloat(v)
    case "--pedestal-height":
        argIdx += 1
        guard argIdx < args.count, let v = Double(args[argIdx]) else { fatalError("--pedestal-height requires a number") }
        config.pedestalHeight = CGFloat(v)
    case "--icon-y":
        argIdx += 1
        guard argIdx < args.count, let v = Double(args[argIdx]) else { fatalError("--icon-y requires a number") }
        config.iconCenterY = CGFloat(v)
    case "--icon-size":
        argIdx += 1
        guard argIdx < args.count, let v = Double(args[argIdx]) else { fatalError("--icon-size requires a number") }
        config.iconSize = CGFloat(v)
    case "--label-top-y":
        argIdx += 1
        guard argIdx < args.count, let v = Double(args[argIdx]) else { fatalError("--label-top-y requires a number") }
        config.labelTopY = CGFloat(v)
    case "--app-label":
        argIdx += 1
        guard argIdx < args.count else { fatalError("--app-label requires a value") }
        config.appLabel = args[argIdx]
    case "--preview-out":
        argIdx += 1
        guard argIdx < args.count else { fatalError("--preview-out requires a path") }
        config.previewOutPath = args[argIdx]
    default:
        fputs("Unknown argument: \(arg)\n", stderr)
        exit(1)
    }
    argIdx += 1
}

let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

func rgba(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) -> CGColor {
    CGColor(colorSpace: sRGB, components: [r / 255.0, g / 255.0, b / 255.0, a])!
}

func nsColor(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) -> NSColor {
    NSColor(srgbRed: r / 255.0, green: g / 255.0, blue: b / 255.0, alpha: a)
}

/// Smooth C-infinity superellipse / continuous squircle path matching Apple's continuous corner curvature.
func superellipsePath(center: CGPoint, width: CGFloat, height: CGFloat, exponent: CGFloat = 4.8, steps: Int = 360) -> CGPath {
    let path = CGMutablePath()
    let rx = width * 0.5
    let ry = height * 0.5
    let power = 2.0 / exponent
    for i in 0..<steps {
        let theta = (CGFloat(i) / CGFloat(steps)) * (.pi * 2.0)
        let cosT = cos(theta)
        let sinT = sin(theta)
        let x = center.x + rx * (cosT >= 0 ? 1.0 : -1.0) * pow(abs(cosT), power)
        let y = center.y + ry * (sinT >= 0 ? 1.0 : -1.0) * pow(abs(sinT), power)
        if i == 0 {
            path.move(to: CGPoint(x: x, y: y))
        } else {
            path.addLine(to: CGPoint(x: x, y: y))
        }
    }
    path.closeSubpath()
    return path
}

func makeFont(size: CGFloat, weight: NSFont.Weight, design: NSFontDescriptor.SystemDesign = .default) -> NSFont {
    let base = NSFont.systemFont(ofSize: size, weight: weight)
    if let desc = base.fontDescriptor.withDesign(design),
       let designed = NSFont(descriptor: desc, size: size) {
        return designed
    }
    return base
}

func drawBackground(in ctx: CGContext, cfg: Config, scale: CGFloat) {
    let W = cfg.canvasWidth
    let H = cfg.canvasHeight
    let yTop: (CGFloat) -> CGFloat = { H - $0 }
    let rectTop: (CGFloat, CGFloat, CGFloat, CGFloat) -> CGRect = { x, y, w, h in
        CGRect(x: x, y: H - y - h, width: w, height: h)
    }

    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high

    // 1. Base Frosted Porcelain Studio Vertical Gradient (#F6F8FC -> #EEF3FA -> #E6ECF7)
    let baseGrad = CGGradient(
        colorsSpace: sRGB,
        colors: [
            rgba(246, 248, 252, 1.0),
            rgba(239, 243, 250, 1.0),
            rgba(230, 236, 247, 1.0),
        ] as CFArray,
        locations: [0.0, 0.55, 1.0]
    )!
    ctx.drawLinearGradient(
        baseGrad,
        start: CGPoint(x: W * 0.5, y: H),
        end: CGPoint(x: W * 0.5, y: 0),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )

    // 2. Top-center soft studio keylight highlight
    let topLight = CGGradient(
        colorsSpace: sRGB,
        colors: [
            rgba(255, 255, 255, 0.84),
            rgba(255, 255, 255, 0.0),
        ] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawRadialGradient(
        topLight,
        startCenter: CGPoint(x: W * 0.5, y: yTop(16)),
        startRadius: 0,
        endCenter: CGPoint(x: W * 0.5, y: yTop(16)),
        endRadius: 290,
        options: []
    )

    // 3. Delicate ambient sky-sapphire aura behind the center flow & pedestals
    let centerGlow = CGGradient(
        colorsSpace: sRGB,
        colors: [
            rgba(37, 118, 245, 0.095),
            rgba(14, 165, 233, 0.045),
            rgba(37, 99, 235, 0.0),
        ] as CFArray,
        locations: [0.0, 0.48, 1.0]
    )!
    ctx.drawRadialGradient(
        centerGlow,
        startCenter: CGPoint(x: W * 0.5, y: yTop(cfg.iconCenterY + 6)),
        startRadius: 0,
        endCenter: CGPoint(x: W * 0.5, y: yTop(cfg.iconCenterY + 6)),
        endRadius: 280,
        options: []
    )

    // Subtle secondary glow behind each pedestal (sapphire left, sky-cyan right)
    let leftAura = CGGradient(
        colorsSpace: sRGB,
        colors: [rgba(29, 78, 216, 0.080), rgba(29, 78, 216, 0.0)] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawRadialGradient(
        leftAura,
        startCenter: CGPoint(x: cfg.leftX, y: yTop(cfg.pedestalCenterY)),
        startRadius: 0,
        endCenter: CGPoint(x: cfg.leftX, y: yTop(cfg.pedestalCenterY)),
        endRadius: 145,
        options: []
    )

    let rightAura = CGGradient(
        colorsSpace: sRGB,
        colors: [rgba(14, 148, 233, 0.080), rgba(14, 148, 233, 0.0)] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawRadialGradient(
        rightAura,
        startCenter: CGPoint(x: cfg.rightX, y: yTop(cfg.pedestalCenterY)),
        startRadius: 0,
        endCenter: CGPoint(x: cfg.rightX, y: yTop(cfg.pedestalCenterY)),
        endRadius: 145,
        options: []
    )

    // 4. Whisper-subtle concentric radar rings echoing FOS.app's icon background geometry
    ctx.saveGState()
    let ringCenter = CGPoint(x: W * 0.5, y: yTop(cfg.iconCenterY + 4))
    for (radius, alpha) in [(94.0, 0.055), (148.0, 0.040), (206.0, 0.024)] as [(CGFloat, CGFloat)] {
        let ringRect = CGRect(x: ringCenter.x - radius, y: ringCenter.y - radius, width: radius * 2, height: radius * 2)
        ctx.setStrokeColor(rgba(30, 64, 175, alpha))
        ctx.setLineWidth(0.75)
        ctx.strokeEllipse(in: ringRect)
    }
    ctx.restoreGState()

    // 5. Crisp 1pt inner studio frame inset by 12pt
    ctx.saveGState()
    let outerFrameRect = rectTop(12, 12, W - 24, H - 24)
    let outerFramePath = CGPath(roundedRect: outerFrameRect, cornerWidth: 16, cornerHeight: 16, transform: nil)
    ctx.setStrokeColor(rgba(255, 255, 255, 0.80))
    ctx.setLineWidth(1.0)
    ctx.addPath(outerFramePath)
    ctx.strokePath()

    let hairlineRect = outerFrameRect.insetBy(dx: -0.5, dy: -0.5)
    let hairlinePath = CGPath(roundedRect: hairlineRect, cornerWidth: 16.5, cornerHeight: 16.5, transform: nil)
    ctx.setStrokeColor(rgba(148, 163, 184, 0.22))
    ctx.setLineWidth(0.75)
    ctx.addPath(hairlinePath)
    ctx.strokePath()
    ctx.restoreGState()

    // 6. Left & Right Two-Tier Frosted Glass Drop Pedestals
    //    Outer card (146x156 centered at y=210) frames both the icon and Finder's live label cleanly;
    //    subtle inner recessed squircle halo (94x94 centered at iconCenterY=198) frames the icon graphic.
    for (idx, cx) in [cfg.leftX, cfg.rightX].enumerated() {
        let pedCenter = CGPoint(x: cx, y: yTop(cfg.pedestalCenterY))
        let pedPath = superellipsePath(
            center: pedCenter,
            width: cfg.pedestalWidth,
            height: cfg.pedestalHeight,
            exponent: 4.8
        )

        // Ambient soft drop shadow
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -7.0 * scale),
            blur: 22.0 * scale,
            color: rgba(15, 23, 42, 0.072)
        )
        ctx.setFillColor(rgba(255, 255, 255, 0.74))
        ctx.addPath(pedPath)
        ctx.fillPath()
        ctx.restoreGState()

        // Secondary crisp contact shadow
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -1.5 * scale),
            blur: 4.5 * scale,
            color: rgba(30, 58, 138, 0.052)
        )
        ctx.setFillColor(rgba(255, 255, 255, 0.45))
        ctx.addPath(pedPath)
        ctx.fillPath()
        ctx.restoreGState()

        // Luminous frosted glass vertical gradient fill
        ctx.saveGState()
        ctx.addPath(pedPath)
        ctx.clip()
        let glassGrad = CGGradient(
            colorsSpace: sRGB,
            colors: [
                rgba(255, 255, 255, 0.94),
                rgba(250, 252, 255, 0.82),
                rgba(243, 247, 254, 0.76),
            ] as CFArray,
            locations: [0.0, 0.55, 1.0]
        )!
        ctx.drawLinearGradient(
            glassGrad,
            start: CGPoint(x: cx, y: pedCenter.y + cfg.pedestalHeight * 0.5),
            end: CGPoint(x: cx, y: pedCenter.y - cfg.pedestalHeight * 0.5),
            options: []
        )
        ctx.restoreGState()

        // Subtle recessed inner icon halo centered exactly at (cx, iconCenterY) — ends above Finder's text label!
        let wellCenter = CGPoint(x: cx, y: yTop(cfg.iconCenterY))
        let wellSize: CGFloat = 94.0
        let wellPath = superellipsePath(center: wellCenter, width: wellSize, height: wellSize, exponent: 4.8)
        ctx.saveGState()
        let wellTint = idx == 0 ? rgba(37, 99, 235, 0.042) : rgba(14, 148, 233, 0.042)
        ctx.setFillColor(wellTint)
        ctx.addPath(wellPath)
        ctx.fillPath()
        ctx.setStrokeColor(rgba(148, 163, 184, 0.14))
        ctx.setLineWidth(0.75)
        ctx.addPath(wellPath)
        ctx.strokePath()
        ctx.restoreGState()

        // Inner specular white rim (1.2pt) + crisp outer slate-sapphire hairline (0.85pt)
        ctx.saveGState()
        let innerRimPath = superellipsePath(
            center: pedCenter,
            width: cfg.pedestalWidth - 1.6,
            height: cfg.pedestalHeight - 1.6,
            exponent: 4.8
        )
        ctx.setStrokeColor(rgba(255, 255, 255, 0.96))
        ctx.setLineWidth(1.2)
        ctx.addPath(innerRimPath)
        ctx.strokePath()

        ctx.setStrokeColor(rgba(148, 163, 184, 0.28))
        ctx.setLineWidth(0.85)
        ctx.addPath(pedPath)
        ctx.strokePath()
        ctx.restoreGState()
    }

    // 7. Center Directional Flow Connector (echoing FOS.app's ">>" luminous sapphire-cyan chevrons)
    drawCenterFlowConnector(in: ctx, cfg: cfg, scale: scale, yTop: yTop)

    // 8. Top Header Typography ("FOS" + "Fast Open Save" pill + calm Chinese instruction) & Bottom Caption
    drawHeaderAndFooter(in: ctx, cfg: cfg, yTop: yTop, rectTop: rectTop)
}

func drawCenterFlowConnector(
    in ctx: CGContext,
    cfg: Config,
    scale: CGFloat,
    yTop: (CGFloat) -> CGFloat
) {
    let midX = (cfg.leftX + cfg.rightX) * 0.5
    // Align flow connector horizontally with the visual center between the icons
    let midY = yTop(cfg.iconCenterY + 4.0)

    let leftPedEdge = cfg.leftX + cfg.pedestalWidth * 0.5
    let rightPedEdge = cfg.rightX - cfg.pedestalWidth * 0.5
    let pillW: CGFloat = 78.0
    let pillH: CGFloat = 34.0
    let pillLeft = midX - pillW * 0.5
    let pillRight = midX + pillW * 0.5

    ctx.saveGState()
    let leftDotXs: [CGFloat] = [
        leftPedEdge + (pillLeft - leftPedEdge) * 0.35,
        leftPedEdge + (pillLeft - leftPedEdge) * 0.68,
    ]
    for (idx, dx) in leftDotXs.enumerated() {
        let r: CGFloat = 1.75
        let alpha: CGFloat = idx == 0 ? 0.22 : 0.36
        ctx.setFillColor(rgba(37, 99, 235, alpha))
        ctx.fillEllipse(in: CGRect(x: dx - r, y: midY - r, width: r * 2, height: r * 2))
    }

    let rightDotXs: [CGFloat] = [
        pillRight + (rightPedEdge - pillRight) * 0.32,
        pillRight + (rightPedEdge - pillRight) * 0.65,
    ]
    for (idx, dx) in rightDotXs.enumerated() {
        let r: CGFloat = 1.75
        let alpha: CGFloat = idx == 0 ? 0.38 : 0.24
        ctx.setFillColor(rgba(14, 148, 233, alpha))
        ctx.fillEllipse(in: CGRect(x: dx - r, y: midY - r, width: r * 2, height: r * 2))
    }
    ctx.restoreGState()

    // Frosted glass capsule pill around the 3 progressive chevrons
    let pillRect = CGRect(x: midX - pillW * 0.5, y: midY - pillH * 0.5, width: pillW, height: pillH)
    let pillPath = CGPath(roundedRect: pillRect, cornerWidth: pillH * 0.5, cornerHeight: pillH * 0.5, transform: nil)

    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -3.0 * scale),
        blur: 10.0 * scale,
        color: rgba(15, 23, 42, 0.06)
    )
    ctx.setFillColor(rgba(255, 255, 255, 0.85))
    ctx.addPath(pillPath)
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.setStrokeColor(rgba(255, 255, 255, 0.96))
    ctx.setLineWidth(1.0)
    let innerPill = CGPath(
        roundedRect: pillRect.insetBy(dx: 0.75, dy: 0.75),
        cornerWidth: (pillH - 1.5) * 0.5,
        cornerHeight: (pillH - 1.5) * 0.5,
        transform: nil
    )
    ctx.addPath(innerPill)
    ctx.strokePath()

    ctx.setStrokeColor(rgba(148, 163, 184, 0.28))
    ctx.setLineWidth(0.8)
    ctx.addPath(pillPath)
    ctx.strokePath()
    ctx.restoreGState()

    // Three progressive sapphire -> cyan chevrons (› › ›)
    let chevronSpecs: [(xOffset: CGFloat, color: CGColor, lineWidth: CGFloat, halfH: CGFloat, spanW: CGFloat)] = [
        (-15.5, rgba(37, 99, 235, 0.34), 2.2, 5.2, 4.8),
        (  0.0, rgba(29, 78, 216, 0.64), 2.4, 5.6, 5.2),
        ( 15.5, rgba(14, 132, 230, 0.96), 2.6, 6.0, 5.6),
    ]

    for spec in chevronSpecs {
        let tipX = midX + spec.xOffset + spec.spanW * 0.5
        let tailX = midX + spec.xOffset - spec.spanW * 0.5
        let chev = CGMutablePath()
        chev.move(to: CGPoint(x: tailX, y: midY + spec.halfH))
        chev.addLine(to: CGPoint(x: tipX, y: midY))
        chev.addLine(to: CGPoint(x: tailX, y: midY - spec.halfH))

        ctx.saveGState()
        ctx.setStrokeColor(spec.color)
        ctx.setLineWidth(spec.lineWidth)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.addPath(chev)
        ctx.strokePath()
        ctx.restoreGState()
    }
}

func drawHeaderAndFooter(
    in ctx: CGContext,
    cfg: Config,
    yTop: (CGFloat) -> CGFloat,
    rectTop: (CGFloat, CGFloat, CGFloat, CGFloat) -> CGRect
) {
    let W = cfg.canvasWidth

    // Header Row 1 (y ≈ 46 from top): "FOS" wordmark + "Fast Open Save" sapphire pill badge
    let titleAttrs: [NSAttributedString.Key: Any] = [
        .font: makeFont(size: 20.0, weight: .bold),
        .foregroundColor: nsColor(15, 23, 42, 1.0), // #0F172A deep slate
        .kern: -0.45,
    ]
    let titleStr = NSAttributedString(string: "FOS", attributes: titleAttrs)
    let titleSize = titleStr.size()

    let badgeAttrs: [NSAttributedString.Key: Any] = [
        .font: makeFont(size: 11.0, weight: .semibold),
        .foregroundColor: nsColor(29, 78, 216, 0.95), // #1D4ED8 sapphire
        .kern: 0.15,
    ]
    let badgeStr = NSAttributedString(string: "Fast Open Save", attributes: badgeAttrs)
    let badgeTextSize = badgeStr.size()
    let badgePadX: CGFloat = 9.5
    let badgeH: CGFloat = 21.0
    let badgeW: CGFloat = ceil(badgeTextSize.width + badgePadX * 2.0)
    let gap: CGFloat = 9.5

    let totalHeaderW = titleSize.width + gap + badgeW
    let startX = (W - totalHeaderW) * 0.5
    let headerRowCenterY: CGFloat = 42.0

    // Draw "FOS"
    let titleOrigin = NSPoint(
        x: startX,
        y: yTop(headerRowCenterY) - titleSize.height * 0.5
    )
    titleStr.draw(at: titleOrigin)

    // Draw "Fast Open Save" badge pill
    let badgeX = startX + titleSize.width + gap
    let badgeRect = rectTop(badgeX, headerRowCenterY - badgeH * 0.5, badgeW, badgeH)
    let badgePath = CGPath(roundedRect: badgeRect, cornerWidth: badgeH * 0.5, cornerHeight: badgeH * 0.5, transform: nil)

    ctx.saveGState()
    ctx.setFillColor(rgba(37, 99, 235, 0.085))
    ctx.addPath(badgePath)
    ctx.fillPath()
    ctx.setStrokeColor(rgba(37, 99, 235, 0.20))
    ctx.setLineWidth(0.85)
    ctx.addPath(badgePath)
    ctx.strokePath()
    ctx.restoreGState()

    let badgeTextOrigin = NSPoint(
        x: badgeX + (badgeW - badgeTextSize.width) * 0.5,
        y: yTop(headerRowCenterY) - badgeTextSize.height * 0.5
    )
    badgeStr.draw(at: badgeTextOrigin)

    // Header Row 2 (y ≈ 75 from top): Calm Chinese instruction
    let subtitleAttrs: [NSAttributedString.Key: Any] = [
        .font: makeFont(size: 12.5, weight: .regular),
        .foregroundColor: nsColor(82, 98, 122, 1.0), // refined muted slate
        .kern: 0.25,
    ]
    let subtitleStr = NSAttributedString(
        string: "将 FOS 拖入 Applications 文件夹即可完成安装",
        attributes: subtitleAttrs
    )
    let subtitleSize = subtitleStr.size()
    let subtitleCenterY: CGFloat = 70.0
    subtitleStr.draw(
        at: NSPoint(
            x: (W - subtitleSize.width) * 0.5,
            y: yTop(subtitleCenterY) - subtitleSize.height * 0.5
        )
    )

    // Quiet Bottom Caption (y ≈ 384 from top)
    let footerAttrs: [NSAttributedString.Key: Any] = [
        .font: makeFont(size: 11.0, weight: .medium),
        .foregroundColor: nsColor(136, 150, 171, 1.0), // #8896AB quiet slate
        .kern: 0.2,
    ]
    let footerStr = NSAttributedString(
        string: "v\(cfg.version)  ·  Apple Silicon (arm64)  ·  macOS 14+",
        attributes: footerAttrs
    )
    let footerSize = footerStr.size()
    let footerCenterY: CGFloat = 326.0
    footerStr.draw(
        at: NSPoint(
            x: (W - footerSize.width) * 0.5,
            y: yTop(footerCenterY) - footerSize.height * 0.5
        )
    )
}

func loadBestIconImage(from path: String, targetPoints: CGFloat) -> NSImage? {
    guard FileManager.default.fileExists(atPath: path),
          let img = NSImage(contentsOfFile: path) else {
        return nil
    }
    img.size = NSSize(width: targetPoints, height: targetPoints)
    return img
}

func drawShowcaseOverlay(in ctx: CGContext, cfg: Config, scale: CGFloat) {
    let H = cfg.canvasHeight
    let yTop: (CGFloat) -> CGFloat = { H - $0 }
    let rectTop: (CGFloat, CGFloat, CGFloat, CGFloat) -> CGRect = { x, y, w, h in
        CGRect(x: x, y: H - y - h, width: w, height: h)
    }

    let appIconCandidates = [
        "\(cfg.projectRoot)/Resources/AppIcon/AppIcon.iconset/icon_512x512@2x.png",
        "\(cfg.projectRoot)/Resources/AppIcon/AppIcon.icns",
        "\(cfg.projectRoot)/build/FOS.app/Contents/Resources/AppIcon.icns",
    ]
    var fosIcon: NSImage? = nil
    for candidate in appIconCandidates {
        if let loaded = loadBestIconImage(from: candidate, targetPoints: cfg.iconSize) {
            fosIcon = loaded
            break
        }
    }

    let appsIconPath = "/System/Library/CoreServices/CoreTypes.bundle/Contents/Resources/ApplicationsFolderIcon.icns"
    let appsIcon = loadBestIconImage(from: appsIconPath, targetPoints: cfg.iconSize)
        ?? NSWorkspace.shared.icon(forFile: "/Applications")

    let items: [(cx: CGFloat, icon: NSImage?, label: String, isAlias: Bool)] = [
        (cfg.leftX, fosIcon, cfg.appLabel, false),
        (cfg.rightX, appsIcon, "Applications", true),
    ]

    let labelAttrs: [NSAttributedString.Key: Any] = [
        .font: makeFont(size: 13.0, weight: .regular),
        .foregroundColor: nsColor(15, 23, 42, 0.96),
        .kern: -0.08,
    ]

    for item in items {
        if let icon = item.icon {
            let iconRect = rectTop(
                item.cx - cfg.iconSize * 0.5,
                cfg.iconCenterY - cfg.iconSize * 0.5,
                cfg.iconSize,
                cfg.iconSize
            )
            ctx.saveGState()
            ctx.setShadow(
                offset: CGSize(width: 0, height: -2.0 * scale),
                blur: 6.0 * scale,
                color: rgba(15, 23, 42, 0.14)
            )
            icon.draw(
                in: iconRect,
                from: .zero,
                operation: .sourceOver,
                fraction: 1.0,
                respectFlipped: true,
                hints: [.interpolation: NSImageInterpolation.high]
            )
            ctx.restoreGState()

            // Subtle macOS Finder alias badge on Applications symlink icon
            if item.isAlias {
                let badgeSize: CGFloat = 21.0
                let bx = item.cx - cfg.iconSize * 0.5 + 8.0
                let by = cfg.iconCenterY + cfg.iconSize * 0.5 - badgeSize - 10.0
                let bRect = rectTop(bx, by, badgeSize, badgeSize)
                ctx.saveGState()
                ctx.setShadow(offset: CGSize(width: 0, height: -1.0 * scale), blur: 2.5 * scale, color: rgba(15, 23, 42, 0.25))
                ctx.setFillColor(rgba(250, 251, 253, 0.96))
                ctx.fillEllipse(in: bRect)
                ctx.restoreGState()

                ctx.saveGState()
                ctx.setStrokeColor(rgba(15, 23, 42, 0.14))
                ctx.setLineWidth(0.5)
                ctx.strokeEllipse(in: bRect)
                // Curved alias arrow
                let arrow = CGMutablePath()
                let acx = bRect.midX
                let acy = bRect.midY
                arrow.move(to: CGPoint(x: acx - 3.2, y: acy - 4.2))
                arrow.addQuadCurve(
                    to: CGPoint(x: acx + 3.8, y: acy + 2.8),
                    control: CGPoint(x: acx - 3.2, y: acy + 2.8)
                )
                ctx.setStrokeColor(rgba(20, 24, 33, 0.90))
                ctx.setLineWidth(2.0)
                ctx.setLineCap(.round)
                ctx.addPath(arrow)
                ctx.strokePath()

                let head = CGMutablePath()
                head.move(to: CGPoint(x: acx + 0.8, y: acy + 4.8))
                head.addLine(to: CGPoint(x: acx + 4.4, y: acy + 2.8))
                head.addLine(to: CGPoint(x: acx + 1.8, y: acy - 0.5))
                ctx.addPath(head)
                ctx.strokePath()
                ctx.restoreGState()
            }
        }

        let attrLabel = NSAttributedString(string: item.label, attributes: labelAttrs)
        let labelSize = attrLabel.size()
        let labelOrigin = NSPoint(
            x: item.cx - labelSize.width * 0.5,
            y: yTop(cfg.labelTopY) - labelSize.height
        )
        attrLabel.draw(at: labelOrigin)
    }
}

func renderPNG(to outputPath: String, cfg: Config, scale: CGFloat, includeShowcaseOverlay: Bool) throws {
    let pixelW = Int(round(cfg.canvasWidth * scale))
    let pixelH = Int(round(cfg.canvasHeight * scale))

    guard let ctx = CGContext(
        data: nil,
        width: pixelW,
        height: pixelH,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: sRGB,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        throw NSError(domain: "GenerateDMGBackground", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to create CGContext"])
    }

    let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = nsCtx

    ctx.saveGState()
    ctx.scaleBy(x: scale, y: scale)
    drawBackground(in: ctx, cfg: cfg, scale: scale)
    if includeShowcaseOverlay {
        drawShowcaseOverlay(in: ctx, cfg: cfg, scale: scale)
    }
    ctx.restoreGState()

    NSGraphicsContext.restoreGraphicsState()

    guard let cgImage = ctx.makeImage() else {
        throw NSError(domain: "GenerateDMGBackground", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to create CGImage"])
    }

    let rep = NSBitmapImageRep(cgImage: cgImage)
    // Setting logical size to 660x420 ensures 72 DPI for 1x and 144 DPI for 2x (required by tiffutil -cathidpicheck).
    rep.size = NSSize(width: cfg.canvasWidth, height: cfg.canvasHeight)

    guard let pngData = rep.representation(using: .png, properties: [.interlaced: false]) else {
        throw NSError(domain: "GenerateDMGBackground", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to encode PNG"])
    }

    let outURL = URL(fileURLWithPath: outputPath)
    try FileManager.default.createDirectory(
        at: outURL.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    try pngData.write(to: outURL, options: .atomic)
}

do {
    let outDirURL = URL(fileURLWithPath: config.outputDir)
    try FileManager.default.createDirectory(at: outDirURL, withIntermediateDirectories: true)

    let png1x = outDirURL.appendingPathComponent("background.png").path
    let png2x = outDirURL.appendingPathComponent("background@2x.png").path
    let tiffOut = outDirURL.appendingPathComponent("background.tiff").path

    try renderPNG(to: png1x, cfg: config, scale: 1.0, includeShowcaseOverlay: false)
    try renderPNG(to: png2x, cfg: config, scale: 2.0, includeShowcaseOverlay: false)

    // Combine 1x (72 DPI) and 2x (144 DPI) into a multi-representation HiDPI TIFF
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/tiffutil")
    proc.arguments = ["-cathidpicheck", png1x, png2x, "-out", tiffOut]
    let errPipe = Pipe()
    let outPipe = Pipe()
    proc.standardError = errPipe
    proc.standardOutput = outPipe
    try proc.run()
    proc.waitUntilExit()
    if proc.terminationStatus != 0 {
        let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let outText = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        fputs("tiffutil failed (\(proc.terminationStatus)): \(outText) \(errText)\n", stderr)
        exit(proc.terminationStatus)
    }

    print("Generated DMG background assets:")
    print("  1x PNG:     \(png1x)")
    print("  2x PNG:     \(png2x)")
    print("  HiDPI TIFF: \(tiffOut)")

    if let previewPath = config.previewOutPath {
        try renderPNG(to: previewPath, cfg: config, scale: 2.0, includeShowcaseOverlay: true)
        print("  Preview 2x: \(previewPath)")
    }
} catch {
    fputs("Error generating DMG background: \(error)\n", stderr)
    exit(1)
}
