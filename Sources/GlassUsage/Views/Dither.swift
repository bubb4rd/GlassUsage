import SwiftUI

extension EnvironmentValues {
    /// Solid or dithered rings and spend charts, as chosen in Settings.
    @Entry var chartFill: ChartFill = .solid
}

/// Dot-matrix fills after an ordered dither: a grid of square cells, each lit when its 4×4 Bayer threshold falls
/// under the density wanted there. Dense edges keep each shape readable; value noise varies the inside.
enum Dither {
    /// Distance between cell centers in the day chart and list bars; the spend bar's cells are a little larger.
    static let pitch: CGFloat = 3

    fileprivate static let bayer: [Double] = [0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5].map { ($0 + 0.5) / 16 }

    /// Whether the cell at `column`, `row` is lit at `density`: 0 lights none, 1 all.
    @inline(__always)
    static func lit(_ column: Int, _ row: Int, _ density: Double) -> Bool {
        bayer[(row & 3) * 4 + (column & 3)] < density
    }

    /// A stable pseudo-random value in [0, 1) for each triple.
    @inline(__always)
    static func hash(_ i: Int, _ j: Int, _ k: Int) -> Double {
        var h = UInt64(bitPattern: Int64((i &* 73_856_093) ^ (j &* 19_349_663) ^ (k &* 83_492_791)))
        h ^= h >> 33
        h &*= 0xFF51_AFD7_ED55_8CCD
        h ^= h >> 33
        h &*= 0xC4CE_B9FE_1A85_EC53
        h ^= h >> 33
        return Double(h % 10_000) / 10_000
    }

    /// Smooth value noise in [0, 1].
    @inline(__always)
    static func noise(_ x: Double, _ y: Double) -> Double {
        let xd = x.rounded(.down), yd = y.rounded(.down)
        let xi = Int(xd), yi = Int(yd)
        let xf = x - xd, yf = y - yd
        let u = xf * xf * (3 - 2 * xf), v = yf * yf * (3 - 2 * yf)
        let a = hash(xi, yi, 7), b = hash(xi + 1, yi, 7), c = hash(xi, yi + 1, 7), d = hash(xi + 1, yi + 1, 7)
        return a + (b - a) * u + (c - a) * v + (a - b - c + d) * u * v
    }

    /// Density inside a fill: mostly sparse with denser patches, drifting with `t` (seconds). The noise is sampled
    /// on skewed axes and jittered per cell, so the patches don't line up into the triangles an ordered dither draws
    /// along a grid-aligned gradient.
    @inline(__always)
    static func texture(_ column: Int, _ row: Int, t: Double, seed: Int) -> Double {
        let x = Double(column), y = Double(row)
        let broad = noise(x * 0.13 + y * 0.11 + t * 0.45 + Double(seed) * 11, y * 0.24 - x * 0.06 - t * 0.15)
        let fine = noise(x * 0.47 - y * 0.2 - t * 0.9, y * 0.5 + x * 0.17 + Double(seed) * 5)
        let n = min(max((0.65 * broad + 0.35 * fine - 0.3) / 0.45, 0), 1)
        return 0.06 + 0.7 * n * n * (3 - 2 * n) + (hash(column, row, seed) - 0.5) * 0.16
    }

    /// Seconds for drifting textures, kept small so the noise stays precise.
    static func time(_ date: Date) -> Double {
        date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3600)
    }
}

private extension Path {
    @inline(__always)
    mutating func addCell(_ center: CGPoint, _ side: CGFloat) {
        let half = side * 0.5
        addRect(CGRect(x: center.x - half, y: center.y - half, width: side, height: side))
    }

    /// Adds a square rotated around `center` without allocating a `CGAffineTransform` or intermediate `Path`.
    @inline(__always)
    mutating func addRotatedCell(_ center: CGPoint, halfSide: CGFloat, cos: CGFloat, sin: CGFloat) {
        let c = halfSide * cos, s = halfSide * sin
        let dx1 = c - s, dy1 = s + c
        let dx2 = -c - s, dy2 = -s + c
        move(to: CGPoint(x: center.x + dx1, y: center.y + dy1))
        addLine(to: CGPoint(x: center.x + dx2, y: center.y + dy2))
        addLine(to: CGPoint(x: center.x - dx1, y: center.y - dy1))
        addLine(to: CGPoint(x: center.x - dx2, y: center.y - dy2))
        closeSubpath()
    }
}

/// Draws prepared geometry twice: blurred underneath as an additive glow over the glass, then sharp on top.
/// `prepare` runs once per frame and its result is shared between both canvases, avoiding duplicate noise and
/// path construction. The canvases reach `bleed` past the view's frame so cells straddling the edge aren't clipped.
struct DitherCanvas<Prepared>: View {
    var glow: CGFloat = 3
    let prepare: (CGSize) -> Prepared
    let draw: (GraphicsContext, CGSize, Prepared, Bool) -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private final class PassCache {
        var size: CGSize?
        var prepared: Prepared?
    }

