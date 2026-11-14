import SwiftUI

/// Isometric wireframe of the three visible cube faces, with glowing dots random-walking along the
/// grid lines and leaving fading trails behind them. Used both as the launch screen
/// (`LoadingScreenView`) and, at a smaller size, in place of `ProgressView` wherever the app makes
/// the user wait (`CubeLoadingView`).
///
/// Deliberately a live `Canvas` rather than a pre-rendered GIF/APNG or an embedded WebView: it
/// stays crisp at every device scale, costs no bundle size, and the whole thing is ~100 lines of
/// geometry + a random walk.
///
/// Ported 1:1 from the HTML/canvas mockup — the projection, edge graph, speed, trail length and
/// glow radii are the mockup's constants expressed in units of one cubie edge, so the animation
/// looks identical at any size.

// MARK: - Geometry

/// The vertex/edge graph of the three visible faces, in "unit space": one cubie edge = 1, the cube
/// centered on the origin, y growing downward (screen coordinates). Built once.
private struct CubeWireGeometry {
    /// Cubies per edge.
    static let n = 3
    /// Half-extents of the projected cube in unit space: (n·√3/2, n).
    static let halfExtent = CGSize(width: CGFloat(n) * (CGFloat(3).squareRoot() / 2),
                                   height: CGFloat(n))

    /// Which of the three visible faces an edge belongs to — drives the dot's color.
    enum Face: Int {
        case top, right, left

        /// On a dark backdrop — the mockup's palette.
        var rgb: (Double, Double, Double) {
            switch self {
            case .top:   return (1.0, 1.0, 1.0)      // white
            case .right: return (1.0, 0.55, 0.16)    // orange
            case .left:  return (0.24, 0.86, 0.43)   // green
            }
        }

        /// On a light backdrop. The in-app indicator draws straight onto the app's background
        /// rather than its own black panel, so in light mode the white face would vanish and the
        /// two bright faces would wash out — same hues, darkened to keep the contrast.
        var lightRGB: (Double, Double, Double) {
            switch self {
            case .top:   return (0.13, 0.13, 0.16)   // near-black stands in for white
            case .right: return (0.85, 0.38, 0.0)
            case .left:  return (0.06, 0.60, 0.26)
            }
        }
    }

    /// Lattice coordinate of each vertex, parallel to `points`.
    private let lattice: [SIMD3<Int>]
    /// Packed lattice key -> vertex index.
    private let lookup: [Int: Int]
    /// Projected position of each vertex, in unit space.
    let points: [CGPoint]
    /// Neighbour vertex indices.
    let adjacency: [[Int]]
    /// Every grid line, as a vertex-index pair.
    let edges: [(Int, Int)]

    static let shared = CubeWireGeometry()

    private init() {
        let n = Self.n
        var lookup: [Int: Int] = [:]          // packed lattice key -> vertex index
        var lattice: [SIMD3<Int>] = []
        var points: [CGPoint] = []
        var adjacency: [[Int]] = []
        var edges: [(Int, Int)] = []

        /// Isometric projection: x-y spreads horizontally, x+y falls, z rises.
        func project(_ x: Int, _ y: Int, _ z: Int) -> CGPoint {
            CGPoint(x: CGFloat(x - y) * (CGFloat(3).squareRoot() / 2),
                    y: CGFloat(x + y) * 0.5 - CGFloat(z))
        }
        func vertex(_ x: Int, _ y: Int, _ z: Int) -> Int {
            let key = Self.key(x, y, z)
            if let existing = lookup[key] { return existing }
            lookup[key] = points.count
            lattice.append(SIMD3(x, y, z))
            points.append(project(x, y, z))
            adjacency.append([])
            return points.count - 1
        }
        func connect(_ a: (Int, Int, Int), _ b: (Int, Int, Int)) {
            let i = vertex(a.0, a.1, a.2), j = vertex(b.0, b.1, b.2)
            guard !adjacency[i].contains(j) else { return }
            adjacency[i].append(j)
            adjacency[j].append(i)
            edges.append((i, j))
        }

        for a in 0...n {
            for b in 0...n {
                // Top face (z = n)
                if a < n { connect((a, b, n), (a + 1, b, n)) }
                if b < n { connect((a, b, n), (a, b + 1, n)) }
                // Right face (x = n): a = y, b = z
                if a < n { connect((n, a, b), (n, a + 1, b)) }
                if b < n { connect((n, a, b), (n, a, b + 1)) }
                // Left face (y = n): a = x, b = z
                if a < n { connect((a, n, b), (a + 1, n, b)) }
                if b < n { connect((a, n, b), (a, n, b + 1)) }
            }
        }

        self.lattice = lattice
        self.lookup = lookup
        self.points = points
        self.adjacency = adjacency
        self.edges = edges
    }

