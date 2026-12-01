import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// 用同一组轮廓绘制 App 图标和可随系统变色的菜单栏图标。
// swift macos/Scripts/render-icons.swift <输出目录>

enum MenuMark: String, CaseIterable {
    case plain = "MenuBarIcon"
    case connected = "MenuBarIconConnected"
    case connecting = "MenuBarIconConnecting"
    case warning = "MenuBarIconWarning"
}

enum RenderError: Error {
    case bitmapContext
    case pngDestination(URL)
    case pdfContext(URL)
}

func gray(_ level: CGFloat, alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: level, green: level, blue: level, alpha: alpha)
}

func drawBoat(in context: CGContext, color: CGColor) {
    let sails = CGMutablePath()
    sails.move(to: CGPoint(x: 8.71, y: 2.67))
    sails.addQuadCurve(to: CGPoint(x: 3.94, y: 8.02), control: CGPoint(x: 6.99, y: 5.39))
    sails.addQuadCurve(to: CGPoint(x: 4.16, y: 8.53), control: CGPoint(x: 3.48, y: 8.53))
    sails.addLine(to: CGPoint(x: 8.69, y: 8.53))
    sails.addQuadCurve(to: CGPoint(x: 9.10, y: 8.12), control: CGPoint(x: 9.10, y: 8.53))
    sails.addLine(to: CGPoint(x: 9.10, y: 2.82))
    sails.addQuadCurve(to: CGPoint(x: 8.71, y: 2.67), control: CGPoint(x: 9.10, y: 2.15))
    sails.closeSubpath()

    sails.move(to: CGPoint(x: 10.43, y: 2.35))
    sails.addQuadCurve(to: CGPoint(x: 10.90, y: 2.14), control: CGPoint(x: 10.43, y: 1.66))
    sails.addLine(to: CGPoint(x: 16.28, y: 7.94))
    sails.addQuadCurve(to: CGPoint(x: 16.08, y: 8.53), control: CGPoint(x: 16.82, y: 8.53))
    sails.addLine(to: CGPoint(x: 10.86, y: 8.53))
    sails.addQuadCurve(to: CGPoint(x: 10.43, y: 8.10), control: CGPoint(x: 10.43, y: 8.53))
    sails.closeSubpath()

    let hull = CGMutablePath()
    hull.move(to: CGPoint(x: 2.03, y: 9.91))
    hull.addLine(to: CGPoint(x: 17.97, y: 9.91))
    hull.addQuadCurve(to: CGPoint(x: 18.57, y: 10.89), control: CGPoint(x: 19.14, y: 9.91))
    hull.addLine(to: CGPoint(x: 17.01, y: 13.55))
    hull.addQuadCurve(to: CGPoint(x: 12.27, y: 16.01), control: CGPoint(x: 15.49, y: 16.01))
    hull.addLine(to: CGPoint(x: 7.73, y: 16.01))
    hull.addQuadCurve(to: CGPoint(x: 2.99, y: 13.55), control: CGPoint(x: 4.51, y: 16.01))
    hull.addLine(to: CGPoint(x: 1.43, y: 10.89))
    hull.addQuadCurve(to: CGPoint(x: 2.03, y: 9.91), control: CGPoint(x: 0.86, y: 9.91))
    hull.closeSubpath()

    context.setFillColor(color)
    context.addPath(sails)
    context.addPath(hull)
    context.fillPath()
}

func drawStatus(in context: CGContext, mark: MenuMark) {
    context.setFillColor(gray(0))
    context.setStrokeColor(gray(0))
    switch mark {
    case .plain:
        break
    case .connected:
        context.fillEllipse(in: CGRect(x: 15.90, y: 1.48, width: 3.18, height: 3.18))
    case .connecting:
        context.setLineWidth(1)
        context.strokeEllipse(in: CGRect(x: 15.88, y: 1.46, width: 3.22, height: 3.22))
    case .warning:
        context.setLineWidth(1.35)
        context.setLineCap(.round)
        context.move(to: CGPoint(x: 17.49, y: 1.50))
        context.addLine(to: CGPoint(x: 17.49, y: 3.48))
        context.strokePath()
        context.fillEllipse(in: CGRect(x: 16.81, y: 4.69, width: 1.36, height: 1.36))
    }
}

func writeMenuIcon(_ mark: MenuMark, in directory: URL) throws {
    let file = directory.appendingPathComponent(mark.rawValue).appendingPathExtension("pdf")
    var page = CGRect(x: 0, y: 0, width: 20, height: 18)
    guard let context = CGContext(file as CFURL, mediaBox: &page, nil) else {
        throw RenderError.pdfContext(file)
    }
    context.beginPDFPage(nil)
    context.translateBy(x: 0, y: page.height)
    context.scaleBy(x: 1, y: -1)
    drawBoat(in: context, color: gray(0))
    drawStatus(in: context, mark: mark)
    context.endPDFPage()
    context.closePDF()
}

func renderAppIcon(size: Int) throws -> CGImage {
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    guard let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: colorSpace,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        throw RenderError.bitmapContext
    }
    let scale = CGFloat(size) / 1024
    context.translateBy(x: 0, y: CGFloat(size))
    context.scaleBy(x: scale, y: -scale)
    let tile = CGRect(x: 96, y: 90, width: 832, height: 832)
    let outline = CGPath(roundedRect: tile, cornerWidth: 182, cornerHeight: 182, transform: nil)

    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -19 * scale), blur: 40 * scale, color: gray(0, alpha: 0.35))
    context.setFillColor(gray(0.12))
    context.addPath(outline)
    context.fillPath()
    context.restoreGState()

    context.saveGState()
    context.addPath(outline)
    context.clip()
    if let shade = CGGradient(colorsSpace: colorSpace, colors: [gray(0.22), gray(0.105)] as CFArray, locations: [0, 1]) {
        context.drawLinearGradient(shade, start: CGPoint(x: 512, y: tile.minY),
                                   end: CGPoint(x: 512, y: tile.maxY), options: [])
    }
    context.addPath(outline)
    context.setStrokeColor(gray(1, alpha: 0.17))
    context.setLineWidth(4)
    context.strokePath()
    context.restoreGState()

    context.translateBy(x: 205, y: 210)
    context.scaleBy(x: 30.7, y: 30.7)
    drawBoat(in: context, color: gray(0.97))
    guard let image = context.makeImage() else { throw RenderError.bitmapContext }
    return image
}

func writeAppIconset(in directory: URL) throws {
    let iconset = directory.appendingPathComponent("AppIcon.iconset", isDirectory: true)
    try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
    for side in [16, 32, 128, 256, 512] {
        for scale in [1, 2] {
            let suffix = scale == 2 ? "@2x" : ""
            let file = iconset.appendingPathComponent("icon_\(side)x\(side)\(suffix).png")
            let image = try renderAppIcon(size: side * scale)
            guard let writer = CGImageDestinationCreateWithURL(file as CFURL, UTType.png.identifier as CFString, 1, nil) else {
                throw RenderError.pngDestination(file)
            }
            CGImageDestinationAddImage(writer, image, nil)
            guard CGImageDestinationFinalize(writer) else { throw RenderError.pngDestination(file) }
        }
    }
}

let arguments = CommandLine.arguments
if arguments.count != 2 {
    FileHandle.standardError.write(Data("用法：swift macos/Scripts/render-icons.swift <输出目录>\n".utf8))
    exit(2)
}
let directory = URL(fileURLWithPath: arguments[1], isDirectory: true)
try writeAppIconset(in: directory)
for mark in MenuMark.allCases {
    try writeMenuIcon(mark, in: directory)
}