    /// Room for cells over the frame's edge and their glow.
    private var bleed: CGFloat { 4 + glow * 3 }

    var body: some View {
        let cache = PassCache()
        ZStack {
            if !reduceTransparency {
                layer(glow: true, cache: cache)
                    .blur(radius: glow)
                    .opacity(scheme == .dark ? 0.85 : 0.3)
                    .blendMode(scheme == .dark ? .plusLighter : .normal)
            }
            layer(glow: false, cache: cache)
        }
        .padding(-bleed)
    }

    private func layer(glow: Bool, cache: PassCache) -> some View {
        Canvas { [bleed, cache] context, size in
            let inner = CGSize(width: size.width - 2 * bleed, height: size.height - 2 * bleed)
            guard inner.width > 0, inner.height > 0 else { return }
            let prepared: Prepared
            if let cachedSize = cache.size, cachedSize == inner, let cached = cache.prepared {
                prepared = cached
            } else {
                prepared = prepare(inner)
                cache.size = inner
                cache.prepared = prepared
            }
            var context = context
            context.translateBy(x: bleed, y: bleed)
            draw(context, inner, prepared, glow)
        }
    }
}

/// A limit ring as two rows of cells around the circle: lit from `startBand` up into `endBand` at the leading tip
/// up to `fill`, a tail on to `ghost` for the pace projection that tapers from the tip into `endBand`, faint dots after. While `fill`
/// sweeps toward `target` its leading cells run hot; `warmth` (0 at rest → 1 on hover) pulls the tip gradient back
/// and brightens the pace ghost.
struct DitherRing: View, Animatable {
    var fill: Double
    var ghost: Double
    var warmth: Double
    let target: Double
    let startBand: Theme.Band
    let endBand: Theme.Band

    var animatableData: AnimatablePair<AnimatablePair<Double, Double>, Double> {
        get { AnimatablePair(AnimatablePair(fill, ghost), warmth) }
        set {
            fill = newValue.first.first
            ghost = newValue.first.second
            warmth = newValue.second
        }
    }

    private static let steps = 52
    private static let gradientBuckets = 10
    private static let ghostBuckets = 8

    /// Precomputed unit-circle trig and dither thresholds for the 52 steps × 2 rows.
    private struct Sample {
        let at: Double
        let cos: CGFloat
        let sin: CGFloat
        let bayer0: Double
        let bayer1: Double
        let ghostHash0: Double
        let ghostHash1: Double
    }

    private static let samples: [Sample] = (0..<steps).map { step in
        let at = (Double(step) + 0.5) / Double(steps)
        let angle = at * 2 * .pi - .pi / 2
        return Sample(
            at: at,
            cos: CGFloat(Foundation.cos(angle)),
            sin: CGFloat(Foundation.sin(angle)),
            bayer0: Dither.bayer[step & 3],
            bayer1: Dither.bayer[8 + (step & 3)],
            ghostHash0: Dither.hash(step, 0, 3),
            ghostHash1: Dither.hash(step, 1, 3)
        )
    }

    private struct Prepared {
        /// Lit cells drawn in both glow and sharp passes.
        var lit: [(color: Color, path: Path)] = []
        /// Dim unlit fill/ghost cells drawn only in the sharp pass.
        var dim: [(color: Color, path: Path)] = []
        /// Unlit track dots drawn only in the sharp pass.
        var track = Path()
    }

