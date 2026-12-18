import SwiftUI

/// The "working" visual for the 3D output pane: a smoothly rotating point cloud
/// (points orbiting a forming shape) over a progress bar that is determinate when
/// we have a real fraction (denoise steps) and indeterminate during the other
/// long stages. No step-count text here — that lives in the sidebar.
/// A glowing point sphere rotating in 3D, drawn with Canvas + TimelineView.
struct PointCloud: View {
    private let points: [(x: Double, y: Double, z: Double)]
    @State private var motion = OrbMotion()
    @State private var pointer: CGPoint?
    @State private var lastDragX: CGFloat?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(count: Int = 140) {
        var pts: [(Double, Double, Double)] = []
        let golden = Double.pi * (3.0 - (5.0).squareRoot())   // golden angle
        let denom = Double(max(count - 1, 1))
        for i in 0..<count {
            let y = 1.0 - (Double(i) / denom) * 2.0            // 1 … -1
            let r = max(0, 1.0 - y * y).squareRoot()
            let theta = golden * Double(i)
            pts.append((cos(theta) * r, y, sin(theta) * r))
        }
        points = pts
    }

    var body: some View {
        TimelineView(.animation) { timeline in
            Canvas { context, size in
                let t = timeline.date.timeIntervalSinceReferenceDate
                let centerX = size.width / 2
                let centerY = size.height / 2
                let m = motion.step(at: t, pointer: reduceMotion ? nil : pointer, size: size)

                let yaw = m.yaw
                let tilt = 0.42 + m.tiltX
                let cy = cos(yaw), sy = sin(yaw)
                let cx = cos(tilt), sx = sin(tilt)
                let breathe = 1.0 + 0.05 * sin(t * 1.6)
                let radius = min(size.width, size.height) * 0.40 * breathe * (1 + 0.07 * m.hover)
                let focal = 3.2

                var projected: [(p: CGPoint, depth: Double, scale: Double)] = []
                projected.reserveCapacity(points.count)
                for pt in points {
                    // Lean toward the pointer: a small roll around Z from its horizontal offset.
                    let x0 = pt.x * cos(m.tiltY) - pt.y * sin(m.tiltY)
                    let y0 = pt.x * sin(m.tiltY) + pt.y * cos(m.tiltY)
                    let x1 = x0 * cy + pt.z * sy              // rotate around Y
                    let z1 = -x0 * sy + pt.z * cy
                    let y2 = y0 * cx - z1 * sx                // rotate around X
                    let z2 = y0 * sx + z1 * cx
                    let persp = focal / (focal - z2)
                    var p = CGPoint(x: centerX + x1 * radius * persp, y: centerY - y2 * radius * persp)
                    // Points near the pointer are pushed aside, more for the near side.
                    if let ptr = m.pointer, m.hover > 0.01 {
                        let dx = p.x - ptr.x, dy = p.y - ptr.y
                        let d = max((dx * dx + dy * dy).squareRoot(), 0.001)
                        let reach = radius * 0.55
                        if d < reach {
                            let push = (1 - d / reach) * (1 - d / reach) * radius * 0.22 * m.hover
                                * (0.5 + (z2 + 1) / 4)
                            p.x += dx / d * push
                            p.y += dy / d * push
                        }
                    }
                    projected.append((p, z2, persp))
                }
                projected.sort { $0.depth < $1.depth }       // far first

                for item in projected {
                    let near = (item.depth + 1) / 2           // 0 far … 1 near
                    let dot = (0.7 + near * 1.7) * item.scale * (1 + 0.15 * m.hover)
                    let opacity = min(1, (0.16 + near * 0.64) * (1 + 0.25 * m.hover))
                    let rect = CGRect(x: item.p.x - dot, y: item.p.y - dot,
                                      width: dot * 2, height: dot * 2)
                    context.fill(Path(ellipseIn: rect),
                                 with: .color(Color.accentColor.opacity(opacity)))
                }
            }
        }
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            switch phase {
            case .active(let location): pointer = location
            case .ended: pointer = nil
            }
        }
        // Drag sideways to spin it; it keeps the momentum and eases back to its idle speed.
        .gesture(
            DragGesture(minimumDistance: 1)
                .onChanged { g in
                    pointer = g.location
                    if let last = lastDragX { motion.fling(Double(g.location.x - last)) }
                    lastDragX = g.location.x
                }
                .onEnded { _ in lastDragX = nil }
        )
        .accessibilityHidden(true)
    }
}

/// Per-frame smoothing for PointCloud's interactions. A plain class (not observed): the
/// Canvas advances it every frame, so mutating it doesn't trigger extra renders.
final class OrbMotion {
    struct Frame {
        var yaw: Double, tiltX: Double, tiltY: Double, hover: Double
        var pointer: CGPoint?
    }

    private var last: TimeInterval?
    private var yaw = 0.0
    private var spin = 0.0              // extra yaw speed from drags, rad/s
    private var tiltX = 0.0, tiltY = 0.0, hover = 0.0
    private var smoothPointer: CGPoint?
    private static let idleSpeed = 0.5  // rad/s

    func fling(_ dx: Double) { spin = max(-14, min(14, spin + dx * 0.12)) }

    func step(at t: TimeInterval, pointer: CGPoint?, size: CGSize) -> Frame {
        let dt = min(max(t - (last ?? t), 0), 1.0 / 20)
        last = t
        func ease(_ v: inout Double, to target: Double, rate: Double) {
            v += (target - v) * (1 - exp(-rate * dt))
        }
        var targetX = 0.0, targetY = 0.0
        if let p = pointer, size.width > 0, size.height > 0 {
            let nx = Double(p.x / size.width - 0.5) * 2    // -1 … 1
            let ny = Double(p.y / size.height - 0.5) * 2
            targetX = -ny * 0.45
            targetY = -nx * 0.30
            if let s = smoothPointer {
                let k = CGFloat(1 - exp(-18 * dt))
                smoothPointer = CGPoint(x: s.x + (p.x - s.x) * k, y: s.y + (p.y - s.y) * k)
            } else {
                smoothPointer = p
            }
        }
        ease(&tiltX, to: targetX, rate: 6)
        ease(&tiltY, to: targetY, rate: 6)
        ease(&hover, to: pointer == nil ? 0 : 1, rate: 8)
        if pointer == nil, hover < 0.02 { smoothPointer = nil }
        spin *= exp(-1.6 * dt)                             // momentum fades
        yaw += (Self.idleSpeed + spin) * dt
        return Frame(yaw: yaw, tiltX: tiltX, tiltY: tiltY, hover: hover, pointer: smoothPointer)
    }
}

/// Determinate when `fraction` is set, otherwise a smoothly sliding segment.
struct SmoothProgressBar: View {
    let fraction: Double?

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.10))

                if let f = fraction {
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(width: max(4, w * min(max(f, 0), 1)))
                        .animation(.easeOut(duration: 0.3), value: f)
                } else {
                    TimelineView(.animation) { timeline in
                        let period = 1.25
                        let t = timeline.date.timeIntervalSinceReferenceDate
                        let phase = t.truncatingRemainder(dividingBy: period) / period
                        let seg = w * 0.35
                        let xpos = -seg + (w + seg) * phase
                        Capsule()
                            .fill(Color.accentColor)
                            .frame(width: seg)
                            .offset(x: xpos)
                    }
                }
            }
            .clipShape(Capsule())
        }
    }
}
