//
//  ShortcutIconExporter.swift
//  SideCove
//

import AppIntents
import CoreImage
import CoreImage.CIFilterBuiltins
import Photos
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Appearance & Target Models

/// Supported iOS Home Screen icon appearances for Shortcut icon export.
nonisolated enum ShortcutIconAppearance: String, CaseIterable, Identifiable, Codable, Sendable, AppEnum {
    case light
    case dark
    case clear

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .light: "Light"
        case .dark: "Dark"
        case .clear: "Clear"
        }
    }

    var fileSuffix: String {
        switch self {
        case .light: "Light"
        case .dark: "Dark"
        case .clear: "Clear"
        }
    }

    var systemImage: String {
        switch self {
        case .light: "sun.max.fill"
        case .dark: "moon.fill"
        case .clear: "sparkles"
        }
    }

    static var typeDisplayRepresentation: TypeDisplayRepresentation {
        TypeDisplayRepresentation(name: "Icon Style")
    }

    static var caseDisplayRepresentations: [ShortcutIconAppearance: DisplayRepresentation] {
        [
            .light: DisplayRepresentation(
                title: "Light",
                subtitle: "Standard light Home Screen icon",
                image: .init(systemName: "sun.max.fill")
            ),
            .dark: DisplayRepresentation(
                title: "Dark",
                subtitle: "Dark Mode Home Screen icon",
                image: .init(systemName: "moon.fill")
            ),
            .clear: DisplayRepresentation(
                title: "Clear",
                subtitle: "Liquid Glass clear Home Screen icon",
                image: .init(systemName: "sparkles")
            )
        ]
    }
}

/// Identifies which app's shortcut icon should be rendered or exported.
nonisolated enum ShortcutIconTarget: Identifiable, Hashable, Sendable {
    case containerApp(ContainerAppRecord)
    case sideCoveHost

    var id: String {
        switch self {
        case .containerApp(let app):
            return "container:\(app.id.uuidString)"
        case .sideCoveHost:
            return "sidecove.host"
        }
    }

    var displayName: String {
        switch self {
        case .containerApp(let app):
            return app.displayName
        case .sideCoveHost:
            return "SideCove"
        }
    }

    var subtitle: String {
        switch self {
        case .containerApp(let app):
            return app.bundleIdentifier
        case .sideCoveHost:
            return "Exit Container & Open SideCove"
        }
    }

    var filenameSlug: String {
        let raw = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = raw.unicodeScalars.map { scalar -> Character in
            if allowed.contains(scalar) {
                return Character(scalar)
            }
            return "-"
        }
        let collapsed = String(cleaned)
            .split(separator: "-")
            .joined(separator: "-")
        return collapsed.isEmpty ? "App" : collapsed
    }
}

nonisolated enum ShortcutIconExportError: LocalizedError, Sendable {
    case iconUnavailable(String)
    case pngEncodingFailed
    case photoLibraryDenied

    var errorDescription: String? {
        switch self {
        case .iconUnavailable(let name):
            return "Could not load an app icon for \(name)."
        case .pngEncodingFailed:
            return "Failed to encode the rendered icon as PNG."
        case .photoLibraryDenied:
            return "Photos permission is required to save icons to your Photo Library. Allow access in Settings → SideCove → Photos, or use Save to Files."
        }
    }
}

// MARK: - Core Rendering Engine

