import SwiftUI

/// Token spend for the selected range: totals share the range picker's row, then the days drawn as a
/// ledger (one bar per day) or a calendar (weeks by weekday), then the token mix and top models.
struct SpendSection: View {
    let summary: SpendSummary
    @Binding var range: SpendRange
    @Binding var breakdown: SpendBreakdown
    let style: SpendView
    let colors: SpendColors
    /// The lists offered under the chart, in tab order; none hides the list.
    let lists: [SpendBreakdown]
    let isLoading: Bool

    @Environment(\.chartFill) private var fill
    @Environment(\.panelRevealed) private var revealed
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                totals
                Spacer(minLength: 4)
                PillPicker(options: SpendRange.allCases.map { ($0, $0.label) }, selection: $range)
            }
            .frame(height: 26)

            if isLoading {
                if fill == .dither {
                    TimelineView(.animation(minimumInterval: 1 / 30, paused: !revealed || reduceMotion)) { timeline in
                        DitherScan(t: Dither.time(timeline.date), scanning: revealed && !reduceMotion)
                    }
                    .frame(height: ProviderShare.ditherHeight)
                    .padding(.top, 10)
                    .accessibilityLabel("Reading usage logs")
                } else {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity, minHeight: 64)
                }
            } else if !summary.hasChartUsage {
                Text("Token counts from Claude Code, Codex CLI, Antigravity and omp logs show up here after your first session.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 6)
            } else {
                let palette = SpendPalette(style: colors, providers: summary.providers)
                let activeProviders = summary.providers.filter { summary.total(for: $0, byCost: summary.leadsWithCost) > 0 }
                if activeProviders.count > 1 {
                    ProviderShare(summary: summary, providers: activeProviders, palette: palette).padding(.top, 10)
                }
                switch style {
                case .ledger: SpendLedger(summary: summary, range: range, breakdown: $breakdown, lists: lists, palette: palette)
                case .calendar: SpendCalendar(summary: summary, range: range, breakdown: $breakdown, lists: lists, palette: palette)
                }
            }
        }
    }

    @ViewBuilder
    private var totals: some View {
        if isLoading {
            EmptyView()
        } else if !summary.hasChartUsage {
            Text("No usage \(range.inPhrase)").font(.system(size: 12.5)).foregroundStyle(.secondary)
        } else {
            let byValue = summary.unit == .value
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text(byValue ? Format.dollars(summary.cost) : Format.tokens(summary.tokens.total))
                    .font(.system(size: 22, weight: .bold))
                    .tracking(-0.5)
                    .contentTransition(.numericText(value: byValue ? summary.cost : Double(summary.tokens.total)))
                Text(byValue ? "API VALUE" : "TOKENS")
                    .font(.system(size: 9.5, weight: .semibold))
                    .tracking(0.6)
                    .foregroundStyle(.tertiary)
            }
            .monospacedDigit()
            .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: byValue ? summary.cost : Double(summary.tokens.total))
            .help(costNote)
            .accessibilityElement(children: .combine)
        }
    }

    private var costNote: String {
        var note = "\(Format.tokens(summary.tokens.total)) tokens, worth \(Format.usd(summary.cost)) at API list rates (LiteLLM). "
            + "Subscriptions bill differently."
        if !summary.sources.isEmpty { note += " From \(summary.sources.map(\.source.displayName).formatted())." }
        if summary.hasUnpriced { note += " Some models have no list price and count as $0." }
        return note
    }
}

// MARK: Ledger

/// One column per day stacked by provider, scaled to the busiest day, with the daily average dashed across;
/// a date axis that turns into the hovered day's numbers, and the range's token mix under it.
private struct SpendLedger: View {
    let summary: SpendSummary
    let range: SpendRange
    @Binding var breakdown: SpendBreakdown
    let lists: [SpendBreakdown]
    let palette: SpendPalette

    var body: some View {
        // Dollars, like the headline; tokens when they lead, or when no model in the chart has a price.
        let byCost = summary.chartsByCost
        let values = summary.days.map { $0.value(byCost: byCost) }
        let peak = max(values.max() ?? 0, .leastNonzeroMagnitude)
        let average = values.reduce(0, +) / Double(max(summary.days.count, 1))
        let spacing: CGFloat = summary.days.count > 14 ? 2 : 4

        VStack(alignment: .leading, spacing: 0) {
            let amount: (Double) -> String = byCost ? Format.dollars : { Format.tokens(Int($0)) }
            let avgPrefix = summary.days.count > range.dayCount ? "\(summary.days.count)d avg" : "avg"
            let full = "\(avgPrefix) \(amount(average))/day · peak \(amount(peak))"
            HStack(spacing: 5) {
                HorizontalRule()
                    .stroke(Color.primary.opacity(0.4), style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
                    .frame(width: 12, height: 1)
                    .accessibilityHidden(true)
                Text(full)
                Spacer(minLength: 0)
            }
            .help((summary.days.count > range.dayCount ? "Over the last \(summary.days.count) days: " : "Over the \(range.phrase): ") + full)
            .font(.system(size: 10.5))
            .foregroundStyle(.tertiary)
            .lineLimit(1)
            .frame(height: 14)
            .padding(.top, 8)

            LedgerChartBlock(summary: summary, range: range, palette: palette, byCost: byCost,
                             values: values, peak: peak, average: average, spacing: spacing)

            Group {
                if summary.tokens.total > 0 {
                    // Whichever figure the headline doesn't show leads the mix.
                    let total = summary.unit == .tokens && summary.cost > 0
                        ? Text("\(emphasis(Format.dollars(summary.cost))) API value")
                        : Text("\(emphasis(Format.tokens(summary.tokens.total))) tokens")
                    Text("\(total) · \(emphasis(share(summary.tokens.cacheRead, of: summary.tokens.total))) cache reads · \(emphasis(Format.tokens(summary.tokens.output))) output")
                        .help(mixNote(summary.tokens))
                } else {
                    Text("No usage \(range.inPhrase) yet")
                }
            }
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .padding(.top, 9)

            if !summary.models.isEmpty, !lists.isEmpty {
                BreakdownRows(summary: summary, breakdown: $breakdown, lists: lists, palette: palette).padding(.top, 8)
            }
        }
        .monospacedDigit()
    }
}

/// Owns the hovered day state so scrubbing across bars only updates the chart and axis readout,
/// never re-evaluating the token mix or breakdown rows below.
private struct LedgerChartBlock: View {
    let summary: SpendSummary
    let range: SpendRange
    let palette: SpendPalette
    let byCost: Bool
    let values: [Double]
    let peak: Double
    let average: Double
    let spacing: CGFloat

