import SwiftUI

/// Everything the interface needs to know about an agent besides its quota.
/// Adding an agent means one enum case in QuotaProvider plus its entry here.
extension QuotaProvider {
    var defaultsKey: String { self == .codex ? "codexEnabled" : "glmEnabled" }

    /// Fallback symbol when the installed app icon cannot be found.
    var symbol: String { self == .codex ? "chevron.left.forwardslash.chevron.right" : "sparkles" }

    var appName: String { self == .codex ? "ChatGPT" : "ZCode" }
    var bundleID: String { self == .codex ? "com.openai.chat" : "dev.zcode.app" }
    /// The ChatGPT bundle also carries a Codex icon; name its own artwork explicitly.
    var iconResource: String { self == .codex ? "icon-chatgpt" : "icon" }

    func accent(saturation: Double) -> Color {
        self == .codex ? IslandPalette.tint(0.23, 0.59, 0.97, saturation: saturation)
            : IslandPalette.tint(0.59, 0.35, 0.98, saturation: saturation)
    }
}
