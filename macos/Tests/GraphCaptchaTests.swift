import CoreGraphics
import XCTest

@testable import EZ4Connect

final class GraphCaptchaGeometryTests: XCTestCase {
    func testScaledClickMapsToOriginalPixelCoordinates() {
        let pixelSize = CGSize(width: 120, height: 40)
        let imageRect = GraphCaptchaGeometry.imageRect(
            pixelSize: pixelSize,
            in: CGSize(width: 240, height: 160)
        )

        XCTAssertEqual(imageRect.minX, 0, accuracy: 0.001)
        XCTAssertEqual(imageRect.minY, 40, accuracy: 0.001)
        XCTAssertEqual(imageRect.width, 240, accuracy: 0.001)
        XCTAssertEqual(imageRect.height, 80, accuracy: 0.001)
        XCTAssertEqual(
            GraphCaptchaGeometry.imagePoint(
                for: CGPoint(x: 120, y: 80),
                imageRect: imageRect,
                pixelSize: pixelSize
            ),
            CaptchaPoint(x: 60, y: 20)
        )
    }

    func testClicksInLetterboxAreIgnored() {
        let pixelSize = CGSize(width: 120, height: 40)
        let imageRect = GraphCaptchaGeometry.imageRect(
            pixelSize: pixelSize,
            in: CGSize(width: 240, height: 160)
        )

        XCTAssertNil(
            GraphCaptchaGeometry.imagePoint(
                for: CGPoint(x: 120, y: 20),
                imageRect: imageRect,
                pixelSize: pixelSize
            )
        )
        XCTAssertNil(
            GraphCaptchaGeometry.imagePoint(
                for: CGPoint(x: 120, y: 140),
                imageRect: imageRect,
                pixelSize: pixelSize
            )
        )
    }

    func testRetinaPixelSizeIsMappedExactlyOnce() {
        // 同一显示区域内的 1x 与 2x 图片：显示矩形按原图像素等比铺开，
        // 点击只按比例换算一次，不再乘屏幕 backing scale。
        let standardPixels = CGSize(width: 120, height: 40)
        let standardRect = GraphCaptchaGeometry.imageRect(
            pixelSize: standardPixels,
            in: CGSize(width: 240, height: 160)
        )
        XCTAssertEqual(
            GraphCaptchaGeometry.imagePoint(
                for: CGPoint(x: 120, y: 80),
                imageRect: standardRect,
                pixelSize: standardPixels
            ),
            CaptchaPoint(x: 60, y: 20)
        )

        let retinaPixels = CGSize(width: 240, height: 80)
        let retinaRect = GraphCaptchaGeometry.imageRect(
            pixelSize: retinaPixels,
            in: CGSize(width: 240, height: 160)
        )
        XCTAssertEqual(
            GraphCaptchaGeometry.imagePoint(
                for: CGPoint(x: 120, y: 80),
                imageRect: retinaRect,
                pixelSize: retinaPixels
            ),
            CaptchaPoint(x: 120, y: 40)
        )
    }

    func testMarkerPositionRoundTripsToOriginalPixel() {
        let pixelSize = CGSize(width: 120, height: 40)
        let imageRect = GraphCaptchaGeometry.imageRect(
            pixelSize: pixelSize,
            in: CGSize(width: 240, height: 160)
        )
        let point = CaptchaPoint(x: 45, y: 12)
        let displayPoint = GraphCaptchaGeometry.displayPoint(
            for: point, imageRect: imageRect, pixelSize: pixelSize
        )

        XCTAssertEqual(
            GraphCaptchaGeometry.imagePoint(
                for: displayPoint, imageRect: imageRect, pixelSize: pixelSize
            ),
            point
        )
    }
}