    var body: some View {
        let power = Theme.Band.tipPower(warmth: warmth)
        let paceHot = endBand > startBand
        let ghostColor = endBand.color
        let ghostOpacity = paceHot ? 0.78 + 0.17 * warmth : 0.85
        let span = max(fill, target)
        let tipColor = Theme.Band.color(from: startBand, to: endBand, at: span > 0 ? min(fill / span, 1) : 0, power: power)
        let fill = self.fill
        let ghost = self.ghost
        let target = self.target
        let startBand = self.startBand
        let endBand = self.endBand

        DitherCanvas(glow: 2.5) { size -> Prepared in
            var prepared = Prepared()
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let mid = min(size.width, size.height) / 2
            let radii: (CGFloat, CGFloat) = (mid - 1.9, mid + 1.9)
            let sweeping = fill < target - 0.001

            // Fast path when every lit cell shares a single flat color.
            var flatLit = Path()
            var flatDim = Path()
            var ghostDim = Path()
            // Quantized color buckets avoid up to 104 separate Path + context.fill calls per ring.
            var gradLit = [Path](repeating: Path(), count: Self.gradientBuckets)
            var gradDim = [Path](repeating: Path(), count: Self.gradientBuckets)
            var ghostLit = [Path](repeating: Path(), count: Self.ghostBuckets)

            for sample in Self.samples {
                let at = sample.at
                let p0 = CGPoint(x: center.x + radii.0 * sample.cos, y: center.y + radii.0 * sample.sin)
                let p1 = CGPoint(x: center.x + radii.1 * sample.cos, y: center.y + radii.1 * sample.sin)

                if at <= fill {
                    let heat = sweeping ? max(0, 1 - (fill - at) / 0.08) : 0
                    let threshold = 0.86 + heat
                    let lit0 = sample.bayer0 < threshold
                    let lit1 = sample.bayer1 < threshold
                    if !paceHot && heat == 0 {
                        if lit0 { flatLit.addRotatedCell(p0, halfSide: 1.35, cos: sample.cos, sin: sample.sin) }
                        else { flatDim.addRotatedCell(p0, halfSide: 1.35, cos: sample.cos, sin: sample.sin) }
                        if lit1 { flatLit.addRotatedCell(p1, halfSide: 1.35, cos: sample.cos, sin: sample.sin) }
                        else { flatDim.addRotatedCell(p1, halfSide: 1.35, cos: sample.cos, sin: sample.sin) }
                    } else if heat == 0 {
                        let u = span > 0 ? min(at / span, 1) : 0
                        let bucket = min(Self.gradientBuckets - 1, Int(u * Double(Self.gradientBuckets)))
                        if lit0 { gradLit[bucket].addRotatedCell(p0, halfSide: 1.35, cos: sample.cos, sin: sample.sin) }
                        else { gradDim[bucket].addRotatedCell(p0, halfSide: 1.35, cos: sample.cos, sin: sample.sin) }
                        if lit1 { gradLit[bucket].addRotatedCell(p1, halfSide: 1.35, cos: sample.cos, sin: sample.sin) }
                        else { gradDim[bucket].addRotatedCell(p1, halfSide: 1.35, cos: sample.cos, sin: sample.sin) }
                    } else {
                        let u = span > 0 ? min(at / span, 1) : 0
                        let baseColor = paceHot
                            ? Theme.Band.color(from: startBand, to: endBand, at: u, power: power)
                            : startBand.color
                        let litColor = baseColor.mix(with: .white, by: heat * 0.8)
                        var stepLit = Path()
                        var stepDim = Path()
                        if lit0 { stepLit.addRotatedCell(p0, halfSide: 1.35, cos: sample.cos, sin: sample.sin) }
                        else { stepDim.addRotatedCell(p0, halfSide: 1.35, cos: sample.cos, sin: sample.sin) }
                        if lit1 { stepLit.addRotatedCell(p1, halfSide: 1.35, cos: sample.cos, sin: sample.sin) }
                        else { stepDim.addRotatedCell(p1, halfSide: 1.35, cos: sample.cos, sin: sample.sin) }
                        if !stepLit.isEmpty { prepared.lit.append((litColor, stepLit)) }
                        if !stepDim.isEmpty { prepared.dim.append((baseColor.opacity(0.35), stepDim)) }
                    }
                } else if at <= ghost {
                    let d = (at - fill) / (ghost - fill)
                    let density0 = 0.08 + 0.92 * pow(1 - d, 1.4)
                    let density1 = 0.95 * pow(max(0, 1 - d * 1.8), 1.6)
                    let lit0 = sample.ghostHash0 < density0
                    let lit1 = sample.ghostHash1 < density1
                    if lit0 || lit1 {
                        let bucket = min(Self.ghostBuckets - 1, Int(d * Double(Self.ghostBuckets)))
                        if lit0 { ghostLit[bucket].addRotatedCell(p0, halfSide: 1.35, cos: sample.cos, sin: sample.sin) }
                        if lit1 { ghostLit[bucket].addRotatedCell(p1, halfSide: 1.35, cos: sample.cos, sin: sample.sin) }
                    }
                    if !lit0 { ghostDim.addRotatedCell(p0, halfSide: 1.35, cos: sample.cos, sin: sample.sin) }
                    if !lit1 { ghostDim.addRotatedCell(p1, halfSide: 1.35, cos: sample.cos, sin: sample.sin) }
                } else {
                    prepared.track.addCell(p0, 1.4)
                    prepared.track.addCell(p1, 1.4)
                }
            }

            if !flatLit.isEmpty { prepared.lit.append((startBand.color, flatLit)) }
            if !flatDim.isEmpty { prepared.dim.append((startBand.color.opacity(0.35), flatDim)) }
            if paceHot {
                for bucket in 0..<Self.gradientBuckets {
                    guard !gradLit[bucket].isEmpty || !gradDim[bucket].isEmpty else { continue }
                    let u = (Double(bucket) + 0.5) / Double(Self.gradientBuckets)
                    let color = Theme.Band.color(from: startBand, to: endBand, at: u, power: power)
                    if !gradLit[bucket].isEmpty { prepared.lit.append((color, gradLit[bucket])) }
                    if !gradDim[bucket].isEmpty { prepared.dim.append((color.opacity(0.35), gradDim[bucket])) }
                }
            }
            for bucket in 0..<Self.ghostBuckets where !ghostLit[bucket].isEmpty {
                let d = (Double(bucket) + 0.5) / Double(Self.ghostBuckets)
                let color = tipColor.mix(with: ghostColor, by: min(1, d * 4)).opacity(ghostOpacity * (1 - 0.4 * d))
                prepared.lit.append((color, ghostLit[bucket]))
            }
            if !ghostDim.isEmpty { prepared.dim.append((ghostColor.opacity(0.12), ghostDim)) }
            return prepared
        } draw: { context, _, prepared, glow in
            if !glow {
                if !prepared.track.isEmpty {
                    context.fill(prepared.track, with: .color(.primary.opacity(0.16)))
                }
                for batch in prepared.dim {
                    context.fill(batch.path, with: .color(batch.color))
                }
            }
            for batch in prepared.lit {
                context.fill(batch.path, with: .color(batch.color))
            }
        }
    }
}