    private static func key(_ x: Int, _ y: Int, _ z: Int) -> Int { (x * 16 + y) * 16 + z }

    /// Vertex index of a lattice coordinate (which must lie on one of the three visible faces).
    func vertexIndex(_ x: Int, _ y: Int, _ z: Int) -> Int { lookup[Self.key(x, y, z)] ?? 0 }

    /// The face an edge lies on. An edge shared by two faces is attributed to the side face, so the
    /// silhouette reads as the cube's outline (same rule as the mockup).
    func face(from i: Int, to j: Int) -> Face {
        let a = lattice[i], b = lattice[j]
        if a.x == Self.n && b.x == Self.n { return .right }
        if a.y == Self.n && b.y == Self.n { return .left }
        return .top
    }

    /// A random neighbour of `vertex`, avoiding an immediate turn back to `excluding` unless that's
    /// the only way out.
    func nextVertex(from vertex: Int, excluding: Int?) -> Int {
        let options = adjacency[vertex].filter { $0 != excluding }
        return (options.isEmpty ? adjacency[vertex] : options).randomElement() ?? vertex
    }
}

// MARK: - Ring circuits

/// The three concentric hexagonal circuits of the in-app waiting indicator. At depth `d` the
/// circuit runs (d,d,n) → (n,d,n) → (n,d,d) → (n,n,d) → (d,n,d) → (d,n,n), so every segment lies
/// on a grid line of one of the three visible faces and the whole path reads as a hexagon.
///
/// Each of the 6 segments is exactly (n − d) cubie edges long, and the isometric projection maps
/// all three lattice axes to unit length — so dividing one shared pace (edges per frame) by
/// (n − d) makes the dots on all three circuits travel the same number of points per second, which
/// is what keeps them visually coherent as they orbit.
private struct CubeRingPath {
    /// The 6 corners, in unit space.
    let points: [CGPoint]
    /// Segments per 60 Hz frame — `pace` divided by this circuit's segment length.
    let speed: Double
    /// Glow / core radii, in the units the mockup authored them in (one cubie edge = 22 px).
    let glow: CGFloat
    let core: CGFloat

    /// Segment i spans corner i → i+1. Which face each lies on follows from the circuit's shape
    /// and is the same for every ring: the two z = n segments are on top, then the x = n pair, then
    /// the y = n pair.
    static let faces: [CubeWireGeometry.Face] = [.top, .right, .right, .left, .left, .top]

    /// Cubie edges covered per frame, shared by all three circuits.
    private static let pace = 0.12
    /// Trail samples kept per dot — one per 60 Hz frame, as in the mockup.
    static let trailSamples = 70

    static let all: [CubeRingPath] = {
        let n = CubeWireGeometry.n
        let geometry = CubeWireGeometry.shared
        let glows: [CGFloat] = [13, 10, 7]
        let cores: [CGFloat] = [2.5, 2, 1.5]
        return (0..<3).map { depth in
            let corners = [(depth, depth, n), (n, depth, n), (n, depth, depth),
                           (n, n, depth), (depth, n, depth), (depth, n, n)]
            return CubeRingPath(
                points: corners.map { geometry.points[geometry.vertexIndex($0.0, $0.1, $0.2)] },
                speed: pace / Double(n - depth),
                glow: glows[depth],
                core: cores[depth])
        }
    }()

    /// Position at circuit parameter `t` ∈ [0, 6): the integer part picks the segment.
    func position(at t: Double) -> (point: CGPoint, face: CubeWireGeometry.Face) {
        let segment = min(max(Int(t), 0), 5)
        let fraction = t - Double(segment)
        let from = points[segment], to = points[(segment + 1) % 6]
        return (CGPoint(x: from.x + (to.x - from.x) * fraction,
                        y: from.y + (to.y - from.y) * fraction),
                Self.faces[segment])
    }