/// Extracts native Light/Dark renditions from app bundles and renders crisp 1024×1024
/// Light, Dark, and Liquid Glass Clear PNG icons for Apple Shortcuts Home Screen bookmarks.
nonisolated enum ShortcutIconExporter {
    static let exportDimension: CGFloat = 1024
    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    static func suggestedFilename(
        for target: ShortcutIconTarget,
        appearance: ShortcutIconAppearance
    ) -> String {
        "\(target.filenameSlug)-\(appearance.fileSuffix)-Icon.png"
    }

    static func exportPNGData(
        for target: ShortcutIconTarget,
        appearance: ShortcutIconAppearance,
        dimension: CGFloat = exportDimension
    ) throws -> Data {
        guard let image = renderIcon(for: target, appearance: appearance, dimension: dimension) else {
            throw ShortcutIconExportError.iconUnavailable(target.displayName)
        }
        guard let data = image.pngData() else {
            throw ShortcutIconExportError.pngEncodingFailed
        }
        return data
    }

    static func renderIcon(
        for target: ShortcutIconTarget,
        appearance: ShortcutIconAppearance,
        dimension: CGFloat = exportDimension
    ) -> UIImage? {
        let sources = resolveSourceIcons(for: target)
        let baseLight = sources.light ?? makeFallbackIcon(for: target, dimension: dimension)

        switch appearance {
        case .light:
            return renderOpaqueSquare(baseLight, dimension: dimension, backgroundColor: .white)

        case .dark:
            if let nativeDark = sources.nativeDark {
                return renderOpaqueSquare(nativeDark, dimension: dimension, backgroundColor: UIColor(red: 0.09, green: 0.09, blue: 0.11, alpha: 1))
            }
            return synthesizeDarkIcon(from: baseLight, dimension: dimension)

        case .clear:
            return synthesizeClearGlassIcon(from: baseLight, dimension: dimension)
        }
    }

    // MARK: - Native Bundle Asset Extraction

    private struct ResolvedIconSources {
        let light: UIImage?
        let nativeDark: UIImage?
    }

    private static func resolveSourceIcons(for target: ShortcutIconTarget) -> ResolvedIconSources {
        switch target {
        case .sideCoveHost:
            let bundle = ContainerShortcutCatalog.hostBundleURL.flatMap { Bundle(url: $0) } ?? Bundle.main
            return extractIconsFromBundle(bundle, fallbackCachedURL: nil)

        case .containerApp(let app):
            let cachedURL = ContainerStorage.iconFileURL(for: app.id)
            if let bundleURL = app.bundleURL, let bundle = Bundle(url: bundleURL) {
                return extractIconsFromBundle(bundle, fallbackCachedURL: cachedURL)
            }
            let cachedImage = cachedURL.flatMap { UIImage(contentsOfFile: $0.path) }
            return ResolvedIconSources(light: cachedImage, nativeDark: nil)
        }
    }

    private static func extractIconsFromBundle(
        _ bundle: Bundle,
        fallbackCachedURL: URL?
    ) -> ResolvedIconSources {
        let lightTrait = UITraitCollection(userInterfaceStyle: .light)
        let darkTrait = UITraitCollection(userInterfaceStyle: .dark)

        var candidateAssetNames: [String] = []
        if let info = bundle.infoDictionary,
           let icons = info["CFBundleIcons"] as? [String: Any],
           let primary = icons["CFBundlePrimaryIcon"] as? [String: Any] {
            if let iconName = primary["CFBundleIconName"] as? String, !iconName.isEmpty {
                candidateAssetNames.append(iconName)
            }
            if let iconFiles = primary["CFBundleIconFiles"] as? [String] {
                candidateAssetNames.append(contentsOf: iconFiles.reversed())
            }
        }
        if !candidateAssetNames.contains("AppIcon") {
            candidateAssetNames.append("AppIcon")
        }

        var bestLight: UIImage?
        var bestNativeDark: UIImage?

        for name in candidateAssetNames {
            let lightCandidate = UIImage(named: name, in: bundle, compatibleWith: lightTrait)
            let darkCandidate = UIImage(named: name, in: bundle, compatibleWith: darkTrait)

            if let lightCandidate, isHigherResolution(lightCandidate, than: bestLight) {
                bestLight = lightCandidate
            }
            if let lightCandidate,
               let darkCandidate,
               imagesDifferSignificantly(lightCandidate, darkCandidate),
               isHigherResolution(darkCandidate, than: bestNativeDark) {
                bestNativeDark = darkCandidate
            }
        }

        // Also scan bundle root for highest-resolution loose icon PNGs (common in decrypted IPAs).
        if let looseLight = findLargestIconPNG(in: bundle.bundleURL),
           isHigherResolution(looseLight, than: bestLight) {
            bestLight = looseLight
        }

        if bestLight == nil, let fallbackCachedURL, let cached = UIImage(contentsOfFile: fallbackCachedURL.path) {
            bestLight = cached
        }

        return ResolvedIconSources(light: bestLight, nativeDark: bestNativeDark)
    }

    private static func findLargestIconPNG(in bundleURL: URL) -> UIImage? {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: bundleURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        let iconCandidates = entries.filter { url in
            let lower = url.lastPathComponent.lowercased()
            return lower.hasSuffix(".png") && (lower.contains("appicon") || lower.hasPrefix("icon"))
        }

        var best: UIImage?
        var bestPixels: CGFloat = 0

        for url in iconCandidates {
            guard let img = UIImage(contentsOfFile: url.path) else { continue }
            let pixels = img.size.width * img.scale * img.size.height * img.scale
            if pixels > bestPixels {
                bestPixels = pixels
                best = img
            }
        }
        return best
    }

    private static func isHigherResolution(_ candidate: UIImage, than current: UIImage?) -> Bool {
        guard let current else { return true }
        let candidatePixels = candidate.size.width * candidate.scale * candidate.size.height * candidate.scale
        let currentPixels = current.size.width * current.scale * current.size.height * current.scale
        return candidatePixels > currentPixels
    }

    /// Compares two icons on a 16×16 thumbnail to determine whether the bundle actually provides
    /// a distinct native Dark Mode rendition rather than returning the same image for both traits.
    private static func imagesDifferSignificantly(_ lhs: UIImage, _ rhs: UIImage) -> Bool {
        guard let a = sampleRGBA(lhs, size: 16), let b = sampleRGBA(rhs, size: 16), a.count == b.count else {
            return false
        }
        var totalDiff = 0
        for idx in stride(from: 0, to: a.count, by: 4) {
            totalDiff += abs(Int(a[idx]) - Int(b[idx]))
            totalDiff += abs(Int(a[idx + 1]) - Int(b[idx + 1]))
            totalDiff += abs(Int(a[idx + 2]) - Int(b[idx + 2]))
        }
        let averageChannelDiff = Double(totalDiff) / Double((a.count / 4) * 3)
        return averageChannelDiff > 8.0
    }

    // MARK: - Pixel Analysis & Foreground Extraction

    private struct BorderBackdropAnalysis {
        let isUniformBackdrop: Bool
        let averageRed: Double
        let averageGreen: Double
        let averageBlue: Double
        let averageLuminance: Double
        let colorSpread: Double
    }

    private static func sampleRGBA(_ image: UIImage, size: Int) -> [UInt8]? {
        guard let cgImage = normalizedCGImage(from: image) else { return nil }
        let bytesPerRow = size * 4
        var buffer = [UInt8](repeating: 0, count: bytesPerRow * size)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: &buffer,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ) else {
            return nil
        }
        context.interpolationQuality = .medium
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: size, height: size))
        return buffer
    }

    private static func analyzeBorderBackdrop(from image: UIImage) -> BorderBackdropAnalysis {
        let gridSize = 48
        guard let pixels = sampleRGBA(image, size: gridSize) else {
            return BorderBackdropAnalysis(
                isUniformBackdrop: false,
                averageRed: 0,
                averageGreen: 0,
                averageBlue: 0,
                averageLuminance: 0.5,
                colorSpread: 1.0
            )
        }

        var borderColors: [(r: Double, g: Double, b: Double)] = []
        borderColors.reserveCapacity(gridSize * 4)

        func appendPixel(x: Int, y: Int) {
            let offset = (y * gridSize + x) * 4
            let alpha = Double(pixels[offset + 3]) / 255.0
            guard alpha > 0.1 else { return }
            let r = min(1.0, (Double(pixels[offset]) / 255.0) / alpha)
            let g = min(1.0, (Double(pixels[offset + 1]) / 255.0) / alpha)
            let b = min(1.0, (Double(pixels[offset + 2]) / 255.0) / alpha)
            borderColors.append((r, g, b))
        }

        for x in 0..<gridSize {
            appendPixel(x: x, y: 1)
            appendPixel(x: x, y: gridSize - 2)
        }
        for y in 2..<(gridSize - 2) {
            appendPixel(x: 1, y: y)
            appendPixel(x: gridSize - 2, y: y)
        }

        guard !borderColors.isEmpty else {
            return BorderBackdropAnalysis(
                isUniformBackdrop: true,
                averageRed: 1,
                averageGreen: 1,
                averageBlue: 1,
                averageLuminance: 1,
                colorSpread: 0
            )
        }

        let count = Double(borderColors.count)
        let avgR = borderColors.reduce(0.0) { $0 + $1.r } / count
        let avgG = borderColors.reduce(0.0) { $0 + $1.g } / count
        let avgB = borderColors.reduce(0.0) { $0 + $1.b } / count
        let avgLum = 0.2126 * avgR + 0.7152 * avgG + 0.0722 * avgB

        var totalDistance = 0.0
        for color in borderColors {
            let dr = color.r - avgR
            let dg = color.g - avgG
            let db = color.b - avgB
            totalDistance += sqrt(dr * dr + dg * dg + db * db)
        }
        let spread = totalDistance / count

        return BorderBackdropAnalysis(
            isUniformBackdrop: spread < 0.18,
            averageRed: avgR,
            averageGreen: avgG,
            averageBlue: avgB,
            averageLuminance: avgLum,
            colorSpread: spread
        )
    }

    /// Builds a smooth edge-connected foreground mask (white = foreground glyph, black = backdrop)
    /// using BFS flood-fill from the perimeter so matching interior glyph pixels are preserved.
    private static func buildEdgeConnectedForegroundMask(
        from image: UIImage,
        backdrop: BorderBackdropAnalysis,
        maskSize: Int = 256,
        tolerance: Double = 0.22
    ) -> CGImage? {
        guard let pixels = sampleRGBA(image, size: maskSize) else { return nil }

        let totalPixels = maskSize * maskSize
        var isBackground = [Bool](repeating: false, count: totalPixels)
        var distanceMap = [Double](repeating: 1.0, count: totalPixels)

        for idx in 0..<totalPixels {
            let offset = idx * 4
            let alpha = Double(pixels[offset + 3]) / 255.0
            if alpha < 0.12 {
                distanceMap[idx] = 0
                continue
            }
            let r = min(1.0, (Double(pixels[offset]) / 255.0) / alpha)
            let g = min(1.0, (Double(pixels[offset + 1]) / 255.0) / alpha)
            let b = min(1.0, (Double(pixels[offset + 2]) / 255.0) / alpha)
            let dr = r - backdrop.averageRed
            let dg = g - backdrop.averageGreen
            let db = b - backdrop.averageBlue
            distanceMap[idx] = sqrt(dr * dr + dg * dg + db * db)
        }

        // BFS starting from all 4 border edges
        var queue = [Int]()
        queue.reserveCapacity(totalPixels / 2)

        func tryEnqueue(_ idx: Int) {
            guard !isBackground[idx], distanceMap[idx] <= tolerance else { return }
            isBackground[idx] = true
            queue.append(idx)
        }

        for x in 0..<maskSize {
            tryEnqueue(x)
            tryEnqueue((maskSize - 1) * maskSize + x)
        }
        for y in 1..<(maskSize - 1) {
            tryEnqueue(y * maskSize)
            tryEnqueue(y * maskSize + (maskSize - 1))
        }

        var head = 0
        while head < queue.count {
            let current = queue[head]
            head += 1
            let x = current % maskSize
            let y = current / maskSize
            if x > 0 { tryEnqueue(current - 1) }
            if x + 1 < maskSize { tryEnqueue(current + 1) }
            if y > 0 { tryEnqueue(current - maskSize) }
            if y + 1 < maskSize { tryEnqueue(current + maskSize) }
        }

        // Convert to soft grayscale mask (with feathered transition for boundary pixels)
        var maskBytes = [UInt8](repeating: 255, count: totalPixels)
        let featherLow = tolerance * 0.55
        let featherHigh = tolerance * 1.15
        let featherSpan = max(0.01, featherHigh - featherLow)

        for idx in 0..<totalPixels {
            if isBackground[idx] {
                let d = distanceMap[idx]
                if d <= featherLow {
                    maskBytes[idx] = 0
                } else {
                    let t = min(1.0, max(0.0, (d - featherLow) / featherSpan))
                    maskBytes[idx] = UInt8((t * 255.0).rounded())
                }
            } else {
                maskBytes[idx] = 255
            }
        }

        let graySpace = CGColorSpaceCreateDeviceGray()
        guard let provider = CGDataProvider(data: Data(maskBytes) as CFData),
              let rawMask = CGImage(
                width: maskSize,
                height: maskSize,
                bitsPerComponent: 8,
                bitsPerPixel: 8,
                bytesPerRow: maskSize,
                space: graySpace,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
              ) else {
            return nil
        }

        // Light Gaussian blur softens stair-stepping when scaled up to 1024×1024
        let ciMask = CIImage(cgImage: rawMask)
        let blur = CIFilter.gaussianBlur()
        blur.inputImage = ciMask.clampedToExtent()
        blur.radius = 1.0
        guard let blurred = blur.outputImage?.cropped(to: ciMask.extent) else {
            return rawMask
        }
        return ciContext.createCGImage(blurred, from: ciMask.extent) ?? rawMask
    }

    // MARK: - Dark Mode Icon Synthesis

    private static func synthesizeDarkIcon(from source: UIImage, dimension: CGFloat) -> UIImage? {
        let baseSquare = renderOpaqueSquare(source, dimension: dimension, backgroundColor: .white) ?? source
        let analysis = analyzeBorderBackdrop(from: baseSquare)

        // Case 1: Light/bright uniform background -> replace backdrop with iOS Dark Mode charcoal gradient
        if analysis.isUniformBackdrop && analysis.averageLuminance > 0.68,
           let maskCG = buildEdgeConnectedForegroundMask(from: baseSquare, backdrop: analysis) {
            return renderDarkReplacedBackdrop(
                source: baseSquare,
                foregroundMask: maskCG,
                dimension: dimension
            )
        }

        // Case 2: Colorful or already-dark icon -> apply deep iOS Dark Mode tone grading
        return renderDarkGradedIcon(source: baseSquare, alreadyDark: analysis.averageLuminance < 0.25, dimension: dimension)
    }

    private static func renderDarkReplacedBackdrop(
        source: UIImage,
        foregroundMask: CGImage,
        dimension: CGFloat
    ) -> UIImage? {
        guard let sourceCG = normalizedCGImage(from: source) else { return source }
        let rect = CGRect(x: 0, y: 0, width: dimension, height: dimension)

        // Slightly lift very dark foreground glyphs so black logos stay crisp on charcoal
        let sourceCI = CIImage(cgImage: sourceCG)
        let colorControls = CIFilter.colorControls()
        colorControls.inputImage = sourceCI
        colorControls.saturation = 1.14
        colorControls.brightness = 0.05
        colorControls.contrast = 1.06

        let highlightShadow = CIFilter.highlightShadowAdjust()
        highlightShadow.inputImage = colorControls.outputImage ?? sourceCI
        highlightShadow.shadowAmount = 0.45
        highlightShadow.highlightAmount = 1.0

        let gradedCG = highlightShadow.outputImage
            .flatMap { ciContext.createCGImage($0, from: sourceCI.extent) } ?? sourceCG

        // Build transparent foreground image using the grayscale mask via CIBlendWithMask
        let clearBackground = CIImage(color: .clear).cropped(to: sourceCI.extent)
        let scaledMask = CIImage(cgImage: foregroundMask).transformed(
            by: CGAffineTransform(
                scaleX: sourceCI.extent.width / CGFloat(foregroundMask.width),
                y: sourceCI.extent.height / CGFloat(foregroundMask.height)
            )
        )
        let blend = CIFilter.blendWithMask()
        blend.inputImage = CIImage(cgImage: gradedCG)
        blend.backgroundImage = clearBackground
        blend.maskImage = scaledMask

        let foregroundCG = blend.outputImage
            .flatMap { ciContext.createCGImage($0, from: sourceCI.extent) }

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true

        return UIGraphicsImageRenderer(size: rect.size, format: format).image { rendererContext in
            let cg = rendererContext.cgContext

            // Authentic iOS Dark Mode icon backdrop gradient (#2B2B30 -> #141417)
            let colors = [
                UIColor(red: 0.175, green: 0.175, blue: 0.195, alpha: 1.0).cgColor,
                UIColor(red: 0.085, green: 0.085, blue: 0.098, alpha: 1.0).cgColor
            ] as CFArray
            if let gradient = CGGradient(
                colorsSpace: CGColorSpaceCreateDeviceRGB(),
                colors: colors,
                locations: [0.0, 1.0]
            ) {
                cg.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: dimension * 0.5, y: 0),
                    end: CGPoint(x: dimension * 0.5, y: dimension),
                    options: []
                )
            }

            // Subtle radial top sheen
            let sheenColors = [
                UIColor.white.withAlphaComponent(0.065).cgColor,
                UIColor.clear.cgColor
            ] as CFArray
            if let sheen = CGGradient(
                colorsSpace: CGColorSpaceCreateDeviceRGB(),
                colors: sheenColors,
                locations: [0.0, 1.0]
            ) {
                cg.drawRadialGradient(
                    sheen,
                    startCenter: CGPoint(x: dimension * 0.5, y: dimension * 0.12),
                    startRadius: 0,
                    endCenter: CGPoint(x: dimension * 0.5, y: dimension * 0.12),
                    endRadius: dimension * 0.72,
                    options: []
                )
            }

            if let foregroundCG {
                // Soft dark drop shadow behind lifted glyph
                cg.saveGState()
                cg.setShadow(
                    offset: CGSize(width: 0, height: dimension * 0.012),
                    blur: dimension * 0.032,
                    color: UIColor.black.withAlphaComponent(0.42).cgColor
                )
                UIImage(cgImage: foregroundCG).draw(in: rect)
                cg.restoreGState()
            } else {
                source.draw(in: rect)
            }
        }
    }

    private static func renderDarkGradedIcon(
        source: UIImage,
        alreadyDark: Bool,
        dimension: CGFloat
    ) -> UIImage? {
        guard let sourceCG = normalizedCGImage(from: source) else { return source }
        let inputCI = CIImage(cgImage: sourceCG)

        let exposure = CIFilter.exposureAdjust()
        exposure.inputImage = inputCI
        exposure.ev = alreadyDark ? -0.18 : -0.68

        let controls = CIFilter.colorControls()
        controls.inputImage = exposure.outputImage ?? inputCI
        controls.saturation = alreadyDark ? 1.08 : 1.18
        controls.contrast = alreadyDark ? 1.08 : 1.15
        controls.brightness = alreadyDark ? -0.02 : -0.04

        let outputCG = controls.outputImage
            .flatMap { ciContext.createCGImage($0, from: inputCI.extent) } ?? sourceCG

        let rect = CGRect(x: 0, y: 0, width: dimension, height: dimension)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true

        return UIGraphicsImageRenderer(size: rect.size, format: format).image { rendererContext in
            let cg = rendererContext.cgContext
            UIImage(cgImage: outputCG).draw(in: rect)

            // Subtle dark-mode depth glaze
            let overlayColors = [
                UIColor.black.withAlphaComponent(alreadyDark ? 0.04 : 0.12).cgColor,
                UIColor.black.withAlphaComponent(alreadyDark ? 0.14 : 0.28).cgColor
            ] as CFArray
            if let gradient = CGGradient(
                colorsSpace: CGColorSpaceCreateDeviceRGB(),
                colors: overlayColors,
                locations: [0.0, 1.0]
            ) {
                cg.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: dimension * 0.5, y: 0),
                    end: CGPoint(x: dimension * 0.5, y: dimension),
                    options: []
                )
            }
        }
    }

    // MARK: - Clear (Liquid Glass) Icon Synthesis

    private static func synthesizeClearGlassIcon(from source: UIImage, dimension: CGFloat) -> UIImage? {
        let baseSquare = renderOpaqueSquare(source, dimension: dimension, backgroundColor: .white) ?? source
        let analysis = analyzeBorderBackdrop(from: baseSquare)

        if analysis.isUniformBackdrop,
           let maskCG = buildEdgeConnectedForegroundMask(from: baseSquare, backdrop: analysis, tolerance: 0.20) {
            return renderClearGlassWithForegroundMask(
                source: baseSquare,
                foregroundMask: maskCG,
                dimension: dimension
            )
        }

        return renderClearGlassFullBleed(source: baseSquare, dimension: dimension)
    }

    private static func renderClearGlassWithForegroundMask(
        source: UIImage,
        foregroundMask: CGImage,
        dimension: CGFloat
    ) -> UIImage? {
        guard let sourceCG = normalizedCGImage(from: source) else { return source }
        let inputCI = CIImage(cgImage: sourceCG)

        // Convert foreground artwork into luminous frosted silver-white glass keeping internal shading
        let mono = CIFilter.colorMonochrome()
        mono.inputImage = inputCI
        mono.color = CIColor(red: 0.94, green: 0.96, blue: 1.0, alpha: 1.0)
        mono.intensity = 1.0

        let controls = CIFilter.colorControls()
        controls.inputImage = mono.outputImage ?? inputCI
        controls.brightness = 0.26
        controls.contrast = 1.18
        controls.saturation = 0.0

        let sharpen = CIFilter.unsharpMask()
        sharpen.inputImage = controls.outputImage ?? inputCI
        sharpen.radius = 2.2
        sharpen.intensity = 0.45

        let luminousForegroundCI = sharpen.outputImage ?? inputCI
        let clearBG = CIImage(color: .clear).cropped(to: inputCI.extent)
        let scaledMask = CIImage(cgImage: foregroundMask).transformed(
            by: CGAffineTransform(
                scaleX: inputCI.extent.width / CGFloat(foregroundMask.width),
                y: inputCI.extent.height / CGFloat(foregroundMask.height)
            )
        )

        let blend = CIFilter.blendWithMask()
        blend.inputImage = luminousForegroundCI
        blend.backgroundImage = clearBG
        blend.maskImage = scaledMask

        let glyphCG = blend.outputImage
            .flatMap { ciContext.createCGImage($0, from: inputCI.extent) }

        let rect = CGRect(x: 0, y: 0, width: dimension, height: dimension)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = false

        return UIGraphicsImageRenderer(size: rect.size, format: format).image { rendererContext in
            let cg = rendererContext.cgContext

            drawLiquidGlassBackdrop(in: cg, rect: rect)

            if let glyphCG {
                // Soft ambient shadow beneath floating glass glyph
                cg.saveGState()
                cg.setShadow(
                    offset: CGSize(width: 0, height: dimension * 0.015),
                    blur: dimension * 0.036,
                    color: UIColor.black.withAlphaComponent(0.32).cgColor
                )
                UIImage(cgImage: glyphCG).draw(in: rect, blendMode: .normal, alpha: 0.94)
                cg.restoreGState()
            }

            drawLiquidGlassSpecularRim(in: cg, rect: rect)
        }
    }

    private static func renderClearGlassFullBleed(source: UIImage, dimension: CGFloat) -> UIImage? {
        guard let sourceCG = normalizedCGImage(from: source) else { return source }
        let inputCI = CIImage(cgImage: sourceCG)

        let mono = CIFilter.photoEffectMono()
        mono.inputImage = inputCI

        let controls = CIFilter.colorControls()
        controls.inputImage = mono.outputImage ?? inputCI
        controls.brightness = 0.06
        controls.contrast = 1.24
        controls.saturation = 0.0

        let sharpen = CIFilter.unsharpMask()
        sharpen.inputImage = controls.outputImage ?? inputCI
        sharpen.radius = 2.0
        sharpen.intensity = 0.5

        let monoCG = sharpen.outputImage
            .flatMap { ciContext.createCGImage($0, from: inputCI.extent) } ?? sourceCG

        let rect = CGRect(x: 0, y: 0, width: dimension, height: dimension)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = false

        return UIGraphicsImageRenderer(size: rect.size, format: format).image { rendererContext in
            let cg = rendererContext.cgContext

            drawLiquidGlassBackdrop(in: cg, rect: rect)

            // Blend frosted monochrome artwork into the Liquid Glass substrate
            UIImage(cgImage: monoCG).draw(in: rect, blendMode: .screen, alpha: 0.62)
            UIImage(cgImage: monoCG).draw(in: rect, blendMode: .normal, alpha: 0.34)

            drawLiquidGlassSpecularRim(in: cg, rect: rect)
        }
    }

    private static func drawLiquidGlassBackdrop(in cg: CGContext, rect: CGRect) {
        let dim = rect.width
        let colors = [
            UIColor(red: 0.78, green: 0.82, blue: 0.88, alpha: 0.36).cgColor,
            UIColor(red: 0.36, green: 0.39, blue: 0.45, alpha: 0.44).cgColor,
            UIColor(red: 0.18, green: 0.20, blue: 0.25, alpha: 0.56).cgColor
        ] as CFArray
        if let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: colors,
            locations: [0.0, 0.48, 1.0]
        ) {
            cg.drawLinearGradient(
                gradient,
                start: CGPoint(x: dim * 0.15, y: 0),
                end: CGPoint(x: dim * 0.85, y: dim),
                options: []
            )
        }

        // Top-left frosted refraction bloom
        let bloomColors = [
            UIColor.white.withAlphaComponent(0.28).cgColor,
            UIColor.white.withAlphaComponent(0.06).cgColor,
            UIColor.clear.cgColor
        ] as CFArray
        if let bloom = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: bloomColors,
            locations: [0.0, 0.45, 1.0]
        ) {
            cg.drawRadialGradient(
                bloom,
                startCenter: CGPoint(x: dim * 0.22, y: dim * 0.16),
                startRadius: 0,
                endCenter: CGPoint(x: dim * 0.22, y: dim * 0.16),
                endRadius: dim * 0.78,
                options: []
            )
        }
    }

    private static func drawLiquidGlassSpecularRim(in cg: CGContext, rect: CGRect) {
        let dim = rect.width
        // Diagonal glass reflection sweep
        let sheenColors = [
            UIColor.white.withAlphaComponent(0.22).cgColor,
            UIColor.white.withAlphaComponent(0.03).cgColor,
            UIColor.clear.cgColor,
            UIColor.white.withAlphaComponent(0.10).cgColor
        ] as CFArray
        if let sheen = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: sheenColors,
            locations: [0.0, 0.34, 0.72, 1.0]
        ) {
            cg.drawLinearGradient(
                sheen,
                start: CGPoint(x: 0, y: 0),
                end: CGPoint(x: dim, y: dim),
                options: []
            )
        }

        // Subtle inner edge rim highlight
        let inset = dim * 0.012
        let borderRect = rect.insetBy(dx: inset, dy: inset)
        cg.setStrokeColor(UIColor.white.withAlphaComponent(0.32).cgColor)
        cg.setLineWidth(dim * 0.014)
        cg.stroke(borderRect)
    }

    // MARK: - Helpers

    private static func renderOpaqueSquare(
        _ image: UIImage,
        dimension: CGFloat,
        backgroundColor: UIColor
    ) -> UIImage? {
        let rect = CGRect(x: 0, y: 0, width: dimension, height: dimension)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true

        return UIGraphicsImageRenderer(size: rect.size, format: format).image { context in
            backgroundColor.setFill()
            context.fill(rect)
            image.draw(in: rect)
        }
    }

    private static func normalizedCGImage(from image: UIImage) -> CGImage? {
        if let cg = image.cgImage, image.imageOrientation == .up {
            return cg
        }
        let size = CGSize(
            width: max(1, image.size.width * image.scale),
            height: max(1, image.size.height * image.scale)
        )
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = false
        let redrawn = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        return redrawn.cgImage
    }

    private static func makeFallbackIcon(for target: ShortcutIconTarget, dimension: CGFloat) -> UIImage {
        let rect = CGRect(x: 0, y: 0, width: dimension, height: dimension)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true

        return UIGraphicsImageRenderer(size: rect.size, format: format).image { context in
            let cg = context.cgContext
            let colors: [CGColor]
            let symbolName: String
            switch target {
            case .sideCoveHost:
                colors = [
                    UIColor(red: 0.58, green: 0.22, blue: 1.0, alpha: 1.0).cgColor,
                    UIColor(red: 0.37, green: 0.14, blue: 0.86, alpha: 1.0).cgColor
                ]
                symbolName = "arrow.uturn.backward.circle.fill"
            case .containerApp:
                colors = [
                    UIColor.systemBlue.cgColor,
                    UIColor.systemIndigo.cgColor
                ]
                symbolName = "shippingbox.fill"
            }

            if let gradient = CGGradient(
                colorsSpace: CGColorSpaceCreateDeviceRGB(),
                colors: colors as CFArray,
                locations: [0.0, 1.0]
            ) {
                cg.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: dimension * 0.5, y: 0),
                    end: CGPoint(x: dimension * 0.5, y: dimension),
                    options: []
                )
            }

            let config = UIImage.SymbolConfiguration(pointSize: dimension * 0.44, weight: .semibold)
            if let symbol = UIImage(systemName: symbolName, withConfiguration: config)?
                .withTintColor(.white, renderingMode: .alwaysOriginal) {
                let symbolSize = symbol.size
                let origin = CGPoint(
                    x: (dimension - symbolSize.width) / 2,
                    y: (dimension - symbolSize.height) / 2
                )
                symbol.draw(at: origin)
            }
        }
    }
}