/// Variable-length vector of `Double`s so a unified chart can smoothly animate per-column heights or opacities.
struct DoubleArrayVector: VectorArithmetic, Equatable {
    var values: [Double]

    init(_ values: [Double] = []) { self.values = values }

    static var zero: Self { Self([]) }

    static func + (lhs: Self, rhs: Self) -> Self {
        let count = max(lhs.values.count, rhs.values.count)
        var out = [Double](repeating: 0, count: count)
        for i in 0..<count {
            out[i] = (i < lhs.values.count ? lhs.values[i] : 0) + (i < rhs.values.count ? rhs.values[i] : 0)
        }
        return Self(out)
    }

    static func - (lhs: Self, rhs: Self) -> Self {
        let count = max(lhs.values.count, rhs.values.count)
        var out = [Double](repeating: 0, count: count)
        for i in 0..<count {
            out[i] = (i < lhs.values.count ? lhs.values[i] : 0) - (i < rhs.values.count ? rhs.values[i] : 0)
        }
        return Self(out)
    }

    mutating func scale(by rhs: Double) {
        for i in values.indices { values[i] *= rhs }
    }

    var magnitudeSquared: Double {
        values.reduce(0) { $0 + $1 * $1 }
    }
}

/// All day columns of the dither ledger drawn in a single `DitherCanvas` (1 glow pass + 1 sharp pass instead of
/// 30×2 canvases and 30 blur passes). Preserves the left-to-right staggered reveal wave, smooth range transitions,
/// and per-column hover highlighting.
struct DitherLedgerChart: View, Animatable {
    struct Column {
        /// Provider colors with their share of the column, bottom of the stack first.
        let slices: [(provider: ProviderID, share: Double)]
        let seed: Int
    }

    let columns: [Column]
    let colors: [ProviderID: Color]
    let spacing: CGFloat
    /// 0 → 1 staggered wave on open; 1 → 0 uniform fold on close.
    var wave: Double
    /// True while folding closed so all columns collapse together.
    let closing: Bool
    /// Stagger per column in seconds.
    let stagger: Double
    var heights: DoubleArrayVector
    var opacities: DoubleArrayVector
    /// Index of the hovered column, or nil when none is hovered.
    let highlighted: Int?

    var animatableData: AnimatablePair<Double, AnimatablePair<DoubleArrayVector, DoubleArrayVector>> {
        get { AnimatablePair(wave, AnimatablePair(heights, opacities)) }
        set {
            wave = newValue.first
            heights = newValue.second.first
            opacities = newValue.second.second
        }
    }

    private struct BatchKey: Hashable {
        let provider: ProviderID
        /// Quantized alpha (0...20) to keep batch count tiny while remaining smooth during transitions.
        let alphaBucket: Int
    }

    private struct TextureGridKey: Hashable {
        let colSeed: Int
        let cellCols: Int
        let rows: Int
        let owner: Int
    }

    /// Cached static (`t: 0`) value-noise grids per `(colSeed, cellCols, rows, owner)` so hover scrubbing and
    /// animations avoid recomputing ~1,500 multi-octave noise evaluations on every frame.
    private static var textureGridCache: [TextureGridKey: [Double]] = [:]
    private static let maxTextureGridCache = 512

    private static func textureGrid(colSeed: Int, cellCols: Int, rows: Int, owner: Int) -> [Double] {
        let key = TextureGridKey(colSeed: colSeed, cellCols: cellCols, rows: rows, owner: owner)
        if let cached = textureGridCache[key] { return cached }
        var grid = [Double](repeating: 0, count: rows * cellCols)
        let baseCol = colSeed * 5
        for row in 0..<rows {
            let rowOffset = row * cellCols
            for c in 0..<cellCols {
                grid[rowOffset + c] = Dither.texture(baseCol + c, row, t: 0, seed: owner)
            }
        }
        if textureGridCache.count >= maxTextureGridCache {
            textureGridCache.removeAll(keepingCapacity: true)
        }
        textureGridCache[key] = grid
        return grid
    }

    private struct Prepared {
        var lit: [(color: Color, path: Path)] = []
        var dim: [(color: Color, path: Path)] = []
        var faintDots = Path()
        var baselines: [(opacity: Double, path: Path)] = []
    }