    /// Positive remainder — the circuit parameter wraps at 6, and trail samples reach back past 0.
    static func wrap(_ value: Double) -> Double {
        let remainder = value.truncatingRemainder(dividingBy: 6)
        return remainder < 0 ? remainder + 6 : remainder
    }
}

// MARK: - Simulation

/// The random walk behind `CubeLoadingIndicator`, advanced in continuous time.
///
/// It used to step at a fixed 60 Hz and keep one trail *sample* per step, which the view drew as
/// a dot each: 130 translucent circles ~6 pt apart, which near the tail were smaller than the
/// gaps between them — the launch trail read as a dotted line, and the head moved in 60 Hz jumps
/// on a 120 Hz screen. The trail is now the walked *path* itself (the vertices passed plus the
/// head), cut to a fixed length in cubie edges, so it is continuous at any frame rate and spans
/// the same distance on every display.
private final class CubeTrailAnimation {
    /// Cubie edges covered per second — the mockup's 0.132 edge per 60 Hz frame.
    private static let speed = 0.132 * 60
    /// Trail length in cubie edges — the mockup's 130 samples × 0.132 edge.
    static let trailLength = 130 * 0.132
    /// Vertices remembered per dot; must exceed `trailLength` + 1.
    private static let historyLimit = 24

    /// One dot's trail, newest point (the head) first. `faces[i]` is the face of the stretch
    /// `points[i]` → `points[i + 1]`, and `distances[i]` is how far `points[i]` lies behind the
    /// head, in cubie edges.
    struct Trail {
        var points: [CGPoint]
        var distances: [Double]
        var faces: [CubeWireGeometry.Face]
    }

    private struct Dot {
        /// Vertices passed, oldest first; the last one is the vertex the dot is leaving.
        var history: [Int]
        var next: Int
        /// Progress along history.last → next, 0..<1.
        var t: Double
    }

    private let geometry = CubeWireGeometry.shared
    private var dots: [Dot]
    private var lastTime: TimeInterval?

    init() {
        let n = CubeWireGeometry.n
        let geometry = CubeWireGeometry.shared
        // Start at two top corners and the middle of the top face, staggered along their edges.
        func makeDot(_ x: Int, _ y: Int, _ z: Int) -> Dot {
            let start = geometry.vertexIndex(x, y, z)
            return Dot(history: [start],
                       next: geometry.nextVertex(from: start, excluding: nil),
                       t: Double.random(in: 0..<1))
        }
        dots = [makeDot(0, n, n), makeDot(n, 0, n), makeDot(n / 2, n / 2, n)]
    }

    /// Advances the walk to `date`. Safe to call more than once for the same instant (dt = 0).
    func advance(to date: Date) {
        let now = date.timeIntervalSinceReferenceDate
        guard let last = lastTime else { lastTime = now; return }
        lastTime = now
        // Clamp so returning from the background doesn't replay minutes of walk in one frame.
        let dt = min(max(now - last, 0), 0.25)
        for index in dots.indices {
            var dot = dots[index]
            dot.t += Self.speed * dt
            while dot.t >= 1 {
                dot.t -= 1
                let previous = dot.history.last
                dot.history.append(dot.next)
                if dot.history.count > Self.historyLimit { dot.history.removeFirst() }
                dot.next = geometry.nextVertex(from: dot.next, excluding: previous)
            }
            dots[index] = dot
        }
    }

    /// Each dot's trail, cut to `trailLength` behind its head.
    var trails: [Trail] {
        dots.map { dot in
            let points = geometry.points
            let current = dot.history[dot.history.count - 1]
            let from = points[current], to = points[dot.next]
            let head = CGPoint(x: from.x + (to.x - from.x) * dot.t,
                               y: from.y + (to.y - from.y) * dot.t)
            var trail = Trail(points: [head], distances: [0], faces: [])
            var newer = dot.next   // vertex at the newer end of the stretch being added
            var travelled = 0.0
            for k in stride(from: dot.history.count - 1, through: 0, by: -1) {
                let vertex = dot.history[k]
                // Every grid line projects to unit length, so a stretch is 1 edge long except the
                // partial one the head is on.
                let length = k == dot.history.count - 1 ? dot.t : 1
                guard length > 1e-9 else { newer = vertex; continue }
                let face = geometry.face(from: vertex, to: newer)
                let newerPoint = trail.points[trail.points.count - 1]
                let remaining = Self.trailLength - travelled
                if length >= remaining {
                    let f = remaining / length
                    let p = points[vertex]
                    trail.points.append(CGPoint(x: newerPoint.x + (p.x - newerPoint.x) * f,
                                                y: newerPoint.y + (p.y - newerPoint.y) * f))
                    trail.distances.append(Self.trailLength)
                    trail.faces.append(face)
                    break
                }
                travelled += length
                trail.points.append(points[vertex])
                trail.distances.append(travelled)
                trail.faces.append(face)
                newer = vertex
            }
            return trail
        }
    }
}

