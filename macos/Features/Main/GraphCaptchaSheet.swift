import ImageIO
import SwiftUI

/// 图形验证码的显示与点击映射。
///
/// 图片始终按原图宽高比居中缩放；点击位置按显示矩形与解码后像素尺寸的比例
/// 换算，因此窗口缩放和 Retina backing scale 都不会改变提交的像素坐标。
enum GraphCaptchaGeometry {
    static func imageRect(pixelSize: CGSize, in containerSize: CGSize) -> CGRect {
        guard pixelSize.width > 0, pixelSize.height > 0,
              containerSize.width > 0, containerSize.height > 0,
              pixelSize.width.isFinite, pixelSize.height.isFinite,
              containerSize.width.isFinite, containerSize.height.isFinite else {
            return .zero
        }
        let scale = min(
            containerSize.width / pixelSize.width,
            containerSize.height / pixelSize.height
        )
        let size = CGSize(
            width: pixelSize.width * scale,
            height: pixelSize.height * scale
        )
        return CGRect(
            x: (containerSize.width - size.width) / 2,
            y: (containerSize.height - size.height) / 2,
            width: size.width,
            height: size.height
        )
    }

    /// 只接受图片显示矩形内的点击，换算为解码后的原图像素坐标。
    static func imagePoint(
        for location: CGPoint,
        imageRect: CGRect,
        pixelSize: CGSize
    ) -> CaptchaPoint? {
        guard pixelSize.width >= 1, pixelSize.height >= 1,
              imageRect.width > 0, imageRect.height > 0,
              location.x >= imageRect.minX, location.x < imageRect.maxX,
              location.y >= imageRect.minY, location.y < imageRect.maxY else {
            return nil
        }
        let pixelX = (location.x - imageRect.minX) * pixelSize.width / imageRect.width
        let pixelY = (location.y - imageRect.minY) * pixelSize.height / imageRect.height
        let maximumX = max(0, Int(pixelSize.width.rounded(.down)) - 1)
        let maximumY = max(0, Int(pixelSize.height.rounded(.down)) - 1)
        return CaptchaPoint(
            x: min(max(Int(pixelX.rounded(.down)), 0), maximumX),
            y: min(max(Int(pixelY.rounded(.down)), 0), maximumY)
        )
    }

    /// 原图像素点对应的显示位置，用于绘制有序序号标记。
    static func displayPoint(
        for point: CaptchaPoint,
        imageRect: CGRect,
        pixelSize: CGSize
    ) -> CGPoint {
        guard pixelSize.width > 0, pixelSize.height > 0 else { return .zero }
        return CGPoint(
            x: imageRect.minX + CGFloat(point.x) * imageRect.width / pixelSize.width,
            y: imageRect.minY + CGFloat(point.y) * imageRect.height / pixelSize.height
        )
    }
}

/// 与 `ConnectionSession.submitCaptcha` 的 stdin 契约保持一致：
/// 最多 64 个原图像素点，单次输入连同换行不超过核心输入上限。
enum GraphCaptchaWireFormat {
    static let maximumPointCount = 64
    static let maximumPixelDimension = 10_000

    static func payload(points: [CaptchaPoint], width: Int, height: Int) -> String {
        let coordinates = points.map { "[\($0.x),\($0.y)]" }.joined(separator: ",")
        return "{\"coordinates\":[\(coordinates)],\"height\":\(height),\"width\":\(width)}"
    }

    static func wireByteCount(points: [CaptchaPoint], width: Int, height: Int) -> Int {
        payload(points: points, width: width, height: height).utf8.count + 1
    }

    static func canAppend(
        _ point: CaptchaPoint,
        to points: [CaptchaPoint],
        width: Int,
        height: Int,
        maximumBytes: Int
    ) -> Bool {
        guard scenarioIsValid(points: points, width: width, height: height),
              points.count < maximumPointCount,
              pointIsInBounds(point, width: width, height: height) else {
            return false
        }
        return wireByteCount(
            points: points + [point], width: width, height: height
        ) <= maximumBytes
    }

    static func canSubmit(
        points: [CaptchaPoint],
        width: Int,
        height: Int,
        maximumBytes: Int
    ) -> Bool {
        guard scenarioIsValid(points: points, width: width, height: height),
              (1...maximumPointCount).contains(points.count) else {
            return false
        }
        return wireByteCount(
            points: points, width: width, height: height
        ) <= maximumBytes
    }