    @State private var hoveredIndex: Int?
    @State private var chartWidth: CGFloat = 1
    @Environment(\.chartFill) private var fill
    @Environment(\.revealDelay) private var base
    @Environment(\.panelRevealed) private var revealed
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let chartHeight: CGFloat = 52

    var body: some View {
        // Columns grow from the baseline left to right, the whole sweep within a quarter second.
        let stagger = min(0.015, 0.25 / Double(max(summary.days.count, 1)))
        VStack(alignment: .leading, spacing: 0) {
            Revealing { grown in
                if fill == .dither {
                    ditherChart(grown: grown, stagger: stagger)
                } else {
                    solidChart(grown: grown, stagger: stagger)
                }
            }
            .frame(height: Self.chartHeight)
            .overlay(alignment: .top) {
                HorizontalRule()
                    .stroke(Color.primary.opacity(0.4), style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
                    .frame(height: 1)
                    .offset(y: Self.chartHeight * (1 - average / peak) - 0.5)
                    .animation(reduceMotion ? nil : .smooth(duration: 0.35), value: average / peak)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .padding(.top, 6)

            axis
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
                .frame(height: 12)
                .padding(.top, 5)
        }
        .onChange(of: summary.days.count) { hoveredIndex = nil }
        .onChange(of: range) { hoveredIndex = nil }
        .onChange(of: revealed) { _, isRevealed in if !isRevealed { hoveredIndex = nil } }
    }

    private func ditherChart(grown: Bool, stagger: Double) -> some View {
        let columns = summary.days.enumerated().map { index, day in
            DitherLedgerChart.Column(
                slices: day.segments(summary.providers, byCost: byCost).reversed(),
                seed: index)
        }
        let colors = Dictionary(uniqueKeysWithValues: summary.providers.map { ($0, palette.color(for: $0)) })
        let heights = DoubleArrayVector(values.map { Double(Self.chartHeight) * $0 / peak })
        let opacities = DoubleArrayVector(summary.days.map { $0.inRange ? 1.0 : 0.55 })
        let totalDuration = Motion.drawDuration + stagger * Double(max(summary.days.count - 1, 0))
        let waveAnim: Animation? = reduceMotion ? nil : (grown ? .linear(duration: totalDuration).delay(base + 0.05) : Motion.exit)

        return DitherLedgerChart(
            columns: columns,
            colors: colors,
            spacing: spacing,
            wave: grown || reduceMotion ? 1 : 0,
            closing: !grown,
            stagger: stagger,
            heights: heights,
            opacities: opacities,
            highlighted: hoveredIndex)
            .animation(waveAnim, value: grown)
            .animation(reduceMotion ? nil : .smooth(duration: 0.35), value: range)
            .contentShape(Rectangle())
            .onGeometryChange(for: CGFloat.self, of: \.size.width) { chartWidth = max($0, 1) }
            .onContinuousHover { phase in
                switch phase {
                case .active(let point):
                    let count = summary.days.count
                    guard count > 0 else { hoveredIndex = nil; return }
                    let raw = Int(floor(point.x / chartWidth * CGFloat(count)))
                    let clamped = min(max(raw, 0), count - 1)
                    if hoveredIndex != clamped { hoveredIndex = clamped }
                case .ended:
                    if hoveredIndex != nil { hoveredIndex = nil }
                }
            }
            .accessibilityChildren {
                HStack(spacing: spacing) {
                    ForEach(summary.days) { day in
                        Color.clear
                            .accessibilityElement()
                            .accessibilityLabel(day.readout(byCost: byCost))
                    }
                }
            }
    }

    private func solidChart(grown: Bool, stagger: Double) -> some View {
        HStack(alignment: .bottom, spacing: spacing) {
            ForEach(Array(summary.days.enumerated()), id: \.element.id) { index, day in
                let isDimmed = hoveredIndex != nil && hoveredIndex != index
                let hasUnpricedTokens = byCost && day.cost <= 0 && day.tokens > 0
                SolidDayBar(segments: day.segments(summary.providers, byCost: byCost), palette: palette,
                            height: Self.chartHeight * values[index] / peak,
                            progress: grown || reduceMotion ? 1 : 0,
                            hasUnpricedTokens: hasUnpricedTokens)
                    .animation(reduceMotion ? nil : Motion.curve(grown, Motion.draw, delay: base + 0.05 + stagger * Double(index)), value: grown)
                    .animation(reduceMotion ? nil : .smooth(duration: 0.35), value: range)
                    .frame(maxWidth: .infinity, maxHeight: Self.chartHeight, alignment: .bottom)
                    .opacity((day.inRange ? 1 : 0.55) * (isDimmed ? 0.45 : 1))
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: isDimmed)
                    .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: day.inRange)
                    .contentShape(Rectangle())
                    .onHover { inside in
                        if inside { hoveredIndex = index } else if hoveredIndex == index { hoveredIndex = nil }
                    }
                    .accessibilityElement()
                    .accessibilityLabel(day.readout(byCost: byCost))
            }
        }
    }