// MARK: - Ribbon

/// Draws a polyline as one continuous tapered ribbon whose width and opacity vary along it.
///
/// Every stretch is a single filled polygon shaded by a linear gradient, and neighbouring
/// stretches meet on a shared edge along the joint's bisector (a bevel join split down the
/// middle) — so nothing is painted twice. That is the whole point: stroking each stretch
/// separately with round caps, or stamping a dot per sample, compounds the translucent overlaps
/// into a bead at every joint, which is the dotted look this replaces.
private enum TrailRibbon {
    /// - Parameters:
    ///   - points: screen-space polyline, newest point first.
    ///   - progress: per point, 1 at the head falling to 0 at the tail.
    ///   - colors: per stretch (`points[i]` → `points[i + 1]`).
    static func draw(in context: inout GraphicsContext,
                     points: [CGPoint], progress: [Double],
                     colors: [(Double, Double, Double)],
                     halfWidth: (Double) -> CGFloat,
                     opacity: (Double) -> Double) {
        let count = points.count
        guard count > 1 else { return }

        func sub(_ a: CGPoint, _ b: CGPoint) -> CGPoint { CGPoint(x: a.x - b.x, y: a.y - b.y) }
        func add(_ a: CGPoint, _ b: CGPoint, _ k: CGFloat) -> CGPoint {
            CGPoint(x: a.x + b.x * k, y: a.y + b.y * k)
        }
        func dot(_ a: CGPoint, _ b: CGPoint) -> CGFloat { a.x * b.x + a.y * b.y }
        func normalized(_ v: CGPoint) -> CGPoint {
            let length = (v.x * v.x + v.y * v.y).squareRoot()
            return length > 1e-9 ? CGPoint(x: v.x / length, y: v.y / length) : .zero
        }

        // Direction of each stretch (newer → older) and its left normal.
        let directions = (0..<count - 1).map { normalized(sub(points[$0 + 1], points[$0])) }
        let normals = directions.map { CGPoint(x: -$0.y, y: $0.x) }

        /// The cross-section where stretch `run` meets point `j`, listed left → right.
        func crossSection(at j: Int, for run: Int) -> [CGPoint] {
            let p = points[j]
            let h = halfWidth(progress[j])
            let own = normals[run]
            // Ends of the trail, and straight continuations: a plain perpendicular.
            guard j > 0, j < count - 1 else { return [add(p, own, h), add(p, own, -h)] }
            let a = directions[j - 1], b = directions[j]
            let na = normals[j - 1], nb = normals[j]
            let bisector = normalized(CGPoint(x: na.x + nb.x, y: na.y + nb.y))
            if abs(a.x * b.y - a.y * b.x) < 1e-6 || bisector == .zero {
                return [add(p, own, h), add(p, own, -h)]
            }
            // The inner corner is where the two inner offset lines cross; the outer side is
            // bevelled, its midpoint shared by both stretches.
            let miter = h / max(dot(bisector, na), 0.25)
            let innerIsLeft = dot(sub(b, a), na) > 0
            if innerIsLeft {
                let inner = add(p, bisector, miter)
                let mid = add(p, CGPoint(x: na.x + nb.x, y: na.y + nb.y), -h / 2)
                return [inner, mid, add(p, own, -h)]
            } else {
                let inner = add(p, bisector, -miter)
                let mid = add(p, CGPoint(x: na.x + nb.x, y: na.y + nb.y), h / 2)
                return [add(p, own, h), mid, inner]
            }
        }

        for run in 0..<count - 1 {
            let newer = crossSection(at: run, for: run)
            let older = crossSection(at: run + 1, for: run)
            var polygon = Path()
            polygon.addLines(older + newer.reversed())
            polygon.closeSubpath()

            let (r, g, b) = colors[run]
            let pNew = progress[run], pOld = progress[run + 1]
            let stops = [0.0, 0.5, 1.0].map { f -> Gradient.Stop in
                Gradient.Stop(color: Color(.sRGB, red: r, green: g, blue: b,
                                           opacity: opacity(pOld + (pNew - pOld) * f)),
                              location: f)
            }
            context.fill(polygon, with: .linearGradient(Gradient(stops: stops),
                                                        startPoint: points[run + 1],
                                                        endPoint: points[run]))
        }
    }
}