    private static func scenarioIsValid(
        points: [CaptchaPoint], width: Int, height: Int
    ) -> Bool {
        guard (1...maximumPixelDimension).contains(width),
              (1...maximumPixelDimension).contains(height) else {
            return false
        }
        return points.allSatisfy { pointIsInBounds($0, width: width, height: height) }
    }

    private static func pointIsInBounds(
        _ point: CaptchaPoint, width: Int, height: Int
    ) -> Bool {
        point.x >= 0 && point.y >= 0 && point.x <= width && point.y <= height
    }
}

@MainActor
struct GraphCaptchaSheet: View {
    let prompt: AuthenticationPrompt
    let captcha: GraphCaptcha
    let onSubmitText: (String) -> Void
    let onSubmitPoints: ([CaptchaPoint], Int, Int) -> Void
    let onCancel: () -> Void

    @State private var decodedImage: DecodedCaptchaImage?
    @State private var text = ""
    @State private var points: [CaptchaPoint] = []
    @State private var pointLimitMessage: String?
    @FocusState private var textFocused: Bool

    init(
        prompt: AuthenticationPrompt,
        captcha: GraphCaptcha,
        onSubmitText: @escaping (String) -> Void,
        onSubmitPoints: @escaping ([CaptchaPoint], Int, Int) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.prompt = prompt
        self.captcha = captcha
        self.onSubmitText = onSubmitText
        self.onSubmitPoints = onSubmitPoints
        self.onCancel = onCancel
        _decodedImage = State(initialValue: Self.decode(captcha.imageData))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header

            if let decodedImage {
                canvas(decodedImage)
                if captcha.isText {
                    textEntry
                } else {
                    pointEntry
                }
            } else {
                invalidImageNotice
            }

            footer
        }
        .padding(20)
        .frame(width: 440)
        .onAppear {
            if captcha.isText { textFocused = true }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "lock.shield")
                .foregroundStyle(Color(nsColor: .systemBlue))
            Text(prompt.title.isEmpty ? "图形验证码" : prompt.title)
                .font(.headline)
            Spacer()
            Text(captcha.isText ? "输入图片中的字符" : "按顺序点选图片中的字符")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private func canvas(_ image: DecodedCaptchaImage) -> some View {
        GeometryReader { proxy in
            let imageRect = GraphCaptchaGeometry.imageRect(
                pixelSize: image.pixelSize, in: proxy.size
            )
            ZStack(alignment: .topLeading) {
                Color.clear
                Image(decorative: image.cgImage, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: imageRect.width, height: imageRect.height)
                    .position(x: imageRect.midX, y: imageRect.midY)
                if !captcha.isText {
                    ForEach(Array(points.enumerated()), id: \.offset) { index, point in
                        marker(
                            number: index + 1,
                            point: point,
                            imageRect: imageRect,
                            pixelSize: image.pixelSize
                        )
                    }
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .contentShape(Rectangle())
            .onTapGesture(coordinateSpace: .local) { location in
                guard !captcha.isText else { return }
                addPoint(
                    at: location, imageRect: imageRect, pixelSize: image.pixelSize
                )
            }
        }
        .frame(height: 180)
        .background(
            Color(nsColor: .controlBackgroundColor),
            in: RoundedRectangle(cornerRadius: 8)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color(nsColor: .separatorColor))
        )
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityLabel("图形验证码图片")
    }

    private func marker(
        number: Int,
        point: CaptchaPoint,
        imageRect: CGRect,
        pixelSize: CGSize
    ) -> some View {
        let position = GraphCaptchaGeometry.displayPoint(
            for: point, imageRect: imageRect, pixelSize: pixelSize
        )
        return ZStack {
            Circle()
                .fill(Color.white)
            Circle()
                .strokeBorder(Color.black, lineWidth: 2)
            Text("\(number)")
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(Color.black)
        }
        .frame(width: 20, height: 20)
        .position(position)
        .accessibilityHidden(true)
    }

    private var textEntry: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("请输入图片中的字符验证码：")
            TextField("验证码", text: $text)
                .textFieldStyle(.roundedBorder)
                .focused($textFocused)
                .onSubmit(submit)
            if !trimmedText.isEmpty && !textIsSubmittable {
                Text("验证码需为不超过 \(CoreProcessRunner.maximumInputBytes - 1) 字节的单行文本，且不能以 $ 开头。")
                    .font(.footnote)
                    .foregroundStyle(Color(nsColor: .systemRed))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var pointEntry: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("请按顺序点击图片中的字符。")
            HStack(spacing: 8) {
                Text("已选择 \(points.count) 个点")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Spacer()
                if let pointLimitMessage {
                    Text(pointLimitMessage)
                        .font(.footnote)
                        .foregroundStyle(Color(nsColor: .systemOrange))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var invalidImageNotice: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Color(nsColor: .systemOrange))
            VStack(alignment: .leading, spacing: 4) {
                Text("验证码图片加载失败，无法提交。")
                Text("请点击“取消”结束本次验证，然后重新连接以获取新的验证码图片。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(
            Color(nsColor: .controlBackgroundColor),
            in: RoundedRectangle(cornerRadius: 8)
        )
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if decodedImage != nil && !captcha.isText {
                Button("重置", action: resetPoints)
                    .disabled(points.isEmpty)
            }
            Spacer()
            Button("取消", role: .cancel, action: onCancel)
                .keyboardShortcut(.cancelAction)
            if decodedImage != nil {
                Button("提交", action: submit)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSubmit)
            }
        }
    }

    private var trimmedText: String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var textIsSubmittable: Bool {
        let answer = trimmedText
        guard !answer.isEmpty else { return false }
        guard !answer.hasPrefix("$") else { return false }
        guard !answer.utf8.contains(where: { $0 == 0 || $0 == 10 || $0 == 13 }) else {
            return false
        }
        return answer.utf8.count + 1 <= CoreProcessRunner.maximumInputBytes
    }

    private var canSubmit: Bool {
        guard let decodedImage else { return false }
        if captcha.isText { return textIsSubmittable }
        return GraphCaptchaWireFormat.canSubmit(
            points: points,
            width: Int(decodedImage.pixelSize.width),
            height: Int(decodedImage.pixelSize.height),
            maximumBytes: CoreProcessRunner.maximumInputBytes
        )
    }

    private func submit() {
        guard let decodedImage else { return }
        if captcha.isText {
            guard textIsSubmittable else { return }
            onSubmitText(trimmedText)
            return
        }
        let width = Int(decodedImage.pixelSize.width)
        let height = Int(decodedImage.pixelSize.height)
        guard GraphCaptchaWireFormat.canSubmit(
            points: points,
            width: width,
            height: height,
            maximumBytes: CoreProcessRunner.maximumInputBytes
        ) else {
            return
        }
        onSubmitPoints(points, width, height)
    }

    private func addPoint(
        at location: CGPoint,
        imageRect: CGRect,
        pixelSize: CGSize
    ) {
        guard let point = GraphCaptchaGeometry.imagePoint(
            for: location, imageRect: imageRect, pixelSize: pixelSize
        ) else {
            return
        }
        let width = Int(pixelSize.width)
        let height = Int(pixelSize.height)
        guard GraphCaptchaWireFormat.canAppend(
            point,
            to: points,
            width: width,
            height: height,
            maximumBytes: CoreProcessRunner.maximumInputBytes
        ) else {
            pointLimitMessage = "已达到点选数量或提交长度上限，请重置后重试。"
            return
        }
        points.append(point)
        pointLimitMessage = nil
    }

    private func resetPoints() {
        guard !points.isEmpty else { return }
        points.removeAll()
        pointLimitMessage = nil
    }

    private static func decode(_ data: Data) -> DecodedCaptchaImage? {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }
        let width = image.width
        let height = image.height
        guard (1...GraphCaptchaWireFormat.maximumPixelDimension).contains(width),
              (1...GraphCaptchaWireFormat.maximumPixelDimension).contains(height) else {
            return nil
        }
        return DecodedCaptchaImage(
            cgImage: image,
            pixelSize: CGSize(width: width, height: height)
        )
    }
}

private struct DecodedCaptchaImage {
    let cgImage: CGImage
    let pixelSize: CGSize
}
