import SwiftUI
import PulseCore
import PulseUI

struct PanoramaView: View {
    @Environment(AppState.self) private var app
    @State private var category = 0
    @State private var rotation = false
    @State private var focus: String?
    @State private var day: String?
    @State private var cursor: Date?
    @State private var playing = false
    @State private var showMembers = false
    @State private var ranking = 0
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
                ScrollView {
                    content(frame)
                }.scrollIndicators(.hidden)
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
        .onChange(of: category) { _, _ in focus = nil; showMembers = false; search = "" }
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
                    Button(categories[i]) { category = i }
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
        let total = Double(max(1, frame.rising + frame.flat + frame.falling))
        let red = app.palette.color(for: 1)
        let green = app.palette.color(for: -1)
        return VStack(spacing: 5) {
            HStack {
                Text("上涨 \(frame.rising)").foregroundStyle(red)
                Spacer()
                Text("平 \(frame.flat)").foregroundStyle(.secondary)
                Spacer()
                Text("下跌 \(frame.falling)").foregroundStyle(green)
            }.font(.system(size: 13, weight: .semibold)).monospacedDigit()
            GeometryReader { proxy in
                HStack(spacing: 0) {
                    red.frame(width: proxy.size.width * Double(frame.rising) / total)
                    Color.secondary.opacity(0.35)
                    green.frame(width: proxy.size.width * Double(frame.falling) / total)
                }
            }.frame(height: 6).clipShape(Capsule())
        }.help("按最新价与昨收比较，有效 \(Int(total)) / \(frame.total) 只。板块覆盖 \(frame.boards.count) / \(frame.expectedBoards)。")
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
        let top = ranked(all)
        let selected = all.first { $0.id == focus } ?? top.first
        let timeline = Array(frames.prefix(index + 1))
        return VStack(spacing: 7) {
            HStack(spacing: 6) {
                Picker("图表", selection: $rotation) {
                    Text("热力图").tag(false)
                    Text("轮动").tag(true)
                }.labelsHidden().pickerStyle(.segmented).frame(width: 124)
                Spacer(minLength: 0)
                Menu {
                    ForEach(rankings.indices, id: \.self) { i in
                        Button(rankings[i]) { ranking = i; focus = nil }
                    }
                } label: { Text(rankings[ranking]) }.menuStyle(.borderlessButton).fixedSize()
                Button(list ? "收起" : "全部 \(all.count)") { list.toggle(); search = "" }
                    .buttonStyle(.link)
            }.controlSize(.small)
            if list {
                TextField("搜索板块", text: $search).textFieldStyle(.roundedBorder)
                LazyVStack(spacing: 0) {
                    ForEach(all.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }
                        .sorted { $0.change > $1.change }) { board in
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
            } else if let selected {
                if rotation {
                    PanoramaRotation(frames: timeline, boards: top, selected: selected.id, select: select) {
                        playing = false; cursor = $0
                    }.frame(height: 202)
                } else {
                    PanoramaMap(boards: top, selected: selected.id, select: select)
                        .frame(height: 202)
                }
                HStack {
                    Text(rotation ? "各时点相对昨收" : "面积参考成交额")
                    Spacer()
                    Text("颜色表示涨跌幅")
                }.font(.caption2).foregroundStyle(.secondary)
                Divider()
                HStack {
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
                    PanoramaLine(samples: timeline.compactMap { point in
                        point.boards.first { $0.id == selected.id }?.change
                    }).frame(height: 51)
                }
            } else {
                Text("本次快照暂无此分类").foregroundStyle(.secondary).padding()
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
            Slider(value: Binding(get: { Double(index) }, set: { value in
                playing = false
                let i = Int(value.rounded())
                if frames.indices.contains(i) { cursor = frames[i].date }
            }), in: 0...Double(max(1, frames.count - 1)))
                .disabled(frames.count < 2).controlSize(.small).accessibilityLabel("回看市场快照")
            HStack {
                Text(PanoramaTime.clock(frames.first?.date ?? frame.date))
                Spacer()
                Text("同花顺 · 按已采集时点回放")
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
