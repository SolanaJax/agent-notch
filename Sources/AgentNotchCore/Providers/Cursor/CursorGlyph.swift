import Foundation

/// A cube in outline: the hexagon a cube makes seen corner-on, and the three edges
/// that meet at its near corner. Built from geometry rather than converted from an
/// SVG. Cursor's own mark is a trademark of Anysphere and is not reproduced here;
/// this shape stands in for it on the ring and in Settings.
public enum CursorGlyph {
    public static let pathData: String = build()

    private static func build() -> String {
        typealias Point = (x: Double, y: Double)
        let centre = 0.5
        let outer = 0.47
        let inner = 0.36
        let halfBar = 0.05

        func vertex(_ degrees: Double, _ radius: Double) -> Point {
            let angle = degrees * .pi / 180
            return (centre + radius * cos(angle), centre - radius * sin(angle))
        }
        /// Every ring and bar is given the same turning direction, so the non-zero
        /// rule fills where they overlap and leaves a hole only where the inner ring,
        /// which turns the other way, cancels the outer one.
        func clockwise(_ points: [Point]) -> [Point] {
            var area = 0.0
            for index in points.indices {
                let next = points[(index + 1) % points.count]
                area += points[index].x * next.y - next.x * points[index].y
            }
            return area >= 0 ? points : points.reversed()
        }
        func polygon(_ points: [Point]) -> String {
            points.enumerated().map { index, point in
                (index == 0 ? "M" : "L") + String(format: "%.4f %.4f", point.x, point.y)
            }.joined(separator: " ") + " Z"
        }

        let angles: [Double] = [90, 30, -30, -90, -150, 150]
        var pieces = [
            polygon(clockwise(angles.map { vertex($0, outer) })),
            polygon(clockwise(angles.map { vertex($0, inner) }).reversed())
        ]
        // The three edges from the near corner: up to both shoulders, down to the foot.
        for degrees in [30.0, 150.0, 270.0] {
            let end = vertex(degrees, inner)
            let length = hypot(end.x - centre, end.y - centre)
            let normal: Point = (-(end.y - centre) / length * halfBar, (end.x - centre) / length * halfBar)
            let bar: [Point] = [
                (centre + normal.x, centre + normal.y),
                (end.x + normal.x, end.y + normal.y),
                (end.x - normal.x, end.y - normal.y),
                (centre - normal.x, centre - normal.y)
            ]
            pieces.append(polygon(clockwise(bar)))
        }
        return pieces.joined(separator: " ")
    }
}
