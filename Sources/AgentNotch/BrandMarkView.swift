import AgentNotchCore
import SwiftUI

/// Draws a provider's mark from normalised path data in a 0...1 box. The source
/// SVGs were converted offline into absolute `M`/`L`/`C`/`Z` only, so this reader
/// stays small and no arc-to-bezier maths ships in the app.
enum BrandPath {
    static func path(_ data: String, in rect: CGRect) -> Path {
        var path = Path()
        var command: Character = "M"
        var numbers: [CGFloat] = []
        var token = ""

        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * rect.width, y: rect.minY + y * rect.height)
        }

        func endNumber() {
            guard !token.isEmpty else { return }
            if let value = Double(token) { numbers.append(CGFloat(value)) }
            token = ""
        }

        func apply() {
            endNumber()
            switch command {
            case "M":
                if numbers.count >= 2 { path.move(to: point(numbers[0], numbers[1])) }
            case "L":
                var index = 0
                while index + 1 < numbers.count {
                    path.addLine(to: point(numbers[index], numbers[index + 1]))
                    index += 2
                }
            case "C":
                var index = 0
                while index + 5 < numbers.count {
                    path.addCurve(
                        to: point(numbers[index + 4], numbers[index + 5]),
                        control1: point(numbers[index], numbers[index + 1]),
                        control2: point(numbers[index + 2], numbers[index + 3])
                    )
                    index += 6
                }
            case "Z":
                path.closeSubpath()
            default:
                break
            }
            numbers.removeAll(keepingCapacity: true)
        }

        for character in data {
            if character.isLetter {
                apply()
                command = character
            } else if character == " " || character == "," {
                endNumber()
            } else {
                token.append(character)
            }
        }
        apply()
        return path
    }
}

/// A provider mark. Monochrome by design: the surrounding ring supplies the tint.
struct AgentBrandMark: View {
    let glyph: String
    let name: String
    var size: CGFloat = 18
    var color: Color = .white

    var body: some View {
        BrandGlyph(data: glyph)
            .fill(color)
            .frame(width: size, height: size)
            .accessibilityLabel(name)
    }
}

struct BrandGlyph: Shape {
    let data: String

    func path(in rect: CGRect) -> Path {
        BrandPath.path(data, in: rect)
    }
}
