import AppKit
import ClashPulseCore
import SwiftUI

extension HealthLevel {
    var color: Color {
        switch self {
        case .good:
            return Color(red: 0.16, green: 0.72, blue: 0.38)
        case .warn:
            return Color(red: 0.95, green: 0.60, blue: 0.12)
        case .bad:
            return Color(red: 0.90, green: 0.25, blue: 0.24)
        case .unknown:
            return Color.secondary.opacity(0.55)
        }
    }

    var nsColor: NSColor {
        switch self {
        case .good:
            return NSColor.systemGreen
        case .warn:
            return NSColor.systemOrange
        case .bad:
            return NSColor.systemRed
        case .unknown:
            return NSColor.secondaryLabelColor
        }
    }

    var shortLabel: String {
        switch self {
        case .good: return "健康"
        case .warn: return "波动"
        case .bad: return "劣化"
        case .unknown: return "待测"
        }
    }
}

enum UIFormatters {
    static func sampleBarColor(for sample: ProbeSample, slowThresholdMs: Int) -> Color {
        guard sample.isSuccess, let latency = sample.latencyMs else {
            return HealthLevel.bad.color
        }
        let threshold = max(1, slowThresholdMs)
        if latency > threshold {
            return HealthLevel.bad.color
        }
        if latency > Int(Double(threshold) * 0.5) {
            return HealthLevel.warn.color
        }
        return HealthLevel.good.color
    }

    static func compactNodeName(_ raw: String, maxLength: Int = 14) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxLength, maxLength > 1 else {
            return trimmed
        }
        return String(trimmed.prefix(maxLength - 1)) + "…"
    }

    static func shortProfileTag(for profile: ProbeProfile) -> String {
        switch profile.id {
        case "preset.antigravity":
            return "Anti"
        case "preset.openai":
            return "OAI"
        case "preset.claude":
            return "Cld"
        case "preset.github":
            return "GH"
        case "preset.gstatic204":
            return "204"
        default:
            let trimmed = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.count <= 4 {
                return trimmed
            }
            return String(trimmed.prefix(4))
        }
    }
}

@MainActor
enum AppIconCache {
    static let headerIcon: NSImage? = {
        guard Bundle.main.bundleURL.pathExtension == "app",
              Bundle.main.bundleIdentifier != nil else {
            return nil
        }
        let iconFile = Bundle.main.object(forInfoDictionaryKey: "CFBundleIconFile") as? String
        let iconName = Bundle.main.object(forInfoDictionaryKey: "CFBundleIconName") as? String
        guard !(iconFile ?? "").isEmpty || !(iconName ?? "").isEmpty else {
            return nil
        }
        guard let source = NSImage(named: NSImage.applicationIconName) else {
            return nil
        }
        return downsample(source, pointSize: 20, scale: 2)
    }()

    private static func downsample(_ image: NSImage, pointSize: Int, scale: Int) -> NSImage? {
        let pixelSize = pointSize * scale // 40x40px for 20pt @2x
        var proposedRect = NSRect(x: 0, y: 0, width: pixelSize, height: pixelSize)
        guard let ctx = CGContext(
            data: nil,
            width: pixelSize,
            height: pixelSize,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .high
        let drawRect = CGRect(x: 0, y: 0, width: pixelSize, height: pixelSize)
        if let cgImage = image.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil) {
            ctx.draw(cgImage, in: drawRect)
        } else {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            image.draw(in: drawRect, from: .zero, operation: .copy, fraction: 1.0)
            NSGraphicsContext.restoreGraphicsState()
        }
        guard let output = ctx.makeImage() else { return nil }
        let result = NSImage(cgImage: output, size: NSSize(width: pointSize, height: pointSize))
        result.isTemplate = false
        return result
    }
}

struct MenuBarIconCacheKey: Hashable {
    let healthLevel: HealthLevel
    let isDisconnected: Bool
    let appearanceName: NSAppearance.Name
}

@MainActor
enum MenuBarIconFactory {
    private static let maxCacheEntries = 16
    private static let pointSize: CGFloat = 18
    private static let scale: CGFloat = 2
    private static var cache: [MenuBarIconCacheKey: NSImage] = [:]