    @ViewBuilder
    private var axis: some View {
        if let index = hoveredIndex, index < summary.days.count {
            Text(summary.days[index].readout(byCost: byCost)).foregroundStyle(.secondary).frame(maxWidth: .infinity)
        } else if summary.days.count > 7, let first = summary.days.first {
            HStack {
                Text(first.shortDate)
                Spacer()
                Text(summary.days[summary.days.count / 2].shortDate)
                Spacer()
                Text("Today")
            }
        } else {
            HStack(spacing: spacing) {
                ForEach(summary.days) { day in
                    Text(day.weekdayNarrow)
                        .fontWeight(day.isToday ? .semibold : .regular)
                        .foregroundStyle(day.isToday ? .secondary : .tertiary)
                        .frame(maxWidth: .infinity)
                }
            }
        }
    }
}

/// A solid-mode day column, stacked by provider; empty days keep a baseline stub so the timeline stays readable,
/// and days with only unpriced tokens show a taller muted stub so they stay distinct from zero-usage days.
private struct SolidDayBar: View {
    /// Provider slices, top of the stack first, with their share of the column.
    let segments: [(provider: ProviderID, share: Double)]
    let palette: SpendPalette
    let height: CGFloat
    /// 0 folds the column to its baseline, 1 draws it at full height.
    let progress: CGFloat
    var hasUnpricedTokens = false

    var body: some View {
        if height < 1 || segments.isEmpty {
            if hasUnpricedTokens {
                Capsule().fill(Color.primary.opacity(0.35)).frame(height: 4).opacity(progress)
            } else {
                Capsule().fill(Theme.track).frame(height: 2).opacity(progress)
            }
        } else {
            let slit: CGFloat = segments.count > 1 && height >= CGFloat(segments.count) * 4 ? 1 : 0
            let inner = height - slit * CGFloat(segments.count - 1)
            VStack(spacing: slit) {
                ForEach(segments, id: \.provider) { segment in
                    Rectangle()
                        .fill(palette.color(for: segment.provider))
                        .frame(height: inner * segment.share * progress)
                }
            }
            .clipShape(UnevenRoundedRectangle(topLeadingRadius: 4, topTrailingRadius: 4))
        }
    }
}

private struct HorizontalRule: Shape {
    func path(in rect: CGRect) -> Path {
        Path { path in
            path.move(to: CGPoint(x: rect.minX, y: rect.midY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
        }
    }
}

// MARK: Calendar

/// Weeks by weekday, each day shaded by its cost (or tokens, as the ledger sizes its bars), with each week's
/// in-range total on the right. Days outside the range stay gray for context.
private struct SpendCalendar: View {
    let summary: SpendSummary
    let range: SpendRange
    @Binding var breakdown: SpendBreakdown
    let lists: [SpendBreakdown]
    let palette: SpendPalette

    fileprivate enum Slot {
        case empty, future, day(DaySpend)
    }

    fileprivate struct Week: Identifiable {
        let start: Date
        let label: String
        let slots: [Slot]
        let hasInRange: Bool
        let inRangeTokens: Int
        let inRangeCost: Double
        var id: Date { start }
    }

    private struct WeeksKey: Equatable {
        let first: Date?
        let last: Date?
        let count: Int
        let tokens: Int
        let cost: Double
        let range: SpendRange
    }

    @State private var cachedWeeks: [Week] = []
    @State private var cachedKey: WeeksKey?

    private var weeksKey: WeeksKey {
        WeeksKey(first: summary.days.first?.day, last: summary.days.last?.day,
                 count: summary.days.count, tokens: summary.tokens.total, cost: summary.cost, range: range)
    }

    var body: some View {
        let weeks = cachedKey == weeksKey ? cachedWeeks : Self.buildWeeks(days: summary.days)
        let byCost = summary.chartsByCost
        let peak = max(summary.days.map { $0.value(byCost: byCost) }.max() ?? 0, .leastNonzeroMagnitude)
        let cellHeight: CGFloat = weeks.count > 2 ? 14 : 20

        VStack(alignment: .leading, spacing: 3) {
            CalendarGridBlock(summary: summary, range: range, palette: palette, weeks: weeks,
                              byCost: byCost, peak: peak, cellHeight: cellHeight)

            if !summary.models.isEmpty, !lists.isEmpty {
                BreakdownRows(summary: summary, breakdown: $breakdown, lists: lists, palette: palette).padding(.top, 8)
            }
            if summary.tokens.total > 0 {
                chips.padding(.top, 7)
            }
        }
        .padding(.top, 10)
        .monospacedDigit()
        .onAppear { refreshWeeksCache() }
        .onChange(of: weeksKey) { refreshWeeksCache() }
    }

    private func refreshWeeksCache() {
        let key = weeksKey
        guard cachedKey != key else { return }
        cachedWeeks = Self.buildWeeks(days: summary.days)
        cachedKey = key
    }

    private var chips: some View {
        let tokens = summary.tokens
        return HStack(spacing: 6) {
            chip(Format.tokens(tokens.output), "out", color: palette.output,
                 help: "Output tokens", spoken: "Output tokens: \(Format.tokens(tokens.output))")
            chip(Format.tokens(tokens.input), "in", color: palette.input,
                 help: "Fresh input tokens", spoken: "Fresh input tokens: \(Format.tokens(tokens.input))")
            chip(share(tokens.cacheRead, of: tokens.total), "cache hits", color: palette.cacheHits,
                 help: "Cache read \(Format.tokens(tokens.cacheRead)) · cache write \(Format.tokens(tokens.cacheWrite)) "
                     + "(\(share(tokens.cacheWrite, of: tokens.total)))",
                 spoken: "Cache hit rate: \(share(tokens.cacheRead, of: tokens.total))")
        }
    }

    private func chip(_ value: String, _ label: String, color: Color, help: String, spoken: String) -> some View {
        HStack(spacing: 5) {
            Dot(color: color, size: 6)
            Text("\(emphasis(value, weight: .semibold)) \(label)")
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 7)
        .frame(height: 20)
        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.fill1))
        .help(help)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
    }