    var body: some View {
        let columns = self.columns
        let colors = self.colors
        let spacing = self.spacing
        let wave = self.wave
        let closing = self.closing
        let stagger = self.stagger
        let heights = self.heights.values
        let opacities = self.opacities.values
        let highlighted = self.highlighted

        DitherCanvas(glow: 2) { size -> Prepared in
            var prepared = Prepared()
            let count = columns.count
            guard count > 0 else { return prepared }

            let pitch = Dither.pitch
            let totalSpacing = spacing * CGFloat(max(count - 1, 0))
            let colWidth = (size.width - totalSpacing) / CGFloat(count)
            let cellCols = max(1, Int(colWidth / pitch))
            let rows = Int(size.height / pitch)
            let cellInset = (colWidth - CGFloat(cellCols) * pitch) / 2
            let maxStagger = stagger * Double(max(count - 1, 0))
            let totalDuration = Motion.drawDuration + maxStagger

            var litPaths: [BatchKey: Path] = [:]
            var dimPaths: [BatchKey: Path] = [:]
            var baselinePaths: [Int: Path] = [:]
            var owners: [Int] = []
            owners.reserveCapacity(rows)

            for index in 0..<count {
                let col = columns[index]
                let colOriginX = CGFloat(index) * (colWidth + spacing) + cellInset
                let height = index < heights.count ? CGFloat(max(heights[index], 0)) : 0
                let inRangeAlpha = index < opacities.count ? min(max(opacities[index], 0), 1) : 1

                let progress: Double
                if closing {
                    progress = min(max(wave, 0), 1)
                } else if wave >= 1 {
                    progress = 1
                } else if wave <= 0 {
                    progress = 0
                } else {
                    let localU = min(max((wave * totalDuration - stagger * Double(index)) / Motion.drawDuration, 0), 1)
                    progress = Motion.drawCurve.value(at: localU)
                }

                let filled = height > 0 && progress > 0.05 ? max(1, Int((height * CGFloat(progress) / pitch).rounded())) : 0
                owners.removeAll(keepingCapacity: true)
                if filled > 0 {
                    for (sliceIndex, slice) in col.slices.enumerated() {
                        let sliceRows = max(1, Int((Double(filled) * slice.share).rounded()))
                        for _ in 0..<sliceRows {
                            if owners.count < filled { owners.append(sliceIndex) }
                        }
                    }
                    while owners.count < filled, let last = owners.last { owners.append(last) }
                }

                let hoverDim = (highlighted != nil && highlighted != index) ? 0.45 : 1.0
                let isHighlighted = highlighted == index
                let colAlpha = hoverDim * inRangeAlpha
                let alphaBucket = Int((colAlpha * 20).rounded())

                var cachedGrids: [Int: [Double]] = [:]

                for row in 0..<rows {
                    let cy = size.height - (CGFloat(row) + 0.5) * pitch
                    if row >= owners.count {
                        let isBaseline = owners.isEmpty && row == 0
                        if isBaseline {
                            let baseOpacity = 0.25 * progress * inRangeAlpha
                            let bucket = Int((baseOpacity * 40).rounded())
                            if bucket > 0 {
                                for c in 0..<cellCols {
                                    let cx = colOriginX + (CGFloat(c) + 0.5) * pitch
                                    baselinePaths[bucket, default: Path()].addCell(CGPoint(x: cx, y: cy), 1.6)
                                }
                            }
                        } else {
                            for c in 0..<cellCols {
                                let cx = colOriginX + (CGFloat(c) + 0.5) * pitch
                                prepared.faintDots.addCell(CGPoint(x: cx, y: cy), 0.9)
                            }
                        }
                        continue
                    }

                    let owner = owners[row]
                    let provider = col.slices[owner].provider
                    let key = BatchKey(provider: provider, alphaBucket: alphaBucket)
                    var edgeBoost = 0.0
                    if row == owners.count - 1 {
                        edgeBoost = 1.0
                    } else if owners[row + 1] != owner {
                        edgeBoost = 0.55
                    }
                    if isHighlighted { edgeBoost += 0.5 }

                    let grid: [Double]
                    if let existing = cachedGrids[owner] {
                        grid = existing
                    } else {
                        let loaded = Self.textureGrid(colSeed: col.seed, cellCols: cellCols, rows: rows, owner: owner)
                        cachedGrids[owner] = loaded
                        grid = loaded
                    }
                    let rowOffset = row * cellCols

                    for c in 0..<cellCols {
                        let center = CGPoint(x: colOriginX + (CGFloat(c) + 0.5) * pitch, y: cy)
                        let density = 0.12 + edgeBoost + grid[rowOffset + c]
                        if Dither.lit(c, row, density) {
                            litPaths[key, default: Path()].addCell(center, pitch * 0.7)
                        } else {
                            dimPaths[key, default: Path()].addCell(center, pitch * 0.34)
                        }
                    }
                }
            }

            prepared.lit = litPaths.compactMap { key, path in
                guard let color = colors[key.provider] else { return nil }
                return (color.opacity(Double(key.alphaBucket) / 20), path)
            }
            prepared.dim = dimPaths.compactMap { key, path in
                guard let color = colors[key.provider] else { return nil }
                return (color.opacity(0.3 * Double(key.alphaBucket) / 20), path)
            }
            prepared.baselines = baselinePaths.map { (Double($0.key) / 40, $0.value) }
            return prepared
        } draw: { context, _, prepared, glow in
            if !glow {
                if !prepared.faintDots.isEmpty {
                    context.fill(prepared.faintDots, with: .color(.primary.opacity(0.08)))
                }
                for baseline in prepared.baselines {
                    context.fill(baseline.path, with: .color(.primary.opacity(baseline.opacity)))
                }
                for batch in prepared.dim {
                    context.fill(batch.path, with: .color(batch.color))
                }
            }
            for batch in prepared.lit {
                context.fill(batch.path, with: .color(batch.color))
            }
        }
    }
}

