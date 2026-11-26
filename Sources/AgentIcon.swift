import AppKit
import CoreImage
import SwiftUI

/// Resolve the artwork from the installed apps so package builds don't carry copied icons.
struct AgentIcon: View {
    let provider: QuotaProvider
    let size: CGFloat
    var saturation = 1.0
    var fillsTile = false

    var body: some View {
        Group {
            if let artwork = AgentArtwork.image(for: provider, saturation: saturation, fillsTile: fillsTile) {
                Image(nsImage: artwork).resizable().interpolation(.high)
                    .aspectRatio(contentMode: fillsTile ? .fill : .fit)
            } else {
                Image(systemName: provider == .codex ? "chevron.left.forwardslash.chevron.right" : "sparkles")
                    .font(.system(size: size * 0.58, weight: .semibold))
            }
        }
        .frame(width: size, height: size)
        .clipped()
        .accessibilityHidden(true)
    }
}

@MainActor private enum AgentArtwork {
    private static let workspace = NSWorkspace.shared
    private static let context = CIContext(options: [.cacheIntermediates: false])
    private static let cache = NSCache<NSString, NSImage>()

    static func image(for provider: QuotaProvider, saturation: Double, fillsTile: Bool) -> NSImage? {
        let step = Int((saturation * 100).rounded())
        let key = "\(provider.rawValue):\(step):\(fillsTile)" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        guard let source = source(for: provider) else { return nil }

        var result = source
        if (step != 100 || fillsTile),
           let raster = largestRaster(in: source) {
            let artwork = fillsTile ? croppingTransparentPadding(raster) : raster
            let input = CIImage(cgImage: artwork)
            let factor = 144 / max(input.extent.width, input.extent.height)
            let scaled = input.transformed(by: CGAffineTransform(scaleX: factor, y: factor))
            let output = scaled.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: Double(step) / 100])
            if let rendered = context.createCGImage(output, from: output.extent) {
                result = NSImage(cgImage: rendered, size: output.extent.size)
            }
        }

        cache.countLimit = 144
        cache.setObject(result, forKey: key)
        return result
    }

    private static func largestRaster(in image: NSImage) -> CGImage? {
        let representations = image.representations.compactMap { $0 as? NSBitmapImageRep }
        return representations.max { $0.pixelsWide < $1.pixelsWide }?.cgImage
            ?? image.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    /// App icons often include a transparent margin and shadow. Exclude that
    /// margin for full-bleed tiles; small icons retain their original padding.
    private static func croppingTransparentPadding(_ image: CGImage) -> CGImage {
        let size = 192
        guard let bitmap = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                                     bytesPerRow: size * 4,
                                     space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                        | CGBitmapInfo.byteOrder32Big.rawValue),
              let data = bitmap.data?.assumingMemoryBound(to: UInt8.self) else { return image }
        bitmap.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
        var left = size, right = -1, top = size, bottom = -1
        for y in 0..<size {
            for x in 0..<size where data[(y * size + x) * 4 + 3] >= 208 {
                left = min(left, x); right = max(right, x)
                top = min(top, y); bottom = max(bottom, y)
            }
        }
        guard right - left >= size / 2, bottom - top >= size / 2,
              let sampled = bitmap.makeImage() else { return image }
        let bounds = CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1)
        return sampled.cropping(to: bounds) ?? image
    }

    private static func source(for provider: QuotaProvider) -> NSImage? {
        let name = provider == .codex ? "ChatGPT" : "ZCode"
        let roots = [URL(fileURLWithPath: "/Applications"),
                     FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")]
        let application = roots.map { $0.appendingPathComponent(name + ".app") }
            .first { FileManager.default.fileExists(atPath: $0.path) }
        let bundleID = provider == .codex ? "com.openai.chat" : "dev.zcode.app"
        guard let app = application ?? workspace.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        // This ChatGPT bundle also carries a Codex icon. Use its explicit ChatGPT artwork.
        let resource = provider == .codex ? "icon-chatgpt" : "icon"
        if let url = Bundle(url: app)?.url(forResource: resource, withExtension: "icns"),
           let icon = NSImage(contentsOf: url) { return icon }
        return workspace.icon(forFile: app.path)
    }
}