    private static let goodColor = NSColor(name: nil) { appearance in
        if appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua {
            return NSColor(srgbRed: 34.0 / 255.0, green: 197.0 / 255.0, blue: 94.0 / 255.0, alpha: 1.0)
        }
        return NSColor(srgbRed: 22.0 / 255.0, green: 163.0 / 255.0, blue: 74.0 / 255.0, alpha: 1.0)
    }

    private static let warnColor = NSColor(name: nil) { appearance in
        if appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua {
            return NSColor(srgbRed: 245.0 / 255.0, green: 158.0 / 255.0, blue: 11.0 / 255.0, alpha: 1.0)
        }
        return NSColor(srgbRed: 217.0 / 255.0, green: 119.0 / 255.0, blue: 6.0 / 255.0, alpha: 1.0)
    }

    private static let badColor = NSColor(name: nil) { appearance in
        if appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua {
            return NSColor(srgbRed: 239.0 / 255.0, green: 68.0 / 255.0, blue: 68.0 / 255.0, alpha: 1.0)
        }
        return NSColor(srgbRed: 220.0 / 255.0, green: 38.0 / 255.0, blue: 38.0 / 255.0, alpha: 1.0)
    }

    static func icon(
        healthLevel: HealthLevel,
        isDisconnected: Bool,
        appearanceName: NSAppearance.Name
    ) -> NSImage {
        let normalizedAppearance: NSAppearance.Name = (appearanceName == .darkAqua) ? .darkAqua : .aqua
        let normalizedHealth: HealthLevel = isDisconnected ? .unknown : healthLevel
        let key = MenuBarIconCacheKey(
            healthLevel: normalizedHealth,
            isDisconnected: isDisconnected,
            appearanceName: normalizedAppearance
        )
        if let cached = cache[key] {
            return cached
        }
        if cache.count >= maxCacheEntries {
            cache.removeAll(keepingCapacity: true)
        }

        let pixelSize = Int(pointSize * scale) // 36x36px for 18pt @2x
        guard let ctx = CGContext(
            data: nil,
            width: pixelSize,
            height: pixelSize,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            let fallback = NSImage(size: NSSize(width: pointSize, height: pointSize))
            fallback.isTemplate = false
            return fallback
        }

        let appearance = NSAppearance(named: normalizedAppearance) ?? NSAppearance(named: .aqua)
        let drawIcon = {
            ctx.setAllowsAntialiasing(true)
            ctx.setShouldAntialias(true)
            // Flip to match the original 18x18 top-left coordinate space at 2x Retina scale.
            ctx.scaleBy(x: scale, y: scale)
            ctx.translateBy(x: 0.0, y: pointSize)
            ctx.scaleBy(x: 1.0, y: -1.0)

            let labelCG = resolvedCGColor(NSColor.labelColor)
            let labelAlpha = labelCG.alpha
            let opaqueLabelCG = labelCG.copy(alpha: 1.0) ?? labelCG

            ctx.saveGState()
            ctx.setAlpha(labelAlpha)
            ctx.beginTransparencyLayer(auxiliaryInfo: nil)

            let catPath = CGMutablePath()
            catPath.move(to: CGPoint(x: 3.02, y: 2.52))
            catPath.addCurve(
                to: CGPoint(x: 3.80, y: 2.35),
                control1: CGPoint(x: 3.08, y: 2.17),
                control2: CGPoint(x: 3.50, y: 2.05)
            )
            catPath.addLine(to: CGPoint(x: 5.30, y: 4.10))
            catPath.addCurve(
                to: CGPoint(x: 7.70, y: 4.10),
                control1: CGPoint(x: 6.02, y: 3.92),
                control2: CGPoint(x: 6.98, y: 3.92)
            )
            catPath.addLine(to: CGPoint(x: 9.20, y: 2.35))
            catPath.addCurve(
                to: CGPoint(x: 9.98, y: 2.52),
                control1: CGPoint(x: 9.50, y: 2.05),
                control2: CGPoint(x: 9.92, y: 2.17)
            )
            catPath.addLine(to: CGPoint(x: 11.84, y: 13.91))
            catPath.addCurve(
                to: CGPoint(x: 9.38, y: 16.48),
                control1: CGPoint(x: 12.08, y: 15.37),
                control2: CGPoint(x: 11.00, y: 16.48)
            )
            catPath.addLine(to: CGPoint(x: 3.62, y: 16.48))
            catPath.addCurve(
                to: CGPoint(x: 1.16, y: 13.91),
                control1: CGPoint(x: 2.00, y: 16.48),
                control2: CGPoint(x: 0.92, y: 15.37)
            )
            catPath.closeSubpath()

            // Round eye cutouts using even-odd fill.
            catPath.addEllipse(in: CGRect(x: 4.20, y: 6.30, width: 1.70, height: 1.70))
            catPath.addEllipse(in: CGRect(x: 7.10, y: 6.30, width: 1.70, height: 1.70))

            ctx.setFillColor(opaqueLabelCG)
            ctx.addPath(catPath)
            ctx.fillPath(using: .evenOdd)

            // Curled tail on the right, sitting well below the status bubble.
            let tailPath = CGMutablePath()
            tailPath.move(to: CGPoint(x: 9.50, y: 15.75))
            tailPath.addCurve(
                to: CGPoint(x: 15.00, y: 11.80),
                control1: CGPoint(x: 13.60, y: 15.75),
                control2: CGPoint(x: 15.40, y: 13.90)
            )
            tailPath.addCurve(
                to: CGPoint(x: 12.60, y: 10.30),
                control1: CGPoint(x: 14.70, y: 10.30),
                control2: CGPoint(x: 13.50, y: 9.80)
            )

            ctx.setStrokeColor(opaqueLabelCG)
            ctx.setLineWidth(1.4)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.addPath(tailPath)
            ctx.strokePath()

            ctx.endTransparencyLayer()
            ctx.restoreGState()

            // Upper-right status bubble dot (~5.5pt diameter).
            let bubbleRect = CGRect(x: 11.50, y: 1.50, width: 5.50, height: 5.50)
            if isDisconnected {
                let mutedCG = resolvedCGColor(NSColor.secondaryLabelColor)
                let mutedAlpha = mutedCG.alpha
                let opaqueMutedCG = mutedCG.copy(alpha: 1.0) ?? mutedCG

                ctx.saveGState()
                ctx.setAlpha(mutedAlpha)
                ctx.beginTransparencyLayer(auxiliaryInfo: nil)

                ctx.setStrokeColor(opaqueMutedCG)
                ctx.setLineWidth(1.0)
                ctx.setLineCap(.round)
                ctx.strokeEllipse(in: bubbleRect.insetBy(dx: 0.55, dy: 0.55))

                ctx.move(to: CGPoint(x: 12.94, y: 5.56))
                ctx.addLine(to: CGPoint(x: 15.56, y: 2.94))
                ctx.strokePath()

                ctx.endTransparencyLayer()
                ctx.restoreGState()
            } else {
                switch normalizedHealth {
                case .good:
                    ctx.setFillColor(resolvedCGColor(goodColor))
                    ctx.fillEllipse(in: bubbleRect)
                case .warn:
                    ctx.setFillColor(resolvedCGColor(warnColor))
                    ctx.fillEllipse(in: bubbleRect)
                case .bad:
                    ctx.setFillColor(resolvedCGColor(badColor))
                    ctx.fillEllipse(in: bubbleRect)
                case .unknown:
                    ctx.setFillColor(resolvedCGColor(NSColor.secondaryLabelColor))
                    ctx.fillEllipse(in: bubbleRect)
                }
            }
        }

        if let appearance {
            appearance.performAsCurrentDrawingAppearance(drawIcon)
        } else {
            drawIcon()
        }

        guard let cgImage = ctx.makeImage() else {
            let fallback = NSImage(size: NSSize(width: pointSize, height: pointSize))
            fallback.isTemplate = false
            return fallback
        }
        let image = NSImage(cgImage: cgImage, size: NSSize(width: pointSize, height: pointSize))
        image.isTemplate = false
        cache[key] = image
        return image
    }

    private static func resolvedCGColor(_ color: NSColor) -> CGColor {
        color.usingColorSpace(.sRGB)?.cgColor ?? color.cgColor
    }
}
