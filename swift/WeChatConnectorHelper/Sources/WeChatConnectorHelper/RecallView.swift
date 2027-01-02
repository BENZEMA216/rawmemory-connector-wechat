import SwiftUI

extension RecallPage.Message {
    static let sources = ["screen": "聊天窗口", "notification": "实时通知", "catchup": "通知历史",
                          "sidebar": "侧栏摘要", "archive": "本机导入", "avatar": "同群头像"]
    var via: String { Self.sources[channel] ?? "本机记录" }
    var speaker: String {
        switch state {
        case .confirmed: return actor == "self" ? "我" : actor
        case .unknown: return "待确认"
        case .inferred: return actor + "（推测）"
        }
    }
    var timestamp: String {
        let date = Date(timeIntervalSince1970: Double(at) / 1000)
        if end - at >= 86_000_000 { return date.formatted(.dateTime.locale(Locale(identifier: "zh_CN")).month().day()) }
        return date.formatted(.dateTime.locale(Locale(identifier: "zh_CN")).month().day().hour().minute())
    }
    var excerpt: String { text + (truncated ? "…" : "") }
    var explanation: String {
        if state == .confirmed { return "发言人来自原始记录" }
        if state == .inferred {
            switch reason {
            case "avatar_anchors": return "同群多条独立记录的头像与昵称一致"
            case "text_match": return "同一群内的文字与时间相符"
            default: return "同群的多项线索相互印证"
            }
        }
        switch reason {
        case "avatar_collision": return "同一头像对应多人，无法只凭头像判断"
        case "conflict", "duplicate_key_conflict": return "线索指向不同的人，暂不归属"
        case "duplicate_target": return "群内出现多条相同内容，无法确认是哪一条"
        case "weak_text": return "回复太短或太常见，单靠文字无法确认发言人"
        case "isolated_avatar": return "只有一条带昵称的同头像记录，还需要另一条不同的发言"
        case "coarse_sidebar": return "侧栏时间范围过宽，无法确认对应的消息"
        case "ambiguous_sidebar": return "侧栏摘要可能对应多条消息"
        case "truncated": return "内容已截断，无法核对完整原文"
        default: return channel == "sidebar" ? "仅有侧栏摘要，内容可能不完整" : "证据不足，保留原始消息"
        }
    }
}

