import SwiftUI
import PulseCore
import PulseUI

enum PanoramaComparison {
    static func baseline(for frame: PanoramaFrame, in frames: [PanoramaFrame]) -> PanoramaFrame? {
        let minute = Int(frame.date.timeIntervalSince1970 / 60)
        return frames.last { Int($0.date.timeIntervalSince1970 / 60) == minute - 5 }
    }

    static func changes(_ boards: [PanoramaBoard], since frame: PanoramaFrame) -> [(PanoramaBoard, Double)] {
        let old = Dictionary(frame.boards.map { ($0.id, $0.change) }, uniquingKeysWith: { _, last in last })
        return boards.compactMap { board -> (PanoramaBoard, Double)? in
            guard let prior = old[board.id], abs(board.change - prior) >= 0.005 else { return nil }
            return (board, board.change - prior)
        }.sorted { $0.1 > $1.1 }
    }
}

struct PanoramaView: View {
    @Environment(AppState.self) private var app
    @State private var category = 0
    @State private var mode = 0
    private var rotation: Bool { mode == 2 }
    @State private var focus: String?
    @State private var day: String?
    @State private var cursor: Date?
    @State private var playing = false
    @State private var showMembers = false
    @State private var ranking = 1
    @State private var list = false
    @State private var search = ""
    private let categories = ["行业", "概念", "风格指数", "细分行业"]
    private let rankings = ["涨跌两端", "成交额", "领涨", "领跌"]
    private var data: PanoramaData { app.panorama }
    private var frames: [PanoramaFrame] { data.frames }
    private var index: Int {
        if let cursor { return frames.lastIndex(where: { $0.date <= cursor }) ?? 0 }
        return max(0, frames.count - 1)
    }