    /// Whole weeks from the one holding the first charted day through the current one, in the
    /// locale's week order. Slots before the chart are empty; days after today are outlined.
    private static func buildWeeks(days: [DaySpend]) -> [Week] {
        let calendar = Calendar.current
        guard let first = days.first?.day, let last = days.last?.day,
              var start = calendar.dateInterval(of: .weekOfYear, for: first)?.start else { return [] }
        let byDay = Dictionary(days.map { ($0.day, $0) }, uniquingKeysWith: { first, _ in first })
        var weeks: [Week] = []
        while start <= last {
            var hasInRange = false
            var inRangeTokens = 0
            var inRangeCost = 0.0
            let slots = (0..<7).map { offset -> Slot in
                let date = calendar.date(byAdding: .day, value: offset, to: start)!
                if let day = byDay[date] {
                    if day.inRange {
                        hasInRange = true
                        inRangeTokens += day.tokens
                        inRangeCost += day.cost
                    }
                    return .day(day)
                }
                return date > last ? .future : .empty
            }
            let label = start.formatted(.dateTime.month(.abbreviated).day())
            weeks.append(Week(start: start, label: label, slots: slots, hasInRange: hasInRange,
                              inRangeTokens: inRangeTokens, inRangeCost: inRangeCost))
            start = calendar.date(byAdding: .weekOfYear, value: 1, to: start)!
        }
        return weeks
    }
}

/// Owns the hovered calendar day so scrubbing across cells never recomputes `weeks()`, `BreakdownRows`, or `chips`.
private struct CalendarGridBlock: View {
    let summary: SpendSummary
    let range: SpendRange
    let palette: SpendPalette
    let weeks: [SpendCalendar.Week]
    let byCost: Bool
    let peak: Double
    let cellHeight: CGFloat

    @State private var hovered: Date?
    @Environment(\.revealDelay) private var base
    @Environment(\.panelRevealed) private var revealed
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let labelWidth: CGFloat = 40
    private static let cellWidth: CGFloat = 19
    private static let cellSpacing: CGFloat = 3

    var body: some View {
        Revealing { grown in
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 0) {
                    Color.clear.frame(width: Self.labelWidth, height: 1)
                    HStack(spacing: Self.cellSpacing) {
                        ForEach(Array(weekdayLetters.enumerated()), id: \.offset) { _, letter in
                            Text(letter).frame(width: Self.cellWidth)
                        }
                    }
                }
                .font(.system(size: 9.5))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)

                ForEach(Array(weeks.enumerated()), id: \.element.id) { index, week in
                    weekRow(week, index: index, grown: grown)
                }

