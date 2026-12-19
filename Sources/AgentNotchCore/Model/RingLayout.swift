/// Fractions of a turn clockwise from twelve o'clock. The smaller menu bar ring
/// needs more space between tracks for the round caps.
public enum RingLayout {
    case notch, menuBar

    public func arc(index: Int, count: Int, percentage: Double) -> (track: ClosedRange<Double>, fill: ClosedRange<Double>) {
        precondition((2...3).contains(count) && (0..<count).contains(index))
        let gap = self == .menuBar ? 0.045 : 0.03
        let span = 1 / Double(count)
        let start = Double(count - index - 1) * span + gap
        let end = Double(count - index) * span - gap
        let length = max(0, min(percentage, 100)) / 100 * (span - 2 * gap)
        // Only the left half runs backwards so the two halves still mirror each other.
        let fill = count == 2 && index == 0 ? (end - length)...end : start...(start + length)
        return (start...end, fill)
    }
}