// MARK: - Views

/// The waiting animation. Draws into a square of `side` points; the cube itself occupies about
/// 6/7 of that, leaving room for the dots' glow.
struct CubeLoadingIndicator: View {
    /// Which animation plays inside the wireframe. The two mockups authored their radii and line
    /// widths at different cubie-edge sizes, so each style carries its own reference scale.
    enum Style {
        /// Dots random-walking the grid — the launch screen.
        case walk
        /// Three concentric hexagonal circuits, one dot each — the in-app waiting indicator.
        case rings

        /// Cubie edge length, in px, that this mockup's pixel radii were authored at.
        var authoredEdge: CGFloat { self == .walk ? 42 : 22 }
        /// Wireframe stroke width, in authored px.
        var gridLineWidth: CGFloat { self == .walk ? 0.8 : 1.8 }
        /// Unit-space extent to fit into: the cube's 2n box plus room for the dots' glow, which
        /// reaches further (relative to a cubie) on the rings mockup.
        var fitExtent: CGFloat { self == .walk ? 7 : 7.4 }
    }

    /// Side length of the drawing area.
    var side: CGFloat = 240
    /// Optional wordmark, drawn inside the canvas so it can be laid into the cube's left face.
    var title: String?
    var style: Style = .walk
    /// Gap between the cube's lower-left edge and the top of the wordmark, in unit space.
    private static let titleGap: CGFloat = 0.3
    /// Point size the wordmark is resolved at before being scaled to the edge length. Only its
    /// aspect ratio matters, so any large value works.
    private static let titleReferenceSize: CGFloat = 100

    @State private var animation = CubeTrailAnimation()
    /// Reference instant for the (stateless, purely time-driven) ring circuits.
    @State private var epoch = Date()
    @Environment(\.colorScheme) private var colorScheme

    /// The launch screen always sits on its own black backdrop; the in-app indicator is drawn
    /// straight onto the app's background, so there it has to follow the appearance setting.
    private var onLightBackdrop: Bool { style == .rings && colorScheme == .light }

    private func rgb(_ face: CubeWireGeometry.Face) -> (Double, Double, Double) {
        onLightBackdrop ? face.lightRGB : face.rgb
    }

    var body: some View {
        TimelineView(.animation) { timeline in
            Canvas { context, size in
                // Stepping the walk here (rather than in the view body) keeps it tied to actual
                // draws; `advance(to:)` is a no-op when called twice for the same instant.
                if style == .walk { animation.advance(to: timeline.date) }
                draw(in: &context, size: size, date: timeline.date)
            }
        }
        .frame(width: side, height: side)
        .accessibilityLabel("Loading")
    }