                readout.padding(.top, 2)
            }
        }
        .onChange(of: range) { hovered = nil }
        .onChange(of: revealed) { _, isRevealed in if !isRevealed { hovered = nil } }
    }

    /// Cells pop in along a diagonal wave from the first week's first day.
    private func weekRow(_ week: SpendCalendar.Week, index: Int, grown: Bool) -> some View {
        HStack(spacing: 0) {
            Text(week.label)
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .frame(width: Self.labelWidth, alignment: .leading)
            HStack(spacing: Self.cellSpacing) {
                ForEach(Array(week.slots.enumerated()), id: \.offset) { offset, slot in
                    cell(slot)
                        .frame(width: Self.cellWidth, height: cellHeight)
                        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: range)
                        .scaleEffect(grown || reduceMotion ? 1 : 0.4)
                        .opacity(grown ? 1 : 0)
                        .animation(reduceMotion ? nil : Motion.curve(grown, Motion.enter, delay: base + 0.04 + 0.025 * Double(index + offset)),
                                   value: grown)
                }
            }
            Spacer(minLength: 4)
            if week.hasInRange {
                let lead = byCost ? week.inRangeCost > 0 : week.inRangeTokens > 0
                let figures = SpendText.figures(tokens: week.inRangeTokens, cost: week.inRangeCost, byCost: byCost)
                // The lead figure sits in the lead column, under the list rows'.
                HStack(spacing: 8) {
                    Text(figures.other)
                        .foregroundStyle(.secondary)
                        .frame(width: SpendColumn.other, alignment: .trailing)
                    Text(figures.lead)
                        .fontWeight(lead ? .semibold : .regular)
                        .frame(width: SpendColumn.lead, alignment: .trailing)
                }
                .font(.system(size: 11.5))
                .opacity(lead ? 1 : 0.45)
            }
        }
    }

    @ViewBuilder
    private func cell(_ slot: SpendCalendar.Slot) -> some View {
        let shape = RoundedRectangle(cornerRadius: 4)
        switch slot {
        case .empty:
            Color.clear
        case .future:
            shape.strokeBorder(Theme.hair, lineWidth: 0.5)
        case .day(let day):
            let value = day.value(byCost: byCost)
            let intensity = value > 0 ? 0.22 + 0.78 * pow(value / peak, 0.7) : 0
            let segments = day.segments(summary.providers, byCost: byCost)
            let slit = segments.count > 1 ? palette.slit : 0
            let inner = cellHeight - slit * CGFloat(segments.count - 1)
            let isHovered = hovered == day.id
            let isDimmed = hovered != nil && !isHovered
            let hasUnpricedTokens = byCost && day.cost <= 0 && day.tokens > 0
            VStack(spacing: slit) {
                ForEach(segments, id: \.provider) { segment in
                    Rectangle()
                        .fill(day.inRange ? palette.color(for: segment.provider) : Color.primary)
                        .opacity(day.inRange ? intensity : intensity * 0.45)
                        .frame(height: inner * segment.share)
                }
            }
            .frame(maxHeight: .infinity, alignment: .bottom)
            .background(hasUnpricedTokens ? Color.primary.opacity(0.22) : Theme.track)
            .clipShape(shape)
            .overlay {
                if isHovered {
                    shape.strokeBorder(Color.primary.opacity(0.75), lineWidth: 1.25)
                } else if day.isToday {
                    shape.strokeBorder(Color.primary.opacity(0.55), lineWidth: 1)
                }
            }
            .opacity(isDimmed ? 0.55 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: isHovered)
            .contentShape(shape)
            .onHover { inside in
                if inside { hovered = day.id } else if hovered == day.id { hovered = nil }
            }
            .accessibilityElement()
            .accessibilityLabel(day.readout(byCost: byCost))
        }
    }

    private var readout: some View {
        func amounts(tokens: Int, cost: Double) -> String { SpendText.amounts(tokens: tokens, cost: cost, byCost: byCost) }
        return Group {
            if let hovered, let day = summary.days.first(where: { $0.id == hovered }) {
                Text(day.readout(byCost: byCost)).foregroundStyle(.secondary)
            } else if range == .today {
                let prior = summary.days.filter { !$0.inRange }
                Text("Prior \(prior.count) days, in gray · "
                    + amounts(tokens: prior.reduce(0) { $0 + $1.tokens }, cost: prior.reduce(0) { $0 + $1.cost }))
            } else if let peak = summary.days.filter(\.inRange).max(by: { $0.value(byCost: byCost) < $1.value(byCost: byCost) }),
                      peak.value(byCost: byCost) > 0 {
                Text("Peak \(peak.dayLabel) · \(amounts(tokens: peak.tokens, cost: peak.cost))")
            } else {
                Text("No usage \(range.inPhrase) yet")
            }
        }
        .font(.system(size: 10.5))
        .foregroundStyle(.tertiary)
    }

    private var weekdayLetters: [String] {
        let calendar = Calendar.current
        let symbols = calendar.veryShortStandaloneWeekdaySymbols
        return (0..<7).map { symbols[(calendar.firstWeekday - 1 + $0) % 7] }
    }
}

// MARK: Shared

/// Widths shared by list rows and the calendar's weekly totals so their numbers line up: the lead figure in
/// bold, the other unit beside it, and in rows the share between them.
private enum SpendColumn {
    static let other: CGFloat = 52
    static let share: CGFloat = 32
    static let lead: CGFloat = 72
}

private enum SpendText {
    /// "$153.62" leading "281.1M", or "281.1M" leading "$154".
    static func figures(tokens: Int, cost: Double, byCost: Bool) -> (lead: String, other: String) {
        byCost ? (Format.usd(cost), Format.tokens(tokens)) : (Format.tokens(tokens), Format.dollars(cost))
    }

    /// "$105.77 · 281.1M tokens", or tokens first when they lead.
    static func amounts(tokens: Int, cost: Double, byCost: Bool) -> String {
        byCost ? "\(Format.usd(cost)) · \(Format.tokens(tokens)) tokens" : "\(Format.tokens(tokens)) tokens · \(Format.usd(cost))"
    }
}

/// Fills for the spend charts' provider stacks and legend, and the calendar's token-mix dots.
struct SpendPalette {
    let style: SpendColors
    /// Providers in the chart, bottom of the stack first.
    let providers: [ProviderID]

    /// Gray steps by stack position for one to four providers, spread as far apart as the count allows.
    static let grays: [[Double]] = [[0.8], [0.8, 0.38], [0.85, 0.55, 0.3], [0.85, 0.62, 0.42, 0.24]]

    func color(for provider: ProviderID) -> Color {
        guard style == .graphite else { return Theme.color(for: provider, in: style) }
        let steps = Self.grays[min(max(providers.count, 1), Self.grays.count) - 1]
        return Color.primary.opacity(steps[min(providers.firstIndex(of: provider) ?? 0, steps.count - 1)])
    }

    var output: Color { style == .graphite ? Color.primary.opacity(0.8) : Theme.s2 }
    var input: Color { style == .graphite ? Color.primary.opacity(0.5) : Theme.s1 }
    var cacheHits: Color { style == .graphite ? Color.primary.opacity(0.28) : Theme.s3 }

    /// Gray slices are parted by a hairline so neighboring steps still read as separate providers.
    var slit: CGFloat { style == .graphite ? 1 : 0 }
}

/// Top models, projects or sources for the range, ranked by the lead figure (dollars or tokens), each with the
/// other figure, its share of the range and a bar that long under it.
private struct BreakdownRows: View {
    let summary: SpendSummary
    @Binding var breakdown: SpendBreakdown
    /// The lists turned on in Settings, in tab order; never empty.
    let lists: [SpendBreakdown]
    let palette: SpendPalette
    @Environment(\.appSettings) private var settings

