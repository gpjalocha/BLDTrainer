import SwiftUI
import UIKit

/// The Connect tab's icon: a Wi-Fi fan whose emitter is a cube instead of the usual dot.
///
/// `tabItem` renders an `Image`, not an arbitrary SwiftUI view, and SF Symbols has no
/// wifi-with-a-cube glyph — so the shape is drawn once into a **template** `UIImage`
/// (template = the tab bar tints it selected/unselected exactly like a system symbol).
enum ConnectTabIcon {
    /// Lazily rasterized on first tab-bar layout, then reused.
    /// Sized so its visual mass matches the neighbouring SF Symbols — a wifi fan is wide and
    /// flat, so it needs more width than a ~25 pt square symbol to not look undersized.
    static let image: UIImage = render(size: CGSize(width: 30, height: 23.4))

    // Authored in a 100 × 78 design space; everything below is in those units.
    private static let designSize = CGSize(width: 100, height: 78)
    /// Common centre of the arcs — the point the signal radiates from (sits inside the cube).
    private static let apex = CGPoint(x: 50, y: 70)
    private static let arcRadii: [CGFloat] = [34, 47, 60]
    /// ±50° around straight up (270° in UIKit's flipped space, where angles grow clockwise).
    private static let arcStart = CGFloat.pi * 220 / 180
    private static let arcEnd = CGFloat.pi * 320 / 180
    private static let arcLineWidth: CGFloat = 8

    // Isometric cube: a hexagon outline plus the three interior edges meeting at its centre
    // (the near-top corner of the cube, viewed slightly from above).
    private static let cubeCenter = CGPoint(x: 50, y: 60)
    private static let cubeHalfWidth: CGFloat = 13
    private static let cubeHalfHeight: CGFloat = 14
    /// Vertical offset of the four side vertices from the centre — the isometric "squash".
    private static let cubeSideDrop: CGFloat = 7
    /// Thinner than the arcs on purpose: at tab-bar size a 6-unit stroke closes the cube's
    /// three faces into a solid blob.
    private static let cubeLineWidth: CGFloat = 5

    private static func render(size: CGSize) -> UIImage {
        let scale = min(size.width / designSize.width, size.height / designSize.height)
        let dx = (size.width - designSize.width * scale) / 2
        let dy = (size.height - designSize.height * scale) / 2

        let image = UIGraphicsImageRenderer(size: size).image { ctx in
            ctx.cgContext.translateBy(x: dx, y: dy)
            ctx.cgContext.scaleBy(x: scale, y: scale)
            UIColor.black.setStroke()

            for radius in arcRadii {
                let arc = UIBezierPath(arcCenter: apex,
                                       radius: radius,
                                       startAngle: arcStart,
                                       endAngle: arcEnd,
                                       clockwise: true)
                arc.lineWidth = arcLineWidth
                arc.lineCapStyle = .round
                arc.stroke()
            }

            cubePath().stroke()
        }
        return image.withRenderingMode(.alwaysTemplate)
    }

    private static func cubePath() -> UIBezierPath {
        let c = cubeCenter
        let top = CGPoint(x: c.x, y: c.y - cubeHalfHeight)
        let bottom = CGPoint(x: c.x, y: c.y + cubeHalfHeight)
        let upperLeft = CGPoint(x: c.x - cubeHalfWidth, y: c.y - cubeSideDrop)
        let upperRight = CGPoint(x: c.x + cubeHalfWidth, y: c.y - cubeSideDrop)
        let lowerLeft = CGPoint(x: c.x - cubeHalfWidth, y: c.y + cubeSideDrop)
        let lowerRight = CGPoint(x: c.x + cubeHalfWidth, y: c.y + cubeSideDrop)

        let path = UIBezierPath()
        path.move(to: top)
        for point in [upperRight, lowerRight, bottom, lowerLeft, upperLeft] {
            path.addLine(to: point)
        }
        path.close()

        // The three visible interior edges (top face / front-left face / front-right face).
        for end in [upperLeft, upperRight, bottom] {
            path.move(to: c)
            path.addLine(to: end)
        }

        path.lineWidth = cubeLineWidth
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        return path
    }
}

#Preview {
    TabView {
        Color.clear
            .tabItem {
                Label {
                    Text("Connect")
                } icon: {
                    Image(uiImage: ConnectTabIcon.image)
                }
            }
    }
    .tint(.orange)
}