    private func draw(in context: inout GraphicsContext, size: CGSize, date: Date) {
        let geometry = CubeWireGeometry.shared

        // The wordmark hangs below the cube's lower-left edge, so it claims a band of unit space
        // under the cube's own box. Its height follows from its aspect ratio (measured once) and
        // the fact that it is scaled to exactly span that edge — n units long.
        let resolvedTitle = title.map { title -> (text: GraphicsContext.ResolvedText, size: CGSize) in
            let resolved = context.resolve(
                Text(title)
                    .font(.system(size: Self.titleReferenceSize, weight: .bold, design: .rounded))
                    .foregroundStyle(.white))
            let unbounded = CGSize(width: CGFloat.greatestFiniteMagnitude,
                                   height: CGFloat.greatestFiniteMagnitude)
            return (resolved, resolved.measure(in: unbounded))
        }
        let titleBand: CGFloat = resolvedTitle.map { resolved in
            Self.titleGap + CGFloat(CubeWireGeometry.n) * (resolved.size.height / resolved.size.width)
        } ?? 0

        let fitExtent = style.fitExtent
        let scale = min(size.width / fitExtent, size.height / (fitExtent + titleBand))
        // Shift the cube up by half the band so cube + wordmark are centered together.
        let center = CGPoint(x: size.width / 2,
                             y: size.height / 2 - titleBand * scale / 2)
        // Authored pixel radii → points, via this style's reference cubie edge.
        let f = scale / style.authoredEdge
        func place(_ p: CGPoint) -> CGPoint {
            CGPoint(x: center.x + p.x * scale, y: center.y + p.y * scale)
        }

        // Wireframe
        var wire = Path()
        for (i, j) in geometry.edges {
            wire.move(to: place(geometry.points[i]))
            wire.addLine(to: place(geometry.points[j]))
        }
        context.stroke(wire,
                       with: .color((onLightBackdrop ? Color.black : .white).opacity(0.18)),
                       lineWidth: max(style.gridLineWidth * f, 0.5))

        switch style {
        case .walk:  drawWalk(in: &context, place: place, f: f)
        case .rings: drawRings(in: &context, place: place, f: f, date: date)
        }

        // Wordmark, laid into the plane of the left face (y = n) and hung just under that face's
        // lower edge: the text advances along the face's x axis (down-right at 30°) while its
        // vertical strokes stay vertical — the shear that reads as "drawn on the isometric face".
        if let resolvedTitle {
            let corner = place(geometry.points[geometry.vertexIndex(0, CubeWireGeometry.n, 0)])
            let origin = CGPoint(x: corner.x, y: corner.y + Self.titleGap * scale)
            // The face's x axis in screen space — already unit length, so text advance distance
            // maps 1:1 and the wordmark spans exactly the edge it sits under.
            let advance = CGPoint(x: CGFloat(3).squareRoot() / 2, y: 0.5)
            let textScale = CGFloat(CubeWireGeometry.n) * scale / resolvedTitle.size.width
            var titleContext = context
            titleContext.transform = CGAffineTransform(a: advance.x * textScale,
                                                       b: advance.y * textScale,
                                                       c: 0, d: textScale,
                                                       tx: origin.x, ty: origin.y)
            titleContext.draw(resolvedTitle.text,
                              in: CGRect(origin: .zero, size: resolvedTitle.size))
        }
    }

    /// Three dots orbiting the concentric hexagonal circuits, each trailing 70 samples. Purely a
    /// function of elapsed time — the sample spacing is fixed in *path* space, so the trail spans
    /// the same arc on a 120 Hz screen as on a 60 Hz one.
    private func drawRings(in context: inout GraphicsContext,
                           place: (CGPoint) -> CGPoint, f: CGFloat, date: Date) {
        let elapsed = date.timeIntervalSince(epoch)
        let samples = CubeRingPath.trailSamples

        for ring in CubeRingPath.all {
            // `speed` is per 60 Hz frame, so the wall-clock rate is 60× that.
            let head = CubeRingPath.wrap(elapsed * 60 * ring.speed)

            // Trail, oldest first so the brightest end lands on top. Drawn as round-capped
            // segments between consecutive samples rather than a dot per sample: the mockup gets
            // its continuous streak from the canvas's per-frame black fade smearing the dots
            // together, which a Canvas that redraws from scratch has no equivalent of — stroking
            // the gaps closed reproduces the look without keeping a persistent bitmap.
            var previous: CGPoint?
            for index in 0..<samples {
                let p = Double(index) / Double(samples - 1)
                let t = CubeRingPath.wrap(head - Double(samples - 1 - index) * ring.speed)
                let (position, face) = ring.position(at: t)
                let point = place(position)
                defer { previous = point }
                guard let start = previous else { continue }
                let (r, g, b) = rgb(face)
                let width = max((0.3 + p * 2.8) * f, 0.3) * 2
                var segment = Path()
                segment.move(to: start)
                segment.addLine(to: point)
                context.stroke(
                    segment,
                    with: .color(Color(.sRGB, red: r, green: g, blue: b,
                                       opacity: pow(p, 1.5) * 0.85)),
                    style: StrokeStyle(lineWidth: width, lineCap: .round))
            }

            let (position, face) = ring.position(at: head)
            let (r, g, b) = rgb(face)
            let point = place(position)
            let color = Color(.sRGB, red: r, green: g, blue: b, opacity: 1)

            let glow = max(ring.glow * f, 5)
            context.fill(
                Path(ellipseIn: CGRect(x: point.x - glow, y: point.y - glow,
                                       width: glow * 2, height: glow * 2)),
                with: .radialGradient(Gradient(colors: [color.opacity(0.5), color.opacity(0)]),
                                      center: point, startRadius: 0, endRadius: glow))

            let core = max(ring.core * f, 1)
            context.fill(
                Path(ellipseIn: CGRect(x: point.x - core, y: point.y - core,
                                       width: core * 2, height: core * 2)),
                with: .color(color))
        }
    }

