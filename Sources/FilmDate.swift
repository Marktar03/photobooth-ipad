import UIKit

/// Data a segmenti come quella impressa dalle macchine a rullino: giorno, mese, 'anno.
enum FilmDate {
    static let digitHeight: CGFloat = 35
    private static let digitWidth: CGFloat = 18
    private static let thickness: CGFloat = 5
    private static let digitGap: CGFloat = 4
    private static let groupGap: CGFloat = 13

    /// Segmenti accesi per ogni cifra: alto, alto-destra, basso-destra, basso, basso-sinistra, alto-sinistra, centro.
    private static let segments: [[Int]] = [
        [0, 1, 2, 3, 4, 5], [1, 2], [0, 1, 6, 4, 3], [0, 1, 6, 2, 3], [5, 6, 1, 2],
        [0, 5, 6, 2, 3], [0, 5, 4, 3, 2, 6], [0, 1, 2], [0, 1, 2, 3, 4, 5, 6], [0, 1, 2, 3, 5, 6]
    ]

    static func text(for date: Date) -> String {
        let parts = Calendar(identifier: .gregorian).dateComponents([.day, .month, .year], from: date)
        return String(format: "%02d %02d '%02d", parts.day ?? 0, parts.month ?? 0, (parts.year ?? 0) % 100)
    }

    static func time(for date: Date) -> String {
        let parts = Calendar(identifier: .gregorian).dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
    }

    private static func width(of text: String) -> CGFloat {
        text.enumerated().reduce(0) { $0 + advance($1.element, isLast: $1.offset == text.count - 1) }
    }

    /// Data allineata a destra, con la base in `bottom`.
    static func draw(_ date: Date, right: CGFloat, bottom: CGFloat, color: UIColor, in context: CGContext) {
        let string = text(for: date)
        draw(string, left: right - width(of: string), bottom: bottom, color: color, in: context)
    }

    /// Ora allineata a sinistra.
    static func drawTime(_ date: Date, left: CGFloat, bottom: CGFloat, color: UIColor, in context: CGContext) {
        draw(time(for: date), left: left, bottom: bottom, color: color, in: context)
    }

    private static func draw(_ string: String, left: CGFloat, bottom: CGFloat, color: UIColor, in context: CGContext) {
        let text = Array(string)
        var x = left
        let top = bottom - digitHeight
        color.setFill()
        for (index, character) in text.enumerated() {
            if let digit = character.wholeNumberValue {
                for segment in segments[digit] { fill(segment, x: x, top: top, in: context) }
            } else if character == "'" {
                context.fill(CGRect(x: x, y: top, width: thickness, height: 11))
            } else if character == ":" {
                context.fill(CGRect(x: x, y: top + 10, width: thickness, height: thickness))
                context.fill(CGRect(x: x, y: top + 21, width: thickness, height: thickness))
            }
            x += advance(character, isLast: index == text.count - 1)
        }
    }

    private static func advance(_ character: Character, isLast: Bool) -> CGFloat {
        switch character {
        case " ": return groupGap - digitGap
        case "'", ":": return thickness + digitGap
        default: return digitWidth + (isLast ? 0 : digitGap)
        }
    }

    private static func fill(_ segment: Int, x: CGFloat, top: CGFloat, in context: CGContext) {
        let half = thickness / 2
        let middle = digitHeight / 2
        let left = x + half, right = x + digitWidth - half
        let high = top + half, center = top + middle, low = top + digitHeight - half
        let start: CGPoint, end: CGPoint
        switch segment {
        case 0: (start, end) = (CGPoint(x: left, y: high), CGPoint(x: right, y: high))
        case 1: (start, end) = (CGPoint(x: right, y: high), CGPoint(x: right, y: center))
        case 2: (start, end) = (CGPoint(x: right, y: center), CGPoint(x: right, y: low))
        case 3: (start, end) = (CGPoint(x: left, y: low), CGPoint(x: right, y: low))
        case 4: (start, end) = (CGPoint(x: left, y: center), CGPoint(x: left, y: low))
        case 5: (start, end) = (CGPoint(x: left, y: high), CGPoint(x: left, y: center))
        default: (start, end) = (CGPoint(x: left, y: center), CGPoint(x: right, y: center))
        }
        // Punte smussate e un piccolo stacco fra i segmenti, come nei display.
        let gap: CGFloat = 0.9
        let points: [CGPoint]
        if start.y == end.y {
            points = [CGPoint(x: start.x + gap, y: start.y), CGPoint(x: start.x + gap + half, y: start.y - half),
                      CGPoint(x: end.x - gap - half, y: end.y - half), CGPoint(x: end.x - gap, y: end.y),
                      CGPoint(x: end.x - gap - half, y: end.y + half), CGPoint(x: start.x + gap + half, y: start.y + half)]
        } else {
            points = [CGPoint(x: start.x, y: start.y + gap), CGPoint(x: start.x + half, y: start.y + gap + half),
                      CGPoint(x: end.x + half, y: end.y - gap - half), CGPoint(x: end.x, y: end.y - gap),
                      CGPoint(x: end.x - half, y: end.y - gap - half), CGPoint(x: start.x - half, y: start.y + gap + half)]
        }
        context.addLines(between: points)
        context.closePath()
        context.fillPath()
    }
}