// MARK: - FileDocument & Photos Saving Helpers

struct ShortcutIconPNGDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.png] }

    let pngData: Data

    init(pngData: Data) {
        self.pngData = pngData
    }

    init(configuration: ReadConfiguration) throws {
        self.pngData = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: pngData)
    }
}

nonisolated struct ShortcutIconTransferable: Transferable, Sendable {
    let pngData: Data
    let filename: String

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .png) { item in
            item.pngData
        }
        .suggestedFileName { item in
            item.filename
        }
    }
}

private enum ShortcutIconPhotoSaver {
    static func savePNGDataToPhotos(_ items: [Data]) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw ShortcutIconExportError.photoLibraryDenied
        }

        try await PHPhotoLibrary.shared().performChanges {
            for data in items {
                let request = PHAssetCreationRequest.forAsset()
                let options = PHAssetResourceCreationOptions()
                options.uniformTypeIdentifier = UTType.png.identifier
                request.addResource(with: .photo, data: data, options: options)
            }
        }
    }
}

// MARK: - SwiftUI Export Sheet

/// Interactive sheet for previewing and exporting Light, Dark, and Clear (Liquid Glass)
/// shortcut icons to Photos, Files, or the system Share Sheet.
struct ShortcutIconExportSheet: View {
    private enum PreviewBackdrop: String, CaseIterable, Identifiable {
        case vibrant
        case dark
        case light