    /// Bars for rows that belong to no single provider.
    private static let neutral = Color.primary.opacity(0.4)

    var body: some View {
        // The last pick may have been turned off since; then the first list still on.
        let shown = lists.contains(breakdown) ? breakdown : lists[0]
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 14) {
                ForEach(lists, id: \.self) { tab in
                    let selected = tab == shown
                    Button { breakdown = tab } label: {
                        // Sized for the bold label, so the tabs don't shift as the selection moves.
                        Text(tab.label).fontWeight(.semibold).hidden()
                            .overlay(alignment: .leading) { Text(tab.label).fontWeight(selected ? .semibold : .regular) }
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .pointingHand()
                    .foregroundStyle(selected ? .primary : .tertiary)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .font(.system(size: 12))
            .frame(height: 22)
            VStack(spacing: 0) {
                switch shown {
                case .models:
                    let hasOverflow = summary.models.count > 5
                    let leading = hasOverflow ? Array(summary.models.prefix(4)) : summary.models
                    ForEach(Array(leading.enumerated()), id: \.element.id) { index, model in
                        BreakdownRow(name: model.displayName, tokens: model.tokens.total, cost: model.cost,
                                     fraction: fraction(tokens: model.tokens.total, cost: model.cost),
                                     byCost: summary.leadsWithCost, help: model.helpText,
                                     bar: palette.color(for: model.provider)) {
                            ProviderLogo(provider: model.provider, size: 12)
                        }
                        .reveal(after: Self.rowDelay(index))
                    }
                    if hasOverflow {
                        let rest = summary.models.dropFirst(4)
                        let restTokens = rest.reduce(0) { $0 + $1.tokens.total }
                        let restCost = rest.reduce(0) { $0 + $1.cost }
                        let restNames = rest.map(\.displayName).joined(separator: ", ")
                        BreakdownRow(name: "Other (\(rest.count))", tokens: restTokens, cost: restCost,
                                     fraction: fraction(tokens: restTokens, cost: restCost),
                                     byCost: summary.leadsWithCost, help: restNames,
                                     bar: Self.neutral) {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                        .reveal(after: Self.rowDelay(leading.count))
                    }
                case .projects:
                    ForEach(Array(summary.projects.enumerated()), id: \.element.id) { index, project in
                        BreakdownRow(name: project.name, tokens: project.tokens.total, cost: project.cost,
                                     fraction: fraction(tokens: project.tokens.total, cost: project.cost),
                                     byCost: summary.leadsWithCost,
                                     help: project.path.isEmpty ? "Smaller projects, temporary folders and sessions without a project folder" : project.path,
                                     bar: Self.neutral) {
                            ProjectIcon(project: project)
                        }
                        .reveal(after: Self.rowDelay(index))
                    }
                    if let settings, !settings.readProtectedFolders, !settings.logoHintDismissed,
                       summary.projects.contains(where: { ProjectIcons.isProtected($0.path) }) {
                        LogoHint(settings: settings)
                            .reveal(after: Self.rowDelay(summary.projects.count))
                    }
                case .sources:
                    ForEach(Array(summary.sources.enumerated()), id: \.element.id) { index, source in
                        let provider = source.source.provider
                        BreakdownRow(name: source.source.displayName, tokens: source.tokens.total, cost: source.cost,
                                     fraction: fraction(tokens: source.tokens.total, cost: source.cost),
                                     byCost: summary.leadsWithCost, help: source.source.displayName,
                                     bar: provider.map(palette.color) ?? Self.neutral) {
                            if let provider {
                                ProviderLogo(provider: provider, size: 12)
                            } else {
                                Image(systemName: "terminal").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                            }
                        }
                        .reveal(after: Self.rowDelay(index))
                    }
                }
            }
        }
        .monospacedDigit()
    }

    /// Rows follow the chart above them, one after another.
    private static func rowDelay(_ index: Int) -> Double { 0.1 + 0.03 * Double(index) }

    /// Share of the range in the lead figure.
    private func fraction(tokens: Int, cost: Double) -> Double {
        summary.leadsWithCost ? cost / summary.cost : Double(tokens) / Double(max(summary.tokens.total, 1))
    }
}

/// One ranked breakdown row with its own hover state so sliding one label never re-evaluates sibling rows.
private struct BreakdownRow<Icon: View>: View {
    let name: String
    let tokens: Int
    let cost: Double
    let fraction: Double
    let byCost: Bool
    let help: String
    let bar: Color
    @ViewBuilder let icon: () -> Icon

    @State private var hovering = false
    @Environment(\.panelRevealed) private var revealed
    @Environment(\.chartFill) private var fill
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let figures = SpendText.figures(tokens: tokens, cost: cost, byCost: byCost)
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                icon()
                    .frame(width: 14)
                SlidingLabel(text: name, sliding: hovering && revealed)
                    .fontWeight(.medium)
                Spacer(minLength: 6)
                HStack(spacing: 0) {
                    Text(figures.other)
                        .foregroundStyle(.secondary)
                        .frame(width: SpendColumn.other, alignment: .trailing)
                    Text(fraction > 0 && fraction < 0.01 ? "<1%" : Format.percent(fraction * 100))
                        .foregroundStyle(.tertiary)
                        .frame(width: SpendColumn.share, alignment: .trailing)
                }
                .font(.system(size: 11.5))
                Text(figures.lead)
                    .fontWeight(.semibold)
                    .frame(width: SpendColumn.lead, alignment: .trailing)
            }
            .frame(height: 21)
            if fill == .dither {
                DitherLine(fraction: fraction, color: bar)
                    .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: fraction)
            } else {
                RoundedRectangle(cornerRadius: 1)
                    .fill(bar)
                    .frame(height: 2)
                    .scaleEffect(x: min(max(fraction, 0), 1), anchor: .leading)
                    .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: fraction)
            }
        }
        .font(.system(size: 12.5))
        .frame(height: 26, alignment: .top)
        .contentShape(.rect)
        .onHover { hovering = $0 }
        .onChange(of: revealed) { _, isRevealed in if !isRevealed { hovering = false } }
        .help(help)
        .accessibilityElement(children: .combine)
    }
}

