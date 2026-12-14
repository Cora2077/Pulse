import Foundation
import PulseCore
import PulseUI
import SwiftUI

// MARK: - Shared formatting

private enum PanoramaText {
    static func signedPercent(_ value: Double) -> String {
        if value == 0 { return "0.00%" }
        return String(format: "%+.2f%%", value)
    }

    static func clock(_ date: Date) -> String {
        PanoramaClock.formatter.string(from: date)
    }
}

private enum PanoramaClock {
    static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        formatter.dateFormat = "HH:mm"
        return formatter
    }()
}

// MARK: - Treemap layout

private enum PanoramaMapLayout {
    struct Slot {
        let board: PanoramaBoard
        let rect: CGRect
    }

    static func slots(boards: [PanoramaBoard], in rect: CGRect) -> [Slot] {
        guard !boards.isEmpty, rect.width > 2, rect.height > 2 else { return [] }

        // Three bands reserve enough room for both a name and a percentage.
        // A square-root scale keeps mega-cap sectors from eclipsing small ones.
        let ordered = boards.sorted { $0.turnover > $1.turnover }
        let count = ordered.count
        let rows = min(3, (count + 2) / 3)
        let largest = max(1, ordered[0].turnover)
        let weights = ordered.map { 0.45 + sqrt(max(0, $0.turnover) / largest) }
        var result: [Slot] = []
        var start = 0
        var y = rect.minY
        let total = weights.reduce(0, +)
        for row in 0..<rows {
            let end = (row + 1) * count / rows
            let sum = weights[start..<end].reduce(0, +)
            let height = rect.height * (0.5 / Double(rows) + 0.5 * sum / total)
            var x = rect.minX
            for i in start..<end {
                let width = rect.width * (0.45 / Double(end - start) + 0.55 * weights[i] / sum)
                let box = CGRect(x: x, y: y, width: width, height: height)
                result.append(Slot(board: ordered[i], rect: box.insetBy(dx: 1.2, dy: 1.2)))
                x += width
            }
            y += height
            start = end
        }
        return result
    }
}

// MARK: - Map