        var id: String { rawValue }

        var title: String {
            switch self {
            case .vibrant: "Wallpaper"
            case .dark: "Dark"
            case .light: "Light"
            }
        }
    }

    let target: ShortcutIconTarget

    @Environment(\.dismiss) private var dismiss

    @State private var selectedAppearance: ShortcutIconAppearance = .light
    @State private var previewBackdrop: PreviewBackdrop = .vibrant
    @State private var renderedImages: [ShortcutIconAppearance: UIImage] = [:]
    @State private var renderedPNGData: [ShortcutIconAppearance: Data] = [:]
    @State private var isRendering = true
    @State private var isSavingPhotos = false
    @State private var isShowingFileExporter = false
    @State private var fileExportDocument: ShortcutIconPNGDocument?
    @State private var fileExportName: String = "Icon.png"
    @State private var statusBanner: (isError: Bool, message: String)?

    private var selectedImage: UIImage? {
        renderedImages[selectedAppearance]
    }

    private var selectedPNGData: Data? {
        renderedPNGData[selectedAppearance]
    }

    var body: some View {
        NavigationStack {
            List {
                previewSection
                exportActionsSection
                instructionsSection
            }
            .navigationTitle("Shortcut Icon")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
            .task(id: target.id) {
                await generateAllVariants()
            }
            .fileExporter(
                isPresented: $isShowingFileExporter,
                document: fileExportDocument,
                contentType: .png,
                defaultFilename: fileExportName
            ) { result in
                switch result {
                case .success:
                    statusBanner = (false, "Saved \(selectedAppearance.displayName) icon to Files.")
                case .failure(let error):
                    statusBanner = (true, error.localizedDescription)
                }
            }
        }
    }