private extension LocalSource {
    /// The provider whose models the tool runs; nil for omp, which runs any.
    var provider: ProviderID? {
        switch self {
        case .claudeCode: .claude
        case .codexCLI: .codex
        case .antigravity: .antigravity
        case .omp: nil
        }
    }
}

/// Offered under the projects while some are in folders macOS guards and reading them is off. Turning
/// it on here is what sets off macOS's permission prompt; the panel never does on its own.
private struct LogoHint: View {
    let settings: AppSettings

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 8) {
            Button {
                settings.readProtectedFolders = true
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "folder")
                        .font(.system(size: 9, weight: .semibold))
                        .frame(width: 14)
                    Text("Read projects in Documents & Desktop")
                }
                .contentShape(.rect)
            }
            .foregroundStyle(.secondary)
            .pointingHand()
            .help("Show each project's logo and count subfolders and worktrees toward their repository. macOS asks for access to these folders first.")
            Spacer(minLength: 6)
            Button {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { settings.logoHintDismissed = true }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .frame(width: 16, height: 16)
                    .contentShape(.rect)
            }
            .foregroundStyle(.tertiary)
            .pointingHand()
            .help("Hide. This can be turned on in Settings.")
            .accessibilityLabel("Dismiss")
        }
        .buttonStyle(.plain)
        .font(.system(size: 11.5))
        .frame(height: 22)
        .transition(.opacity)
    }
}

/// The range's lead figure by provider: computes totals and slices once, then hands them to
/// `ProviderShareContent` so hover scrubbing never recomputes totals or accessibility text.
private struct ProviderShare: View {
    let summary: SpendSummary
    let providers: [ProviderID]
    let palette: SpendPalette

    static let ditherHeight: CGFloat = 32

    var body: some View {
        let byCost = summary.leadsWithCost
        let totals = providers.map { (provider: $0, value: summary.total(for: $0, byCost: byCost)) }
        let sum = max(totals.reduce(0) { $0 + $1.value }, .leastNonzeroMagnitude)
        let slices = totals.map { (provider: $0.provider, share: $0.value / sum) }
        let shares = ProviderShares(Dictionary(uniqueKeysWithValues: slices.map { ($0.provider, $0.share) }))
        let colors = Dictionary(uniqueKeysWithValues: ProviderID.allCases.map { ($0, palette.color(for: $0)) })
        ProviderShareContent(totals: totals, slices: slices, shares: shares, colors: colors, palette: palette, byCost: byCost)
    }
}

private struct ProviderShareContent: View {
    let totals: [(provider: ProviderID, value: Double)]
    let slices: [(provider: ProviderID, share: Double)]
    let shares: ProviderShares
    let colors: [ProviderID: Color]
    let palette: SpendPalette
    let byCost: Bool

    @State private var hovered: ProviderID?
    @State private var width: CGFloat = 1
    @Environment(\.chartFill) private var fill
    @Environment(\.revealDelay) private var base
    @Environment(\.panelRevealed) private var revealed
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Revealing { shown in
                bar(shown: shown)
            }
            .frame(height: fill == .dither ? ProviderShare.ditherHeight : 8)
            .contentShape(.rect)
            .onGeometryChange(for: CGFloat.self, of: \.size.width) { width = max($0, 1) }
            .onContinuousHover { phase in
                switch phase {
                case .active(let point):
                    let ratio = min(max(point.x / width, 0), 1)
                    var edge = 0.0
                    let next = slices.first { slice in
                        edge += slice.share
                        return ratio <= edge
                    }?.provider ?? slices.last?.provider
                    if hovered != next { hovered = next }
                case .ended:
                    if hovered != nil { hovered = nil }
                }
            }
            legend
        }
        .onChange(of: revealed) { _, isRevealed in if !isRevealed { hovered = nil } }
        .onChange(of: totals.map(\.provider)) { hovered = nil }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(totals.map { "\($0.provider.displayName) \(figure($0.value))" }.joined(separator: ", "))
    }

    @ViewBuilder
    private func bar(shown: Bool) -> some View {
        let progress: Double = shown || reduceMotion ? 1 : 0
        if fill == .dither {
            // The texture drifts while the panel is open.
            TimelineView(.animation(minimumInterval: 1 / 12, paused: !revealed || reduceMotion)) { timeline in
                DitherShareBar(shares: shares, colors: colors, progress: progress, highlighted: hovered,
                               t: Dither.time(timeline.date), live: revealed && !reduceMotion)
                    .animation(reduceMotion ? nil : Motion.curve(shown, Motion.draw, delay: base + 0.05), value: shown)
                    .animation(reduceMotion ? nil : .smooth(duration: 0.4), value: shares)
            }
        } else {
            SolidShareBar(shares: shares, colors: colors, progress: progress, highlighted: hovered)
                .animation(reduceMotion ? nil : Motion.curve(shown, Motion.draw, delay: base + 0.05), value: shown)
                .animation(reduceMotion ? nil : .smooth(duration: 0.4), value: shares)
        }
    }

    /// Two providers to a row, each with its color in the bar, its logo and its figure at the end.
    private var legend: some View {
        let rows = stride(from: 0, to: totals.count, by: 2).map { Array(totals[$0..<min($0 + 2, totals.count)]) }
        return Grid(horizontalSpacing: 8, verticalSpacing: 0) {
            ForEach(rows.indices, id: \.self) { row in
                GridRow {
                    ForEach(rows[row], id: \.provider) { item in
                        // Tight spacing: with the swatch, "Antigravity" and a 6-char figure still fit half the panel.
                        HStack(spacing: 5) {
                            HStack(spacing: 4) {
                                RoundedRectangle(cornerRadius: 2)
                                    .fill(palette.color(for: item.provider))
                                    .frame(width: 7, height: 7)
                                ProviderLogo(provider: item.provider, size: 12).frame(width: 12)
                            }
                            Text(item.provider.displayName).fontWeight(.medium).lineLimit(1)
                            Spacer(minLength: 2)
                            Text(figure(item.value))
                                .foregroundStyle(.secondary)
                                .fixedSize()
                                .contentTransition(.numericText(value: item.value))
                                .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: item.value)
                        }
                        .padding(.horizontal, 4)
                        .frame(height: 24)
                        .background(RoundedRectangle(cornerRadius: 6).fill(hovered == item.provider ? Theme.fill1 : .clear))
                        .opacity(hovered == nil || hovered == item.provider ? 1 : 0.45)
                        .contentShape(.rect)
                        .onHover { inside in
                            if inside { hovered = item.provider } else if hovered == item.provider { hovered = nil }
                        }
                    }
                    if rows[row].count == 1 { Color.clear.gridCellUnsizedAxes([.horizontal, .vertical]) }
                }
            }
        }
        .font(.system(size: 12))
        .monospacedDigit()
        .padding(.horizontal, -4)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: hovered)
    }

    private func figure(_ value: Double) -> String {
        byCost ? Format.dollars(value) : Format.tokens(Int(value))
    }
}

