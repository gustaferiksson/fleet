#if os(iOS)
import UIKit

nonisolated struct ScreenCursor: Equatable {
    let image: UIImage
    let hotspot: CGPoint

    static let arrow = ScreenCursor(
        image: UIGraphicsImageRenderer(size: CGSize(width: 15, height: 22)).image { _ in
            let outline = UIBezierPath()
            outline.move(to: CGPoint(x: 1.5, y: 1.5))
            [(1.5, 17), (5.2, 13.6), (7.9, 20), (10.6, 18.9), (8, 12.7), (13, 12.7)].forEach { outline.addLine(to: CGPoint(x: $0.0, y: $0.1)) }
            outline.close()
            outline.lineJoinStyle = .round
            outline.lineWidth = 2
            UIColor.white.setStroke()
            outline.stroke()
            UIColor.black.setFill()
            outline.fill()
        },
        hotspot: CGPoint(x: 1.5, y: 1.5)
    )
}
#endif