/// A list row's bar as one row of cells: lit up to `fraction`, faint dots after.
struct DitherLine: View, Animatable {
    var fraction: Double
    let color: Color

    var animatableData: Double {
        get { fraction }
        set { fraction = newValue }
    }

    var body: some View {
        Canvas { context, size in
            let pitch = Dither.pitch
            let count = Int(size.width / pitch)
            let lit = fraction > 0 ? max(1, Int((Double(count) * min(fraction, 1)).rounded())) : 0
            let cy = size.height * 0.5
            var litPath = Path()
            var trackPath = Path()
            for index in 0..<count {
                let center = CGPoint(x: (CGFloat(index) + 0.5) * pitch, y: cy)
                if index < lit {
                    litPath.addCell(center, 2)
                } else {
                    trackPath.addCell(center, 1)
                }
            }
            if !trackPath.isEmpty { context.fill(trackPath, with: .color(.primary.opacity(0.12))) }
            if !litPath.isEmpty { context.fill(litPath, with: .color(color)) }
        }
        .frame(height: 3)
    }
}

/// Animatable share per `ProviderID` so switching ranges slides every provider's slice smoothly,
/// including providers entering or leaving from 0.
struct ProviderShares: VectorArithmetic, Equatable {
    var claude: Double = 0
    var codex: Double = 0
    var antigravity: Double = 0
    var muse: Double = 0

    init(_ values: [ProviderID: Double] = [:]) {
        claude = values[.claude] ?? 0
        codex = values[.codex] ?? 0
        antigravity = values[.antigravity] ?? 0
        muse = values[.muse] ?? 0
    }

    subscript(_ provider: ProviderID) -> Double {
        switch provider {
        case .claude: claude
        case .codex: codex
        case .antigravity: antigravity
        case .muse: muse
        }
    }

    static var zero: Self { Self() }

    static func + (lhs: Self, rhs: Self) -> Self {
        var result = lhs
        result.claude += rhs.claude
        result.codex += rhs.codex
        result.antigravity += rhs.antigravity
        result.muse += rhs.muse
        return result
    }

    static func - (lhs: Self, rhs: Self) -> Self {
        var result = lhs
        result.claude -= rhs.claude
        result.codex -= rhs.codex
        result.antigravity -= rhs.antigravity
        result.muse -= rhs.muse
        return result
    }

    mutating func scale(by rhs: Double) {
        claude *= rhs
        codex *= rhs
        antigravity *= rhs
        muse *= rhs
    }

    var magnitudeSquared: Double {
        claude * claude + codex * codex + antigravity * antigravity + muse * muse
    }
}

/// The spend bar in cells: each provider's slice tinted, outlined and lit in a drifting dither, densest along the
/// bottom and its edges, with faint dots where nothing's filled yet. While `progress` sweeps in, the leading cells
/// run white hot. A highlighted slice lights up and the others dim.
struct DitherShareBar: View, Animatable {
    var shares: ProviderShares
    let colors: [ProviderID: Color]
    var progress: Double
    let highlighted: ProviderID?
    /// Seconds, drifting the texture.
    let t: Double
    /// While drifting, stray cells flash white.
    let live: Bool

    var animatableData: AnimatablePair<Double, ProviderShares> {
        get { AnimatablePair(progress, shares) }
        set {
            progress = newValue.first
            shares = newValue.second
        }
    }

    static let pitch: CGFloat = 3.5

    private struct SliceDraw {
        let rect: CGRect
        let tintColor: Color
        let litColor: Color
        let dimColor: Color
        let edgeColor: Color
        let litPath: Path
        let dimPath: Path
        let sparkPath: Path
        let sparkColor: Color
        let hotColumns: [(color: Color, path: Path)]
    }

    private struct Prepared {
        let outline: Path
        let trackPath: Path
        let slices: [SliceDraw]
        let sweepGlowRect: CGRect?
    }