/// The spend bar in flat color: a capsule split into provider slices that grow in from the leading edge.
private struct SolidShareBar: View, Animatable {
    var shares: ProviderShares
    let colors: [ProviderID: Color]
    var progress: Double
    let highlighted: ProviderID?

    var animatableData: AnimatablePair<Double, ProviderShares> {
        get { AnimatablePair(progress, shares) }
        set {
            progress = newValue.first
            shares = newValue.second
        }
    }

    var body: some View {
        Canvas { context, size in
            var context = context
            context.clip(to: Capsule().path(in: CGRect(origin: .zero, size: size)))
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Theme.track))
            let active = ProviderID.allCases.compactMap { provider -> (provider: ProviderID, color: Color, share: Double)? in
                let share = max(shares[provider], 0)
                guard share > 0.0001, let color = colors[provider] else { return nil }
                return (provider, color, share)
            }
            let totalShare = active.reduce(0.0) { $0 + $1.share }
            guard totalShare > 0 else { return }
            var x: CGFloat = 0
            for slice in active {
                let width = size.width * (slice.share / totalShare) * progress
                let dim = highlighted == nil || highlighted == slice.provider ? 1 : 0.35
                context.fill(Path(CGRect(x: x, y: 0, width: max(width - 1, 0), height: size.height)),
                             with: .color(slice.color.opacity(dim)))
                x += width
            }
        }
    }
}

private func emphasis(_ value: String, weight: Font.Weight = .medium) -> Text {
    Text(value).foregroundStyle(.primary).fontWeight(weight)
}

private func share(_ value: Int, of total: Int) -> String {
    let percent = Double(value) / Double(max(total, 1)) * 100
    return value > 0 && percent < 1 ? "<1%" : "\(Int(percent.rounded()))%"
}

/// Every token count with its share, for the mix tooltip.
private func mixNote(_ tokens: TokenCounts) -> String {
    [("Input", tokens.input), ("Output", tokens.output), ("Cache read", tokens.cacheRead), ("Cache write", tokens.cacheWrite)]
        .map { "\($0.0) \(Format.tokens($0.1)) (\(share($0.1, of: tokens.total)))" }
        .joined(separator: " · ")
}

private extension SpendSummary {
    /// A provider's in-range cost, or its tokens.
    func total(for provider: ProviderID, byCost: Bool) -> Double {
        days.filter(\.inRange).reduce(0) { sum, day in
            sum + (byCost ? day.costByProvider[provider] ?? 0 : Double(day.tokensByProvider[provider] ?? 0))
        }
    }
}

private extension SpendRange {
    /// "today", "in the last 7 days".
    var inPhrase: String { self == .today ? "today" : "in the \(phrase)" }
}

private extension DaySpend {
    func readout(byCost: Bool) -> String { "\(dayLabel) · \(SpendText.amounts(tokens: tokens, cost: cost, byCost: byCost))" }

    /// What the charts size and shade a day by: its cost, or its tokens when nothing charted has a price.
    func value(byCost: Bool) -> Double { byCost ? cost : Double(tokens) }

    /// Provider slices with their share of the day's tokens or cost, top of the stack first (providers are in
    /// fixed order, bottom first).
    func segments(_ providers: [ProviderID], byCost: Bool) -> [(provider: ProviderID, share: Double)] {
        let total = value(byCost: byCost)
        guard total > 0 else { return [] }
        return providers.reversed().compactMap { provider in
            let value = byCost ? costByProvider[provider] ?? 0 : Double(tokensByProvider[provider] ?? 0)
            return value > 0 ? (provider, value / total) : nil
        }
    }
}