struct RecallView: View {
    @ObservedObject var model: RecallModel
    @State private var confirming = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "lock.shield.fill").font(.title).foregroundStyle(.teal)
                VStack(alignment: .leading, spacing: 3) {
                    Text("群聊回看").font(.title2.bold())
                    Text("仅在本机显示  ·  最近 30 天  ·  切走窗口后清空结果").foregroundStyle(.secondary)
                }
                Spacer()
                Button("清除学习标记…") { confirming = true }
                    .confirmationDialog("清除本机头像匹配标记？", isPresented: $confirming) {
                        Button("清除标记", role: .destructive) { model.forget() }
                        Button("取消", role: .cancel) { }
                    } message: {
                        Text("原始消息和通知记录会保留。只要开关仍开启，后续新消息会重新积累线索。")
                    }
            }.padding(.horizontal, 24).padding(.vertical, 16)
            Divider()
            if model.approved {
                filters.padding(.vertical, 12).padding(.horizontal, 24)
                Divider()
            }
            if model.busy {
                VStack(spacing: 16) {
                    ProgressView()
                    Text("正在核对本机消息…").foregroundStyle(.secondary)
                    Button("取消") { model.eraseResults() }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let page = model.page {
                results(page)
            } else {
                let off = !model.approved
                ContentUnavailableView {
                    Label(off ? "群聊回看未开启" : "查找群聊里的对话",
                          systemImage: off ? "lock" : "text.bubble")
                } description: {
                    Text(off ? "请在个人全量模式下开启屏幕识别与群聊昵称学习，指定要收录的群，并确认收录未暂停。"
                         : "填入关键词，或直接点击检索查看近 30 天的本机记录。推测昵称可单独隐藏。")
                    if !model.notice.isEmpty { Text(model.notice).foregroundStyle(.primary) }
                }
            }
        }.frame(minWidth: 800, minHeight: 550)
            .background(Color(nsColor: .windowBackgroundColor)).privacySensitive()
    }

    private var filters: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                TextField("搜索消息、群名或昵称", text: $model.request.query)
                TextField("限定群名", text: $model.request.room).frame(maxWidth: 160)
                TextField("限定发言人", text: $model.request.sender).frame(maxWidth: 160)
                Button("检索") { model.submit() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }.textFieldStyle(.roundedBorder).controlSize(.large).autocorrectionDisabled()
            HStack(spacing: 22) {
                Toggle("显示推测昵称", isOn: $model.request.includeInferred)
                    .onChange(of: model.request.includeInferred) { _, _ in if model.page != nil { model.submit() } }
                Toggle("只看待确认的气泡", isOn: $model.request.pending)
                    .onChange(of: model.request.pending) { _, _ in if model.page != nil { model.submit() } }
                Spacer()
                Button("重置") { model.eraseResults() }.buttonStyle(.link)
            }.toggleStyle(.checkbox)
        }.disabled(model.busy)
    }

    @ViewBuilder private func results(_ page: RecallPage) -> some View {
        let s = page.summary
        HStack(spacing: 15) {
            Text("群友气泡").foregroundStyle(.secondary)
            Text("原记录有昵称 \(s.confirmed)")
            Text("推测 \(s.inferred)").foregroundStyle(.orange)
            Text("待确认 \(s.unknown)")
            Spacer()
            if !model.notice.isEmpty { Text(model.notice).foregroundStyle(.secondary).font(.caption) }
            if s.links == "unavailable" { Text("学习标记不可用").foregroundStyle(.orange) }
            if s.limited { Text("仅核对最近部分记录").foregroundStyle(.secondary) }
        }.monospacedDigit().padding(.vertical, 10).padding(.horizontal, 24)
        Divider()
        if page.items.isEmpty {
            ContentUnavailableView("没有找到匹配的消息", systemImage: "magnifyingglass",
                description: Text("可以删去部分关键词或放宽筛选条件。"))
        } else {
            HStack(spacing: 0) {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(page.items.indices, id: \.self) { i in
                            let item = page.items[i]
                            Button { model.selected = i } label: {
                                VStack(alignment: .leading, spacing: 5) {
                                    HStack {
                                        Text(verbatim: item.room ?? "").font(.headline).lineLimit(1)
                                        Spacer()
                                        Text(item.timestamp).font(.caption).foregroundStyle(.secondary)
                                    }
                                    HStack {
                                        Text(verbatim: item.speaker).lineLimit(1)
                                            .foregroundStyle(item.state == .inferred ? Color.orange : .secondary)
                                        Spacer()
                                        Text(item.via).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Text(verbatim: item.excerpt).lineLimit(2).multilineTextAlignment(.leading)
                                }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                                    .background(model.selected == i ? Color.accentColor.opacity(0.12) : .clear,
                                                in: RoundedRectangle(cornerRadius: 9))
                                    .contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                    }.padding(8)
                }.frame(minWidth: 282, idealWidth: 320, maxWidth: 360)
                Divider()
                if page.items.indices.contains(model.selected) {
                    detail(page.items[model.selected]).id(model.selected)
                }
            }
        }
        Divider()
        HStack {
            Text("找到 \(page.total) 条").monospacedDigit()
            Spacer()
            Text("按各来源记录时间排序，气泡时间为看到消息的时间").foregroundStyle(.secondary)
            Spacer()
            Button("上一页") { model.submit(offset: model.request.offset - RecallSearch.limit) }
                .disabled(model.request.offset == 0)
            Button("下一页") { model.submit(offset: model.request.offset + RecallSearch.limit) }
                .disabled(model.request.offset + page.items.count >= page.total)
        }.padding(.vertical, 10).padding(.horizontal, 24)
    }

    private func detail(_ item: RecallPage.Message) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 15) {
                Text(verbatim: item.room ?? "").font(.title2.bold()).fixedSize(horizontal: false, vertical: true)
                message(item)
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    Label(item.explanation, systemImage: item.state == .confirmed ? "person.crop.circle" : "info.circle")
                        .font(.headline)
                    if item.state == .inferred {
                        Text("依据包括" + item.routes.compactMap { RecallPage.Message.sources[$0] }.joined(separator: "、")
                             + "。推测只用于本次回看，不会改写原消息。").foregroundStyle(.secondary)
                    }
                }
                if let proof = item.proof, !proof.isEmpty { section("相关证据", proof) }
                if let nearby = item.nearby, !nearby.isEmpty { section("同群相邻消息", nearby) }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(22)
        }.frame(maxWidth: .infinity)
    }

    @ViewBuilder private func section(_ title: String, _ rows: [RecallPage.Message]) -> some View {
        Text(title).font(.headline)
        ForEach(rows.indices, id: \.self) { index in
            message(rows[index]).padding(12).background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func message(_ item: RecallPage.Message) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top) {
                Text(verbatim: item.speaker).fontWeight(.medium)
                    .foregroundStyle(item.state == .inferred ? Color.orange : .primary)
                Spacer()
                Text(item.via + "  ·  " + item.timestamp).foregroundStyle(.secondary).font(.caption)
            }
            Text(verbatim: item.excerpt).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