    // MARK: - Sections

    private var previewSection: some View {
        Section {
            VStack(spacing: 18) {
                ZStack {
                    backdropView
                        .frame(height: 196)
                        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))

                    VStack(spacing: 10) {
                        Group {
                            if let image = selectedImage {
                                Image(uiImage: image)
                                    .resizable()
                                    .scaledToFill()
                            } else {
                                ProgressView()
                            }
                        }
                        .frame(width: 104, height: 104)
                        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 24, style: .continuous)
                                .strokeBorder(.white.opacity(selectedAppearance == .clear ? 0.45 : 0.16), lineWidth: 1)
                        }
                        .shadow(color: .black.opacity(0.28), radius: 14, y: 8)

                        Text(target.displayName)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(previewBackdrop == .light ? .black : .white)
                            .shadow(
                                color: previewBackdrop == .light ? .clear : .black.opacity(0.45),
                                radius: 2,
                                y: 1
                            )
                            .lineLimit(1)
                    }
                }

                // 3-up Light / Dark / Clear quick comparison selector
                HStack(spacing: 12) {
                    ForEach(ShortcutIconAppearance.allCases) { appearance in
                        Button {
                            withAnimation(.snappy(duration: 0.2)) {
                                selectedAppearance = appearance
                                statusBanner = nil
                            }
                        } label: {
                            VStack(spacing: 6) {
                                ZStack {
                                    miniBackdrop(for: appearance)
                                        .frame(width: 66, height: 66)
                                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))

                                    if let img = renderedImages[appearance] {
                                        Image(uiImage: img)
                                            .resizable()
                                            .scaledToFill()
                                            .frame(width: 52, height: 52)
                                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    } else {
                                        ProgressView()
                                            .controlSize(.small)
                                    }
                                }
                                .overlay {
                                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                                        .strokeBorder(
                                            selectedAppearance == appearance ? Color.accentColor : Color.secondary.opacity(0.2),
                                            lineWidth: selectedAppearance == appearance ? 2.5 : 1
                                        )
                                }

                                Text(appearance.displayName)
                                    .font(.caption.weight(selectedAppearance == appearance ? .semibold : .regular))
                                    .foregroundStyle(selectedAppearance == appearance ? .primary : .secondary)
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.plain)
                    }
                }

                Picker("Preview Backdrop", selection: $previewBackdrop) {
                    ForEach(PreviewBackdrop.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
            }
            .padding(.vertical, 6)
        } header: {
            Text("\(target.displayName) • 1024×1024 PNG")
        }
    }

    private var exportActionsSection: some View {
        Section {
            if let statusBanner {
                HStack(spacing: 10) {
                    Image(systemName: statusBanner.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(statusBanner.isError ? .orange : .green)
                    Text(statusBanner.message)
                        .font(.subheadline)
                }
            }

            Button {
                Task { await saveSelectedToPhotos() }
            } label: {
                HStack {
                    Label("Save \(selectedAppearance.displayName) Icon to Photos", systemImage: "photo.badge.arrow.down")
                    Spacer()
                    if isSavingPhotos {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
            }
            .disabled(isRendering || isSavingPhotos || selectedPNGData == nil)

            Button {
                guard let pngData = selectedPNGData else { return }
                fileExportDocument = ShortcutIconPNGDocument(pngData: pngData)
                fileExportName = ShortcutIconExporter.suggestedFilename(for: target, appearance: selectedAppearance)
                isShowingFileExporter = true
            } label: {
                Label("Save \(selectedAppearance.displayName) Icon to Files", systemImage: "folder.badge.plus")
            }
            .disabled(isRendering || selectedPNGData == nil)

            if let pngData = selectedPNGData, let previewImage = selectedImage {
                let filename = ShortcutIconExporter.suggestedFilename(for: target, appearance: selectedAppearance)
                ShareLink(
                    item: ShortcutIconTransferable(pngData: pngData, filename: filename),
                    preview: SharePreview(
                        "\(target.displayName) (\(selectedAppearance.displayName))",
                        image: Image(uiImage: previewImage)
                    )
                ) {
                    Label("Share \(selectedAppearance.displayName) Icon…", systemImage: "square.and.arrow.up")
                }
            }

            Button {
                Task { await saveAllThreeToPhotos() }
            } label: {
                Label("Save All 3 (Light, Dark & Clear) to Photos", systemImage: "square.stack.3d.up.fill")
            }
            .disabled(isRendering || isSavingPhotos || renderedPNGData.count < ShortcutIconAppearance.allCases.count)
        } header: {
            Text("Export")
        }
    }

    private var instructionsSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                Text("Create a shortcut using SideCove's **Launch Container App** action, tap **Add to Home Screen**, then tap the icon placeholder and choose your exported Light, Dark, or Clear PNG.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                ShortcutsLink()
                    .shortcutsLinkStyle(.automatic)
            }
            .padding(.vertical, 4)
        } header: {
            Text("Home Screen Shortcut Tip")
        }
    }

    // MARK: - Backdrops

    @ViewBuilder
    private var backdropView: some View {
        switch previewBackdrop {
        case .vibrant:
            LinearGradient(
                colors: [
                    Color(red: 0.16, green: 0.25, blue: 0.52),
                    Color(red: 0.34, green: 0.20, blue: 0.56),
                    Color(red: 0.14, green: 0.36, blue: 0.48)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        case .dark:
            Color(red: 0.08, green: 0.08, blue: 0.10)
        case .light:
            Color(red: 0.93, green: 0.94, blue: 0.97)
        }
    }

    @ViewBuilder
    private func miniBackdrop(for appearance: ShortcutIconAppearance) -> some View {
        switch appearance {
        case .light:
            Color(red: 0.92, green: 0.93, blue: 0.96)
        case .dark:
            Color(red: 0.10, green: 0.10, blue: 0.12)
        case .clear:
            LinearGradient(
                colors: [
                    Color(red: 0.20, green: 0.34, blue: 0.62),
                    Color(red: 0.44, green: 0.24, blue: 0.62)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
    }

    // MARK: - Async Rendering & Saving

    private func generateAllVariants() async {
        isRendering = true
        let currentTarget = target

        let outputs: [(ShortcutIconAppearance, UIImage, Data)] = await Task.detached(priority: .userInitiated) {
            var results: [(ShortcutIconAppearance, UIImage, Data)] = []
            for appearance in ShortcutIconAppearance.allCases {
                if let image = ShortcutIconExporter.renderIcon(for: currentTarget, appearance: appearance),
                   let data = image.pngData() {
                    results.append((appearance, image, data))
                }
            }
            return results
        }.value

        var images: [ShortcutIconAppearance: UIImage] = [:]
        var pngs: [ShortcutIconAppearance: Data] = [:]
        for (appearance, image, data) in outputs {
            images[appearance] = image
            pngs[appearance] = data
        }
        renderedImages = images
        renderedPNGData = pngs
        isRendering = false
    }

    private func saveSelectedToPhotos() async {
        guard let pngData = selectedPNGData else { return }
        isSavingPhotos = true
        statusBanner = nil
        defer { isSavingPhotos = false }

        do {
            try await ShortcutIconPhotoSaver.savePNGDataToPhotos([pngData])
            statusBanner = (false, "Saved \(selectedAppearance.displayName) icon to Photos.")
        } catch {
            statusBanner = (true, error.localizedDescription)
        }
    }

    private func saveAllThreeToPhotos() async {
        let allData = ShortcutIconAppearance.allCases.compactMap { renderedPNGData[$0] }
        guard !allData.isEmpty else { return }
        isSavingPhotos = true
        statusBanner = nil
        defer { isSavingPhotos = false }

        do {
            try await ShortcutIconPhotoSaver.savePNGDataToPhotos(allData)
            statusBanner = (false, "Saved Light, Dark, and Clear icons to Photos.")
        } catch {
            statusBanner = (true, error.localizedDescription)
        }
    }
}