    var body: some View {
        let shares = self.shares
        let colors = self.colors
        let progress = self.progress
        let highlighted = self.highlighted
        let t = self.t
        let live = self.live

        DitherCanvas(glow: 3.5) { size -> Prepared in
            let pitch = Self.pitch
            let columns = Int(size.width / pitch), rows = Int(size.height / pitch)
            let x0 = (size.width - CGFloat(columns) * pitch) / 2, y0 = (size.height - CGFloat(rows) * pitch) / 2
            let active = ProviderID.allCases.enumerated().compactMap { index, provider -> (seed: Int, provider: ProviderID, color: Color, share: Double)? in
                let share = max(shares[provider], 0)
                guard share > 0.0001, let color = colors[provider] else { return nil }
                return (index, provider, color, share)
            }
            let totalShare = active.reduce(0.0) { $0 + $1.share }
            let scale = totalShare > 0 ? Double(columns) / totalShare : 0
            var cursor = 0.0
            let edges: [(start: Double, end: Double)] = active.map { slice in
                let next = cursor + slice.share * scale
                defer { cursor = next }
                return (cursor, next)
            }
            let head = cursor * progress
            let sweeping = progress < 1
            let outline = Self.outline(size)
            let trackPath = Self.trackPath(size, from: max(0, Int((head - 0.5).rounded(.up))))
            let sparkStep = Int(t * 6)

            var slices: [SliceDraw] = []
            slices.reserveCapacity(active.count)

            for (slice, bounds) in zip(active, edges) {
                let start = bounds.start, end = min(bounds.end, head)
                guard end > start else { continue }
                let picked = highlighted == slice.provider
                let dim = highlighted == nil || picked ? 1.0 : 0.32
                let rect = CGRect(x: x0 + CGFloat(start) * pitch, y: 0, width: CGFloat(end - start) * pitch, height: size.height)
                let firstCol = max(0, Int((start - 0.5).rounded(.up)))
                let lastCol = min(columns, Int((end - 0.5).rounded(.up)))

                var litPath = Path()
                var dimPath = Path()
                var sparkPath = Path()
                var hotColumns: [(color: Color, path: Path)] = []

                for column in firstCol..<max(firstCol, lastCol) {
                    let heat = sweeping ? max(0, 1 - (head - Double(column)) / 8) : 0
                    let cx = x0 + (CGFloat(column) + 0.5) * pitch
                    let edgeColBoost = (column == firstCol || column == lastCol - 1) ? 0.18 : 0.0
                    let pickedBoost = picked ? 0.28 : 0.0
                    let heatBoost = heat * 1.1
                    var hotColPath = Path()

                    for row in 0..<rows {
                        var density = Dither.texture(column, row, t: t, seed: slice.seed) + edgeColBoost + pickedBoost + heatBoost
                        if row == rows - 1 { density += 0.75 } else if row == 0 { density += 0.45 }
                        let center = CGPoint(x: cx, y: y0 + (CGFloat(row) + 0.5) * pitch)
                        let spark = live && Dither.hash(column, row, sparkStep) > 0.9965
                        if spark {
                            sparkPath.addCell(center, pitch * 0.62)
                        } else if Dither.lit(column, row, density) {
                            if heat > 0 {
                                hotColPath.addCell(center, pitch * 0.62)
                            } else {
                                litPath.addCell(center, pitch * 0.62)
                            }
                        } else {
                            dimPath.addCell(center, pitch * 0.3)
                        }
                    }
                    if !hotColPath.isEmpty {
                        hotColumns.append((slice.color.mix(with: .white, by: heat * 0.85).opacity(0.95 * dim), hotColPath))
                    }
                }

                let edge = sweeping && bounds.end > head ? slice.color.mix(with: .white, by: 0.7) : slice.color
                slices.append(SliceDraw(
                    rect: rect,
                    tintColor: slice.color.opacity((picked ? 0.2 : 0.12) * dim),
                    litColor: slice.color.opacity(0.95 * dim),
                    dimColor: slice.color.opacity(0.22 * dim),
                    edgeColor: edge.opacity(0.95 * dim),
                    litPath: litPath,
                    dimPath: dimPath,
                    sparkPath: sparkPath,
                    sparkColor: Color.white.opacity(0.95 * dim),
                    hotColumns: hotColumns
                ))
            }

            let sweepGlowRect: CGRect? = sweeping && head > 0
                ? CGRect(x: x0 + CGFloat(head) * pitch - 14, y: 0, width: 14, height: size.height)
                : nil
            return Prepared(outline: outline, trackPath: trackPath, slices: slices, sweepGlowRect: sweepGlowRect)
        } draw: { context, size, prepared, glow in
            var context = context
            if !glow { context.stroke(prepared.outline, with: .color(.primary.opacity(0.1)), lineWidth: 1) }
            context.clip(to: prepared.outline)
            if !glow, !prepared.trackPath.isEmpty {
                context.fill(prepared.trackPath, with: .color(.primary.opacity(0.09)))
            }

            for slice in prepared.slices {
                if !glow {
                    context.fill(Path(slice.rect), with: .color(slice.tintColor))
                    if !slice.dimPath.isEmpty {
                        context.fill(slice.dimPath, with: .color(slice.dimColor))
                    }
                }
                if !slice.litPath.isEmpty {
                    context.fill(slice.litPath, with: .color(slice.litColor))
                }
                for hot in slice.hotColumns {
                    context.fill(hot.path, with: .color(hot.color))
                }
                if !slice.sparkPath.isEmpty {
                    context.fill(slice.sparkPath, with: .color(slice.sparkColor))
                }

                // Stroke the slice's border along `outline ∩ sliceRect` using a copied clip context (no offscreen layer).
                let clipRect = slice.rect.insetBy(dx: 0.6, dy: 0)
                if clipRect.width > 0 {
                    var clipped = context
                    clipped.clip(to: Path(clipRect))
                    clipped.stroke(prepared.outline, with: .color(slice.edgeColor), lineWidth: 1.2)
                    var dividers = Path()
                    if clipRect.minX > 0.6 {
                        dividers.move(to: CGPoint(x: clipRect.minX, y: 0))
                        dividers.addLine(to: CGPoint(x: clipRect.minX, y: size.height))
                    }
                    if clipRect.maxX < size.width - 0.6 {
                        dividers.move(to: CGPoint(x: clipRect.maxX, y: 0))
                        dividers.addLine(to: CGPoint(x: clipRect.maxX, y: size.height))
                    }
                    if !dividers.isEmpty {
                        context.stroke(dividers, with: .color(slice.edgeColor), lineWidth: 1.2)
                    }
                }
            }

            if glow, let glowRect = prepared.sweepGlowRect {
                context.fill(Path(glowRect), with: .color(.white.opacity(0.55)))
            }
        }
    }

