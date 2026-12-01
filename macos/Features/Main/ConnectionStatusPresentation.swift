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

    init(state: ConnectionState) {
        switch state {
        case .disconnected:
            title = "未连接"
            symbolName = "network.slash"
            tone = .secondary
        case .starting:
            title = "正在连接…"
            symbolName = "arrow.triangle.2.circlepath"
            tone = .active
        case .running:
            title = "已连接"
            symbolName = "network"
            tone = .success
        case .stopping:
            title = "正在断开…"
            symbolName = "hourglass"
            tone = .active
        case .reconnecting:
            title = "等待重连…"
            symbolName = "arrow.triangle.2.circlepath"
            tone = .active
        case .interrupted:
            title = "连接已中断"
            symbolName = "network.slash"
            tone = .failure
        case .failed:
            title = "连接失败"
            symbolName = "exclamationmark.triangle"
            tone = .failure
        }
    }
}