    /// The launch screen's random walk: dots wandering the grid, each trailing a continuous
    /// ribbon that tapers and fades toward its tail (see `TrailRibbon`).
    private func drawWalk(in context: inout GraphicsContext,
                          place: (CGPoint) -> CGPoint, f: CGFloat) {
        for trail in animation.trails {
            let points = trail.points.map(place)
            let progress = trail.distances.map { 1 - $0 / CubeTrailAnimation.trailLength }
            let colors = trail.faces.map(\.rgb)
            // A faint wide halo under the core, standing in for the glow the mockup's
            // overlapping dots gave the trail.
            TrailRibbon.draw(in: &context, points: points, progress: progress, colors: colors,
                             halfWidth: { max((0.5 + $0 * 3.5) * f * 2.4, 0.8) },
                             opacity: { pow($0, 1.5) * 0.18 })
            TrailRibbon.draw(in: &context, points: points, progress: progress, colors: colors,
                             halfWidth: { max((0.5 + $0 * 3.5) * f, 0.35) },
                             opacity: { pow($0, 1.5) * 0.9 })

            guard let head = points.first else { continue }
            let (r, g, b) = (trail.faces.first ?? .top).rgb
            let glow = max(20 * f, 8)
            let color = Color(.sRGB, red: r, green: g, blue: b, opacity: 1)
            context.fill(
                Path(ellipseIn: CGRect(x: head.x - glow, y: head.y - glow,
                                       width: glow * 2, height: glow * 2)),
                with: .radialGradient(Gradient(colors: [color.opacity(0.5), color.opacity(0)]),
                                      center: head, startRadius: 0, endRadius: glow))

            let core = max(3 * f, 1.5)
            context.fill(
                Path(ellipseIn: CGRect(x: head.x - core, y: head.y - core,
                                       width: core * 2, height: core * 2)),
                with: .color(color))
        }
    }
}

/// Drop-in replacement for `ProgressView("…")`: the cube animation at a compact size with the same
/// caption underneath. Fully transparent — it draws directly onto whatever background it lands on
/// and follows the device's appearance setting (see `CubeLoadingIndicator.onLightBackdrop`), so it
/// looks right in a Form, a sheet, or over the solve screen in either light or dark mode.
///
/// Uses the `.rings` style — the launch screen keeps the random walk, so the two never look alike.
struct CubeLoadingView: View {
    let label: String
    var side: CGFloat = 108

    var body: some View {
        VStack(spacing: 12) {
            CubeLoadingIndicator(side: side, style: .rings)
            Text(label)
                .font(.callout)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
    }
}

/// Launch screen: the same animation, large, on black — the wordmark is part of the drawing,
/// sheared into the cube's left face along its lower edge.
struct LoadingScreenView: View {
    var body: some View {
        ZStack {
            Color.black
                .ignoresSafeArea()

            CubeLoadingIndicator(side: 320, title: "BLDTrainer")
        }
    }
}

/// Wraps `ContentView` with the launch animation, which covers it for `duration` and then fades
/// out. The app underneath is fully constructed and running the whole time — this only hides the
/// first frames, it never gates anything (`ContentView.onAppear` still kicks off the solver and
/// alg-database warm-ups exactly as before).
struct RootView: View {
    /// Long enough for the dots to draw a readable trail.
    private static let duration: TimeInterval = 1.8

    @State private var showLoading = true

    var body: some View {
        ZStack {
            ContentView()
            if showLoading {
                LoadingScreenView()
                    .transition(.opacity)
                    .zIndex(1)
            }
        }
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.duration) {
                withAnimation(.easeOut(duration: 0.35)) { showLoading = false }
            }
        }
    }
}

#Preview {
    LoadingScreenView()
}