    var body: some View {
        VStack(spacing: 7) {
            header
            if frames.indices.contains(index) {
                let frame = frames[index]
                breadth(frame)
                if let status = data.status {
                    Text(status).font(.caption2).foregroundStyle(.orange)
                }
                content(frame)
                playback(frame)
            } else {
                Spacer()
                if let status = data.status {
                    Text(status).foregroundStyle(.secondary)
                    Button("重试") { Task { await data.load(day, app: app) } }
                } else {
                    ProgressView().controlSize(.small)
                    Text("正在读取市场快照…").foregroundStyle(.secondary)
                }
                Spacer()
            }
        }
        .padding(.horizontal, 12).padding(.bottom, 5)
        .font(.system(size: 11, weight: .medium))
        .task(id: day) {
            guard !app.isMainWindowDemo else { return }
            repeat {
                await data.load(day, app: app)
                do { try await Task.sleep(for: .seconds(25)) } catch { return }
            } while !Task.isCancelled
        }
        .task(id: playing) {
            while playing && !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(650)) } catch { return }
                guard index + 1 < frames.count else { playing = false; return }
                cursor = frames[index + 1].date
            }
        }
        .onChange(of: category) { _, _ in showMembers = false; search = "" }
        .onChange(of: day) { _, _ in
            cursor = nil; playing = false; showMembers = false
            data.frames = []; data.status = nil
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Text("A 股全景").font(.system(size: 14, weight: .bold))
            Spacer()
            Menu {
                ForEach(categories.indices, id: \.self) { i in
                    Button(categories[i]) { category = i; focus = nil }
                }
            } label: { Text(categories[category]) }.fixedSize()
            Menu {
                Button("最新快照") { day = nil; playing = false; cursor = nil }
                Divider()
                ForEach(data.days, id: \.self) { date in Button(date) { day = date } }
            } label: {
                Text((day ?? frames.last.map { PanoramaTime.day($0.date) } ?? "交易日").suffix(5))
                    .monospacedDigit()
            }.fixedSize()
        }.menuStyle(.borderlessButton)
    }

    private func breadth(_ frame: PanoramaFrame) -> some View {
        let total = max(1, frame.rising + frame.flat + frame.falling)
        let up = Double(frame.rising) / Double(total)
        let down = Double(frame.falling) / Double(total)
        let red = app.palette.color(for: 1)
        let green = app.palette.color(for: -1)
        let direction = up >= 0.7 ? "普涨" : down >= 0.7 ? "普跌" :
            up > 0.55 ? "涨多跌少" : down > 0.55 ? "跌多涨少" : "涨跌相近"
        let tint = max(up, down) <= 0.55 ? Color.secondary : up > down ? red : green
        let previous = PanoramaComparison.baseline(for: frame, in: frames)
        return VStack(spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(direction).font(.system(size: 19, weight: .bold)).foregroundStyle(tint)
                Text(String(format: "%.1f%% 个股上涨", up * 100)).fontWeight(.semibold)
                Spacer(minLength: 0)
                if let previous {
                    let delta = frame.rising - previous.rising
                    Text("5 分钟 " + (delta == 0 ? "家数持平" : "\(delta > 0 ? "+" : "")\(delta) 家"))
                        .foregroundStyle(app.palette.color(for: Double(delta)))
                        .help("上涨家数相比 " + PanoramaTime.clock(previous.date) + " 的变化")
                }
            }.lineLimit(1).minimumScaleFactor(0.85)
            GeometryReader { proxy in
                HStack(spacing: 0) {
                    red.frame(width: proxy.size.width * up)
                    Color.secondary.opacity(0.3)
                    green.frame(width: proxy.size.width * down)
                }
            }.frame(height: 7).clipShape(Capsule())
            HStack {
                Text("涨 \(frame.rising)").foregroundStyle(red)
                Spacer()
                Text("平 \(frame.flat)").foregroundStyle(.secondary)
                Spacer()
                Text("跌 \(frame.falling)").foregroundStyle(green)
            }.font(.system(size: 12, weight: .semibold))
            HStack(spacing: 0) {
                ForEach(["000001.SH", "399001.SZ", "399006.SZ"], id: \.self) { code in
                    if let item = frame.boards.first(where: { $0.id == code }) {
                        Button {
                            category = 2; list = false; select(item.id)
                        } label: {
                            HStack(spacing: 4) {
                                Text(code == "000001.SH" ? "上证" : code == "399001.SZ" ? "深成" : "创业板")
                                percent(item.change)
                            }.frame(maxWidth: .infinity).contentShape(Rectangle())
                        }.buttonStyle(.plain).help(item.name + " · 查看指数走势")
                    }
                }
            }.padding(.vertical, 3).background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 6))
            tradingSummary(frame)
        }.monospacedDigit()
        .help("相对昨收，有效 \(total) / \(frame.total) 只。涨或跌占七成起为普涨或普跌，超过 55% 为涨多或跌多。板块覆盖 \(frame.boards.count) / \(frame.expectedBoards)。")
    }

    private func tradingSummary(_ frame: PanoramaFrame) -> some View {
        let trading = frame.trading
        let source: String
        if let count = trading?.covered {
            source = "历史个股汇总，覆盖 " + String(count) + " / " + String(frame.total) + " 只"
        } else {
            source = "同花顺全 A（沪深京）· 883957"
        }
        let volume = trading.map { String(format: "%.2f 亿股", $0.shares / 1e8) } ?? "—"
        let amount = trading.map {
            $0.yuan >= 1e12 ? String(format: "%.3f 万亿元", $0.yuan / 1e12)
                            : String(format: "%.1f 亿元", $0.yuan / 1e8)
        } ?? "—"
        return HStack(spacing: 5) {
            Text(trading?.covered == nil ? "全 A" : "个股汇总").fontWeight(.semibold)
            Text("成交量").foregroundStyle(.secondary)
            Text(volume).fontWeight(.semibold)
            Spacer(minLength: 0)
            Text("成交额").foregroundStyle(.secondary)
            Text(amount).fontWeight(.semibold)
        }.lineLimit(1).minimumScaleFactor(0.85).padding(.horizontal, 3)
        .help(trading == nil ? "该快照没有成交量和成交额数据" : source + " · 当日累计至 " + PanoramaTime.clock(frame.date))
    }

    @AppStorage("pulse.panorama.favorites") private var favoriteIDs = ""

    private var favorites: [String] { favoriteIDs.split(separator: ",").map(String.init) }

    private func star(_ item: PanoramaBoard, pinned: Bool) -> some View {
        let action = pinned ? "移出常看" : "加入常看"
        return Button {
            var ids = favorites.filter { $0 != item.id }
            if !pinned { ids.insert(item.id, at: 0) }
            favoriteIDs = ids.joined(separator: ",")
        } label: {
            Image(systemName: pinned ? "star.fill" : "star")
                .font(.system(size: 10))
                .foregroundStyle(pinned ? Color.orange : Color.secondary.opacity(0.65))
                .frame(width: 19, height: 23).contentShape(Rectangle())
        }.buttonStyle(.plain).help(item.name + " · " + action)
            .accessibilityLabel(item.name + " " + action)
    }

    private func leaders(_ boards: [PanoramaBoard], frame: PanoramaFrame) -> some View {
        let sorted = boards.sorted { $0.change > $1.change }
        let gainers = sorted.filter { $0.change > 0 }
        let losers = sorted.reversed().filter { $0.change < 0 }
        let peak = max(abs(gainers.first?.change ?? 0), abs(losers.first?.change ?? 0), 0.01)
        let pins = favorites
        let pinned = pins.compactMap { id in boards.first { $0.id == id } }
        let keys = Set(pins)
        return VStack(spacing: 6) {
            if !pinned.isEmpty {
                HStack {
                    Text("常看 · \(categories[category])").fontWeight(.bold)
                    Spacer()
                    Text("\(pinned.count)").foregroundStyle(.secondary)
                }
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible())], spacing: 3) {
                    ForEach(pinned) { row($0, peak: peak, pinned: true) }
                }
            }
            if let earlier = PanoramaComparison.baseline(for: frame, in: frames) {
                let moves = PanoramaComparison.changes(boards, since: earlier)
                if !moves.isEmpty {
                    HStack(spacing: 5) {
                        Text("5 分钟 · 百分点").foregroundStyle(.secondary).fixedSize()
                        if let best = moves.first, best.1 > 0 { mover(best) }
                        if let worst = moves.last, worst.1 < 0 { mover(worst) }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    .help("涨跌幅变化最大，单位为百分点，比较 " + PanoramaTime.clock(earlier.date) + " 与 " + PanoramaTime.clock(frame.date))
                }
            }
            HStack(alignment: .top, spacing: 8) {
                column(gainers, title: "领涨", sign: 1, peak: peak, pins: keys)
                column(losers, title: "领跌", sign: -1, peak: peak, pins: keys)
            }
        }
    }

    private func mover(_ move: (PanoramaBoard, Double)) -> some View {
        Button { select(move.0.id) } label: {
            HStack(spacing: 2) {
                Image(systemName: move.1 > 0 ? "arrow.up.right" : "arrow.down.right")
                Text(move.0.name).lineLimit(1).minimumScaleFactor(0.85)
                Text(String(format: "%+.2f", move.1)).monospacedDigit().fixedSize()
            }.foregroundStyle(app.palette.color(for: move.1))
                .frame(maxWidth: .infinity).contentShape(Rectangle())
        }.buttonStyle(.plain).help(move.0.name + String(format: " 涨跌幅变化 %+.2f 个百分点", move.1))
    }

    private func column(_ items: [PanoramaBoard], title: String, sign: Double, peak: Double, pins: Set<String>) -> some View {
        LazyVStack(spacing: 3) {
            HStack(spacing: 4) {
                Image(systemName: sign > 0 ? "arrow.up.right" : "arrow.down.right")
                Text(title + " \(items.count)")
                Spacer()
            }.foregroundStyle(app.palette.color(for: sign)).fontWeight(.bold)
            if items.isEmpty { Text("暂无" + (sign > 0 ? "上涨" : "下跌")).foregroundStyle(.secondary).padding(.top) }
            ForEach(items) { item in row(item, peak: peak, pinned: pins.contains(item.id)) }
        }.frame(maxWidth: .infinity)
    }

    private func row(_ item: PanoramaBoard, peak: Double, pinned: Bool) -> some View {
        let color = app.palette.color(for: item.change)
        return HStack(spacing: 0) {
            star(item, pinned: pinned)
            Button { select(item.id) } label: {
                HStack(spacing: 2) {
                    Text(item.name).lineLimit(1).minimumScaleFactor(0.84)
                    Spacer(minLength: 0)
                    percent(item.change).fixedSize()
                }.font(.system(size: 12, weight: .semibold))
                    .padding(.trailing, 4).frame(height: 23).contentShape(Rectangle())
            }.buttonStyle(.plain).help(item.name + " · 点击查看走势")
        }
        .background {
            GeometryReader { box in
                color.opacity(0.16).frame(width: box.size.width * abs(item.change) / peak)
            }
        }.background(color.opacity(0.045))
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .overlay(RoundedRectangle(cornerRadius: 5).stroke(focus == item.id ? color : Color.clear, lineWidth: 1))
    }

    private func ranked(_ boards: [PanoramaBoard]) -> [PanoramaBoard] {
        let ordered = boards.sorted { $0.change > $1.change }
        let count = rotation ? 8 : 10
        switch ranking {
        case 1: return Array(boards.sorted { $0.turnover > $1.turnover }.prefix(count))
        case 2: return Array(ordered.prefix(count))
        case 3: return Array(ordered.reversed().prefix(count))
        default:
            guard ordered.count > count else { return ordered }
            return Array(ordered.prefix(count / 2)) + ordered.suffix(count / 2).reversed()
        }
    }

    private func content(_ frame: PanoramaFrame) -> some View {
        let all = frame.boards.filter { $0.category == category }
        let top = mode == 0 ? all : ranked(all)
        let selected = all.first { $0.id == focus } ?? top.first
        let timeline = Array(frames.prefix(index + 1))
        return VStack(spacing: 7) {
            HStack(spacing: 6) {
                Picker("图表", selection: $mode) {
                    Text("强弱").tag(0)
                    Text("热力图").tag(1)
                    Text("轮动").tag(2)
                }.labelsHidden().pickerStyle(.segmented).frame(width: 155)
                    .onChange(of: mode) { _, newMode in
                        list = false; focus = nil; showMembers = false; ranking = newMode == 1 ? 1 : 0
                    }
                Spacer(minLength: 0)
                if mode == 0 {
                    Text("☆ 加常看").foregroundStyle(.secondary)
                } else {
                    Menu {
                        ForEach(rankings.indices, id: \.self) { i in
                            Button(rankings[i]) { ranking = i; focus = nil }
                        }
                    } label: { Text(rankings[ranking]) }.menuStyle(.borderlessButton).fixedSize()
                }
                Button(list ? "收起" : "全部 \(all.count)") { list.toggle(); search = "" }
                    .buttonStyle(.link)
            }.controlSize(.small)
            ScrollView {
                VStack(spacing: 6) {
                    if list {
                        TextField("搜索板块", text: $search).textFieldStyle(.roundedBorder)
                        LazyVStack(spacing: 0) {
                            ForEach(all.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }
                                .sorted { $0.change > $1.change }) { board in
                                HStack(spacing: 2) {
                                    star(board, pinned: favorites.contains(board.id))
                                    Button {
                                        select(board.id); list = false
                                    } label: {
                                        HStack {
                                            Text(board.name)
                                            Spacer()
                                            Text(String(format: "%.1f 亿", board.turnover / 1e8)).foregroundStyle(.secondary)
                                            percent(board.change)
                                        }.padding(.vertical, 5).contentShape(Rectangle())
                                    }.buttonStyle(.plain)
                                }
                            }
                        }
                    } else if let selected {
                        if mode == 0 {
                            if focus == selected.id {
                                detail(selected, timeline: timeline)
                                Divider()
                            }
                            leaders(all, frame: frame)
                        } else if rotation {
                            PanoramaRotation(frames: timeline, boards: top, selected: selected.id, select: select) {
                                playing = false; cursor = $0
                            }.frame(height: 166)
                        } else {
                            PanoramaMap(boards: top, selected: selected.id, select: select)
                                .frame(height: 166)
                        }
                        if mode != 0 {
                            HStack {
                                Text(rotation ? "各时点相对昨收" : "面积参考成交额")
                                Spacer()
                                Text(rotation ? "颜色表示涨跌幅" : "显示前 \(top.count) 个板块")
                            }.font(.caption2).foregroundStyle(.secondary)
                        }
                        if mode != 0 { detail(selected, timeline: timeline) }
                    } else {
                        Text("本次快照暂无此分类").foregroundStyle(.secondary).padding()
                    }
                }
            }
            .id(ScrollKey(category: category, mode: mode, listing: list, selected: mode == 0 ? focus : nil))
        }
    }

    private struct ScrollKey: Hashable {
        let category: Int
        let mode: Int
        let listing: Bool
        let selected: String?
    }

    @ViewBuilder
    private func detail(_ selected: PanoramaBoard, timeline: [PanoramaFrame]) -> some View {
        HStack {
            if mode == 0 {
                Button { focus = nil; showMembers = false } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }.buttonStyle(.plain).help("收起走势")
            }
            Text(selected.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
            Spacer(minLength: 3)
            Text(String(format: "%.1f 亿", selected.turnover / 1e8)).foregroundStyle(.secondary)
            percent(selected.change)
            if cursor == nil && day == nil && app.fuyaoResearchAvailable && selected.category != 2 {
                Button(showMembers ? "收起" : "成分股") { showMembers.toggle() }.buttonStyle(.link)
            }
        }
        if showMembers && cursor == nil && day == nil {
            PanoramaMembers(board: selected).id(selected.id)
        } else {
            let samples = timeline.compactMap { point in
                point.boards.first { $0.id == selected.id }?.change
            }
            PanoramaLine(samples: samples).frame(height: mode == 0 ? 53 : 36)
            if mode == 0, samples.count > 1, let low = samples.min(), let high = samples.max() {
                HStack {
                    Text("已采集区间")
                    Spacer()
                    Text(String(format: "低 %+.2f%%", low))
                    Text(String(format: "高 %+.2f%%", high))
                }.font(.caption2).monospacedDigit().foregroundStyle(.secondary)
            }
        }
    }

    private func select(_ id: String) { focus = id; showMembers = false }

    private func percent(_ value: Double) -> some View {
        Text(String(format: "%+.2f%%", value)).monospacedDigit().fontWeight(.bold)
            .foregroundStyle(app.palette.color(for: value))
    }

    private func playback(_ frame: PanoramaFrame) -> some View {
        let replay = day != nil || cursor != nil
        let stale = PanoramaTime.collecting(.now) && Date.now.timeIntervalSince(frame.date) > 100
        return VStack(spacing: 3) {
            Divider()
            HStack {
                Button {
                    if !playing && index == frames.count - 1 { cursor = frames.first?.date }
                    playing.toggle()
                } label: {
                    Image(systemName: playing ? "pause.fill" : "play.fill").frame(width: 17, height: 18)
                }.buttonStyle(.plain).foregroundStyle(Color.accentColor).disabled(frames.count < 2)
                Text((replay ? "回看 " : stale ? "旧快照 " : "最新 ") + PanoramaTime.clock(frame.date))
                    .monospacedDigit().fontWeight(.semibold)
                Spacer()
                Text("\(frames.count) 帧").foregroundStyle(.secondary)
                Button("回到最新") { playing = false; cursor = nil; day = nil }
                    .buttonStyle(.link).disabled(!replay)
            }
            PanoramaBreadthHistory(frames: frames, index: index) { i in
                playing = false
                cursor = frames[i].date
            }.frame(height: 49).padding(.horizontal, 2)
            HStack {
                Text(PanoramaTime.clock(frames.first?.date ?? frame.date))
                Spacer()
                Text("同花顺 · 上涨占比 · 虚线 50%")
                Spacer()
                Text(PanoramaTime.clock(frames.last?.date ?? frame.date))
            }.font(.caption2).foregroundStyle(.secondary)
        }
    }
}