    static func outline(_ size: CGSize) -> Path {
        RoundedRectangle(cornerRadius: 8).path(in: CGRect(origin: .zero, size: size).insetBy(dx: 0.6, dy: 0.6))
    }

    /// Batched faint dots from `first` on, where no slice is filled.
    static func trackPath(_ size: CGSize, from first: Int) -> Path {
        let columns = Int(size.width / pitch), rows = Int(size.height / pitch)
        let x0 = (size.width - CGFloat(columns) * pitch) / 2, y0 = (size.height - CGFloat(rows) * pitch) / 2
        var path = Path()
        for column in max(first, 0)..<max(columns, first) {
            let cx = x0 + (CGFloat(column) + 0.5) * pitch
            for row in 0..<rows {
                path.addCell(CGPoint(x: cx, y: y0 + (CGFloat(row) + 0.5) * pitch), pitch * 0.3)
            }
        }
        return path
    }
}

/// The spend bar's empty track while the logs are first read: a hot band sweeps across and starts over.
struct DitherScan: View {
    let t: Double
    let scanning: Bool

    private static let band = 16.0

    @Environment(\.colorScheme) private var scheme

    private struct Prepared {
        let outline: Path
        let trackPath: Path
        let hotColumns: [(opacity: Double, path: Path)]
    }

    var body: some View {
        let hot: Color = scheme == .dark ? .white : .primary
        let t = self.t
        let scanning = self.scanning

        return DitherCanvas(glow: 3.5) { size -> Prepared in
            let pitch = DitherShareBar.pitch
            let columns = Int(size.width / pitch), rows = Int(size.height / pitch)
            let x0 = (size.width - CGFloat(columns) * pitch) / 2, y0 = (size.height - CGFloat(rows) * pitch) / 2
            let outline = DitherShareBar.outline(size)
            let trackPath = DitherShareBar.trackPath(size, from: 0)
            var hotColumns: [(opacity: Double, path: Path)] = []
            if scanning {
                let head = (t / 1.6).truncatingRemainder(dividingBy: 1) * (Double(columns) + Self.band)
                let startCol = max(0, Int(head - Self.band))
                let endCol = min(columns, Int(head.rounded(.up)))
                for column in startCol..<max(startCol, endCol) {
                    let heat = max(0, 1 - (head - Double(column)) / Self.band)
                    let cx = x0 + (CGFloat(column) + 0.5) * pitch
                    var colPath = Path()
                    for row in 0..<rows where Dither.lit(column, row, heat * 1.1 + (row == rows - 1 ? 0.4 : 0)) {
                        colPath.addCell(CGPoint(x: cx, y: y0 + (CGFloat(row) + 0.5) * pitch), pitch * 0.62)
                    }
                    if !colPath.isEmpty { hotColumns.append((0.9 * heat, colPath)) }
                }
            }
            return Prepared(outline: outline, trackPath: trackPath, hotColumns: hotColumns)
        } draw: { context, _, prepared, glow in
            var context = context
            if !glow {
                context.stroke(prepared.outline, with: .color(.primary.opacity(0.1)), lineWidth: 1)
                if !prepared.trackPath.isEmpty {
                    context.fill(prepared.trackPath, with: .color(.primary.opacity(0.09)))
                }
            }
            guard !prepared.hotColumns.isEmpty else { return }
            context.clip(to: prepared.outline)
            for col in prepared.hotColumns {
                context.fill(col.path, with: .color(hot.opacity(col.opacity)))
            }
        }
    }
}

