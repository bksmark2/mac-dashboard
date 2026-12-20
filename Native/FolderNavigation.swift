import Foundation

struct FolderHistory {
    enum Direction { case back, forward }
    private(set) var current = ""
    private(set) var previous: [String] = []
    private(set) var next: [String] = []

    mutating func visit(_ path: String) {
        guard path != current else { return }
        previous.append(current)
        if previous.count > 150 { previous.removeFirst() }
        current = path
        next.removeAll()
    }
    mutating func move(_ direction: Direction) -> String? {
        switch direction {
        case .back:
            guard let target = previous.popLast() else { return nil }
            next.append(current)
            current = target
        case .forward:
            guard let target = next.popLast() else { return nil }
            previous.append(current)
            current = target
        }
        return current
    }
}

struct FolderSwipe {
    private var horizontal: Double = 0
    private var vertical: Double = 0
    private var active = false

    mutating func begin() { horizontal = 0; vertical = 0; active = true }
    mutating func accumulate(x: Double, y: Double) {
        guard active else { return }
        horizontal += x
        vertical += abs(y)
    }
    mutating func cancel() { active = false }
    mutating func finish() -> FolderHistory.Direction? {
        guard active else { return nil }
        active = false
        guard abs(horizontal) >= 55, abs(horizontal) > vertical * 1.65 else { return nil }
        return horizontal > 0 ? .back : .forward
    }
}

enum RingHit {
    static func angle(dx: Double, dy: Double, radius: Double) -> Double? {
        let distance = hypot(dx,dy)
        guard distance >= radius*0.68, distance <= radius else { return nil }
        let degrees = atan2(dy,dx) * 180 / .pi
        return degrees < -90 ? degrees + 360 : degrees
    }
}

enum DockLift {
    static func amount(index:Int,hovered:Int?) -> Double {
        guard let hovered else { return 0 }
        switch abs(index-hovered) {
        case 0: return 1
        case 1: return 0.34
        default: return 0
        }
    }
}