private struct PanoramaMembers: View {
    @Environment(AppState.self) private var app
    let board: PanoramaBoard
    var body: some View {
        let controller = app.research.boards
        let detail = controller.details[board.id]
        let ranked = (detail?.quotes.values.map { $0 } ?? []).sorted { $0.changePercent > $1.changePercent }
        return VStack(spacing: 5) {
            if ranked.isEmpty {
                Text(controller.loadingDetails.contains(board.id) ? "正在读取成分股…" : "暂无可用成分行情")
            } else {
                HStack {
                    Text("当前成分 · 按涨跌幅排序")
                    Spacer()
                    Text("\(ranked.count)/\(detail?.constituents?.value.count ?? 0)")
                    if let date = ranked.map(\.timestamp).min() { Text(PanoramaTime.clock(date)) }
                }.foregroundStyle(.secondary)
                LazyVStack { ForEach(ranked, id: \.symbol) { row in
                    HStack {
                        Text(row.name ?? row.symbol.code)
                        Spacer()
                        Text(row.symbol.code).foregroundStyle(.secondary)
                        Text(String(format: "%+.2f%%", row.changePercent)).foregroundStyle(app.palette.color(for: row.changePercent))
                    }
                } }
            }
        }.task(id: board.id) {
            let item = FuyaoBoard(thscode: board.id, name: board.name)
            await controller.loadDetail(item)
        }
    }
}
