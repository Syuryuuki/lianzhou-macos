import AppKit
import SwiftUI

/// 连舟自身的应用图标，用作连接状态与验证流程的品牌标识。
/// 只承担装饰作用，含义由旁边的标题文字表达，因此对辅助功能隐藏。
@MainActor
struct AppIconView: View {
    let size: CGFloat

    var body: some View {
        Image(nsImage: Self.image)
            .resizable()
            .interpolation(.high)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }

    private static let image: NSImage = {
        if let image = NSImage(named: "AppIcon") {
            return image
        }
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let image = NSImage(contentsOf: url) {
            return image
        }
        if let image = NSApplication.shared.applicationIconImage {
            return image
        }
        return NSImage(size: NSSize(width: 64, height: 64))
    }()
}
