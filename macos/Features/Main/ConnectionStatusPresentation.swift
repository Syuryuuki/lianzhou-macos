import AppKit
import SwiftUI

/// Presentation-only mapping for the shared connection state.
enum ConnectionStatusTone: Equatable {
    case secondary
    case active
    case success
    case failure

    var color: Color {
        switch self {
        case .secondary:
            return .secondary
        case .active:
            return Color(nsColor: .systemBlue)
        case .success:
            return Color(nsColor: .systemGreen)
        case .failure:
            return Color(nsColor: .systemRed)
        }
    }
}

struct ConnectionStatusPresentation: Equatable {
    let title: String
    let symbolName: String
    let tone: ConnectionStatusTone
    /// 应用图标右下角的小角标；nil 表示只显示应用图标本身。
    let badgeSymbolName: String?

    init(state: ConnectionState) {
        switch state {
        case .disconnected:
            title = "未连接"
            symbolName = "network.slash"
            tone = .secondary
            badgeSymbolName = nil
        case .starting:
            title = "正在连接…"
            symbolName = "arrow.triangle.2.circlepath"
            tone = .active
            badgeSymbolName = "arrow.triangle.2.circlepath"
        case .running:
            title = "已连接"
            symbolName = "network"
            tone = .success
            badgeSymbolName = "checkmark"
        case .stopping:
            title = "正在断开…"
            symbolName = "hourglass"
            tone = .active
            badgeSymbolName = "hourglass"
        case .reconnecting:
            title = "等待重连…"
            symbolName = "arrow.triangle.2.circlepath"
            tone = .active
            badgeSymbolName = "arrow.triangle.2.circlepath"
        case .interrupted:
            title = "连接已中断"
            symbolName = "network.slash"
            tone = .failure
            badgeSymbolName = "exclamationmark.triangle"
        case .failed:
            title = "连接失败"
            symbolName = "exclamationmark.triangle"
            tone = .failure
            badgeSymbolName = "exclamationmark.triangle"
        }
    }
}