struct PanoramaMap: View {
    let boards: [PanoramaBoard]
    let selected: String?
    let select: (String) -> Void

    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        GeometryReader { geo in
            let slots = PanoramaMapLayout.slots(boards: boards, in: CGRect(origin: .zero, size: geo.size))
            ZStack(alignment: .topLeading) {
                if slots.isEmpty {
                    emptyState
                } else {
                    ForEach(Array(slots.enumerated()), id: \.offset) { _, slot in
                        tile(slot)
                            .frame(width: max(slot.rect.width, 1), height: max(slot.rect.height, 1))
                            .position(x: slot.rect.midX, y: slot.rect.midY)
                    }
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
    }

    private func tile(_ slot: PanoramaMapLayout.Slot) -> some View {
        let board = slot.board
        let intensity = self.intensity(board.change)
        let isSelected = selected == board.id
        return ZStack {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(tileFill(board.change))
            VStack(spacing: 2) {
                if slot.rect.height >= 26 && slot.rect.width >= 42 {
                    Text(board.name)
                        .font(.system(size: nameSize(slot.rect), weight: .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                    if slot.rect.height >= 36 {
                        Text(PanoramaText.signedPercent(board.change))
                            .font(.system(size: max(8, nameSize(slot.rect) - 1), weight: .bold))
                            .monospacedDigit()
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                } else if slot.rect.width >= 26 && slot.rect.height >= 13 {
                    Text(PanoramaText.signedPercent(board.change))
                        .font(.system(size: 8, weight: .bold))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                }
            }
            .padding(4)
            .foregroundStyle(labelColor(intensity))
        }
        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .strokeBorder(isSelected ? Color.white : Color.white.opacity(0.10),
                              lineWidth: isSelected ? 2 : 0.5)
        }
        .overlay {
            if isSelected {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(0.9), lineWidth: 1)
                    .padding(2)
            }
        }
        .shadow(color: appState.palette.color(for: board.change).opacity(isSelected ? 0.45 : 0.16),
                radius: isSelected ? 5 : 2, y: 1)
        .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        .onTapGesture { select(board.id) }
        .accessibilityLabel("\(board.name) \(PanoramaText.signedPercent(board.change))")
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    private var emptyState: some View {
        VStack(spacing: 6) {
            Image(systemName: "square.grid.2x2")
                .font(.system(size: 18, weight: .regular))
            Text("暂无板块数据")
                .font(.system(size: 11, weight: .medium))
        }
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func nameSize(_ rect: CGRect) -> CGFloat {
        min(14, max(11, min(rect.width / 5.0, rect.height / 2.6)))
    }

    private func intensity(_ change: Double) -> Double {
        min(abs(change) / 3.0, 1.0)
    }

    private func labelColor(_ intensity: Double) -> Color {
        if colorScheme == .dark { return Color.white.opacity(0.96) }
        return intensity > 0.38 ? Color.white : Color.black.opacity(0.78)
    }

    private func tileFill(_ change: Double) -> LinearGradient {
        if change == 0 {
            let gray = Color.secondary.opacity(colorScheme == .dark ? 0.24 : 0.16)
            return LinearGradient(colors: [gray, gray.opacity(0.75)],
                                  startPoint: .topLeading, endPoint: .bottomTrailing)
        }
        let strength = intensity(change)
        let base = appState.palette.color(for: change)
        let top = colorScheme == .dark ? 0.32 + 0.60 * strength : 0.23 + 0.75 * strength
        return LinearGradient(
            colors: [base.opacity(min(top + 0.12, 1.0)), base.opacity(max(top - 0.16, 0.18))],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }
}

// MARK: - Rotation matrix

struct PanoramaRotation: View {
    let frames: [PanoramaFrame]
    let boards: [PanoramaBoard]
    let selected: String?
    let select: (String) -> Void
    let seek: (Date) -> Void

    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        GeometryReader { geo in
            let rows = Array(boards.prefix(8))
            let columns = sampledFrames
            let peak = peakChange(columns)
            let nameWidth = min(94, max(56, geo.size.width * 0.28))
            let percentWidth: CGFloat = 46
            let axisHeight: CGFloat = 13
            let rowGap: CGFloat = 2
            let available = max(geo.size.height - axisHeight, 1)
            let rowHeight = max(10, (available - rowGap * CGFloat(max(rows.count - 1, 0)))
                                / CGFloat(max(rows.count, 1)))

            VStack(spacing: 0) {
                if rows.isEmpty {
                    Text("暂无板块数据")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(spacing: rowGap) {
                        ForEach(rows) { board in
                            row(board: board,
                                columns: columns,
                                peak: peak,
                                nameWidth: nameWidth,
                                percentWidth: percentWidth)
                                .frame(height: rowHeight)
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(maxHeight: .infinity, alignment: .top)
                }
                axis(columns: columns, nameWidth: nameWidth, percentWidth: percentWidth)
                    .frame(height: axisHeight)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func row(board: PanoramaBoard,
                     columns: [PanoramaFrame],
                     peak: Double,
                     nameWidth: CGFloat,
                     percentWidth: CGFloat) -> some View {
        let isSelected = selected == board.id
        let latest = columns.compactMap { self.change(of: board.id, in: $0) }.last
        return HStack(spacing: 5) {
            Button {
                select(board.id)
            } label: {
                Text(board.name)
                    .font(.system(size: 10.5, weight: isSelected ? .bold : .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
                    .foregroundStyle(Color.primary.opacity(isSelected ? 1 : 0.86))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(width: nameWidth)

            if columns.isEmpty {
                Text("—")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 2) {
                    ForEach(Array(columns.enumerated()), id: \.offset) { index, frame in
                        cell(boardID: board.id,
                             frame: frame,
                             isCursor: index == columns.count - 1,
                             peak: peak)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }

            Text(latest.map(PanoramaText.signedPercent) ?? "—")
                .font(.system(size: 10, weight: .bold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .foregroundStyle(latest.map { appState.palette.color(for: $0) } ?? Color.secondary)
                .frame(width: percentWidth, alignment: .trailing)
        }
        .padding(.horizontal, 4)
        .background {
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(Color.accentColor.opacity(isSelected ? 0.10 : 0))
        }
        .contentShape(Rectangle())
    }

    private func cell(boardID: String,
                      frame: PanoramaFrame,
                      isCursor: Bool,
                      peak: Double) -> some View {
        let value = change(of: boardID, in: frame)
        return RoundedRectangle(cornerRadius: 2.5, style: .continuous)
            .fill(cellFill(value, peak: peak))
            .overlay {
                if isCursor {
                    RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.35), lineWidth: 1)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                select(boardID)
                seek(frame.date)
            }
            .accessibilityLabel(value.map(PanoramaText.signedPercent) ?? "无数据")
    }

    private func axis(columns: [PanoramaFrame],
                      nameWidth: CGFloat,
                      percentWidth: CGFloat) -> some View {
        HStack(spacing: 0) {
            if let first = columns.first {
                Text(PanoramaText.clock(first.date))
            }
            Spacer(minLength: 4)
            if columns.count > 2, let middle = columns[safe: columns.count / 2] {
                Text(PanoramaText.clock(middle.date))
            }
            Spacer(minLength: 4)
            if let last = columns.last {
                Text(PanoramaText.clock(last.date))
            }
        }
        .font(.system(size: 8.5, weight: .medium).monospacedDigit())
        .foregroundStyle(.tertiary)
        .padding(.leading, nameWidth + 6)
        .padding(.trailing, percentWidth + 6)
        .accessibilityHidden(true)
    }

    private var sampledFrames: [PanoramaFrame] {
        let ordered = frames.sorted { $0.date < $1.date }
        guard ordered.count > 10 else { return ordered }
        var picked: [PanoramaFrame] = []
        picked.reserveCapacity(10)
        for index in 0..<10 {
            let position = Int((Double(index) / 9.0 * Double(ordered.count - 1)).rounded())
            picked.append(ordered[position])
        }
        return picked
    }

    private func change(of id: String, in frame: PanoramaFrame) -> Double? {
        frame.boards.first { $0.id == id }?.change
    }

    private func peakChange(_ columns: [PanoramaFrame]) -> Double {
        var value: Double = 0.6
        for frame in columns {
            for board in frame.boards {
                value = max(value, abs(board.change))
            }
        }
        return value
    }

    private func cellFill(_ change: Double?, peak: Double) -> Color {
        guard let change else {
            return Color.secondary.opacity(colorScheme == .dark ? 0.20 : 0.13)
        }
        if change == 0 {
            return Color.secondary.opacity(colorScheme == .dark ? 0.30 : 0.22)
        }
        let intensity = min(abs(change) / peak, 1)
        return appState.palette.color(for: change).opacity(0.22 + 0.70 * intensity)
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

// MARK: - Line sparkline

struct PanoramaLine: View {
    let samples: [Double]

    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if samples.count < 2 {
                    waiting
                } else {
                    chart(size: geo.size)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    private var accessibilityText: String {
        guard let last = samples.last, samples.count >= 2 else {
            return "分时涨跌幅，等待数据"
        }
        return "分时涨跌幅，最新 \(PanoramaText.signedPercent(last))"
    }

    private func chart(size: CGSize) -> some View {
        let values = samples
        let low = min(values.min() ?? 0, 0)
        let high = max(values.max() ?? 0, 0)
        let inset = max((high - low) * 0.18, 0.05)
        let top = high + inset
        let bottom = low - inset
        let tint = lineTint

        return Canvas { context, canvasSize in
            let width = max(canvasSize.width, 1)
            let height = max(canvasSize.height, 1)
            let span = max(top - bottom, 0.0001)

            func x(_ index: Int) -> CGFloat {
                CGFloat(index) / CGFloat(max(values.count - 1, 1)) * width
            }
            func y(_ value: Double) -> CGFloat {
                CGFloat((top - value) / span) * height
            }

            var line = Path()
            for (index, value) in values.enumerated() {
                let point = CGPoint(x: x(index), y: y(value))
                if index == 0 {
                    line.move(to: point)
                } else {
                    line.addLine(to: point)
                }
            }

            var area = line
            area.addLine(to: CGPoint(x: width, y: y(0)))
            area.addLine(to: CGPoint(x: 0, y: y(0)))
            area.closeSubpath()
            context.fill(
                area,
                with: .linearGradient(
                    Gradient(colors: [tint.opacity(0.28), tint.opacity(0.02)]),
                    startPoint: CGPoint(x: 0, y: 0),
                    endPoint: CGPoint(x: 0, y: height)
                )
            )

            var zero = Path()
            zero.move(to: CGPoint(x: 0, y: y(0)))
            zero.addLine(to: CGPoint(x: width, y: y(0)))
            context.stroke(zero,
                           with: .color(Color.secondary.opacity(0.45)),
                           style: StrokeStyle(lineWidth: 1, dash: [2, 3]))

            context.stroke(line,
                           with: .color(tint),
                           style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))

            if let last = values.last {
                let point = CGPoint(x: x(values.count - 1), y: y(last))
                context.fill(
                    Path(ellipseIn: CGRect(x: point.x - 2, y: point.y - 2, width: 4, height: 4)),
                    with: .color(tint)
                )
            }
        }
        .frame(width: size.width, height: size.height)
    }

    private var waiting: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.secondary.opacity(colorScheme == .dark ? 0.12 : 0.07))
            HStack(spacing: 5) {
                Image(systemName: "chart.line.uptrend.xyaxis")
                    .font(.system(size: 10, weight: .semibold))
                Text("等待分时数据")
                    .font(.system(size: 10, weight: .medium))
            }
            .foregroundStyle(.secondary)
        }
    }

    private var lineTint: Color {
        if let last = samples.last, last != 0 {
            return appState.palette.color(for: last)
        }
        let net = (samples.last ?? 0) - (samples.first ?? 0)
        return appState.palette.color(for: net)
    }
}

// One observation per slot, matching replay order. No interpolated samples.
struct PanoramaBreadthHistory: View {
    @Environment(AppState.self) private var app
    let frames: [PanoramaFrame]
    let index: Int
    let seek: (Int) -> Void

    var body: some View {
        let ratios = frames.map { Double($0.rising) / Double(max(1, $0.rising + $0.flat + $0.falling)) }
        let red = app.palette.color(for: 1)
        let green = app.palette.color(for: -1)
        let span = max(0.1, ratios.map { abs($0 - 0.5) }.max() ?? 0)
        return GeometryReader { box in
            Canvas { context, size in
                guard ratios.indices.contains(index) else { return }
                let step = size.width / CGFloat(ratios.count)
                let center = size.height / 2
                func point(_ i: Int) -> CGPoint {
                    CGPoint(x: (CGFloat(i) + 0.5) * step,
                            y: center - (ratios[i] - 0.5) / span * (center - 4))
                }
                for i in ratios.indices {
                    let color = ratios[i] >= 0.5 ? red : green
                    let p = point(i)
                    let rect = CGRect(x: p.x - step * 0.5, y: min(center, p.y),
                                      width: step + 0.25, height: abs(p.y - center))
                    context.fill(Path(rect), with: .color(color.opacity(i <= index ? 0.28 : 0.10)))
                    var edge = Path()
                    edge.move(to: CGPoint(x: rect.minX, y: p.y))
                    edge.addLine(to: CGPoint(x: rect.maxX, y: p.y))
                    context.stroke(edge, with: .color(color.opacity(i <= index ? 1 : 0.46)), lineWidth: 1.8)
                }
                var mid = Path()
                mid.move(to: CGPoint(x: 0, y: center))
                mid.addLine(to: CGPoint(x: size.width, y: center))
                context.stroke(mid, with: .color(.secondary.opacity(0.65)), style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
                let cursor = point(index)
                context.fill(Path(CGRect(x: cursor.x - 0.75, y: 0, width: 1.5, height: size.height)), with: .color(.accentColor))
                context.fill(Path(ellipseIn: CGRect(x: cursor.x - 3, y: cursor.y - 3, width: 6, height: 6)), with: .color(.accentColor))
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                guard !frames.isEmpty else { return }
                let slot = Int(value.location.x / max(1, box.size.width) * CGFloat(frames.count))
                seek(min(frames.count - 1, max(0, slot)))
            })
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("上涨家数占比，回看市场快照")
        .accessibilityValue(frames.indices.contains(index) ? PanoramaTime.clock(frames[index].date) : "")
        .accessibilityAdjustableAction { direction in
            let next = index + (direction == .increment ? 1 : -1)
            if frames.indices.contains(next) { seek(next) }
        }
        .help("虚线为 50% 上涨。按采集顺序排列，点按或拖动回看。")
    }
}
