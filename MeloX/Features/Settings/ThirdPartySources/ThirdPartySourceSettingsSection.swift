import SwiftUI
import UniformTypeIdentifiers

// MARK: - 设置页入口（自 Beans Music 移植，适配 MeloX 的 Form/Section 风格）

struct ThirdPartySourceSettingsSection: View {
    @ObservedObject private var store = ThirdPartySourceStore.shared
    @State private var showManager = false

    var body: some View {
        // 注意：.sheet 不能直接挂在 Section 上——Section 在 Form/List 中会被
        // 特殊处理，modifier 包装后 SwiftUI 可能找不到有效的宿主来 present，
        // 点击按钮时会直接崩溃。用 Group 把 Section 包起来，sheet 挂在外层。
        Group {
            Section {
                Picker("第三方音源", selection: Binding(
                    get: { store.playbackMode },
                    set: { store.playbackMode = $0 }
                )) {
                    ForEach(ThirdPartyPlaybackMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }

                Button {
                    showManager = true
                } label: {
                    HStack {
                        Text("管理 / 导入音源")
                        Spacer()
                        Text("\(store.enabledSources.count) 个启用")
                            .foregroundStyle(.secondary)
                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
            } header: {
                Text("第三方音源")
            } footer: {
                Text("支持导入 LX Music / BakaMusic 风格的 JS 音源脚本或 URL 模板音源，用于播放失败、仅试听或 VIP 受限歌曲的兜底播放。")
            }
        }
        .sheet(isPresented: $showManager) {
            ThirdPartySourceManagerSheet()
        }
    }
}

// MARK: - 音源管理页

struct ThirdPartySourceManagerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = ThirdPartySourceStore.shared

    @State private var importMode: ThirdPartySourceImportMode = .paste
    @State private var showImportSheet = false
    @State private var showFileImporter = false
    @State private var editingSource: ThirdPartySource?
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("播放模式", selection: Binding(
                        get: { store.playbackMode },
                        set: { store.playbackMode = $0 }
                    )) {
                        ForEach(ThirdPartyPlaybackMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    Picker("优先音质", selection: Binding(
                        get: { ThirdPartyAudioQuality.current },
                        set: { UserDefaults.standard.set($0.rawValue, forKey: ThirdPartyAudioQuality.storageKey) }
                    )) {
                        ForEach(ThirdPartyAudioQuality.allCases) { quality in
                            Text(quality.displayName).tag(quality)
                        }
                    }
                } header: {
                    Text("播放")
                } footer: {
                    Text("失败兜底：官方解析失败或仅试听时尝试第三方音源；优先使用：直接通过第三方音源播放，失败再回退官方。")
                }

                Section {
                    ForEach(store.sources) { source in
                        ThirdPartySourceRow(source: source) {
                            editingSource = source
                        }
                    }
                    .onDelete { offsets in
                        // 先收集 id 再删除：边遍历边删会导致索引越界崩溃。
                        let ids = offsets.compactMap { index in
                            store.sources.indices.contains(index) ? store.sources[index].id : nil
                        }
                        for id in ids {
                            store.removeSource(id: id)
                        }
                    }
                    .onMove { indices, target in
                        // 走 store 的安全方法，不直接改 @Published 数组。
                        guard let from = indices.first, let source = store.sources.indices.contains(from) ? store.sources[from] : nil else {
                            return
                        }
                        let destination = max(0, min(target - (target > from ? 1 : 0), store.sources.count - 1))
                        store.moveSource(id: source.id, by: destination - from)
                    }
                } header: {
                    Text("音源列表（\(store.sources.count)）")
                } footer: {
                    Text("顺序即尝试顺序，可长按拖动排序；脚本音源按声明音质自动降级。")
                }

                Section("导入音源") {
                    Picker("导入方式", selection: $importMode) {
                        ForEach(ThirdPartySourceImportMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)

                    Button(importMode.buttonTitle, systemImage: importMode.systemImage) {
                        if importMode == .file {
                            showFileImporter = true
                        } else {
                            showImportSheet = true
                        }
                    }

                    Button("手动新建音源", systemImage: "plus.square") {
                        editingSource = ThirdPartySource(name: "", kind: "keyword", template: "")
                    }
                }
            }
            // 与 GeneralSettingsView 的 Form 保持一致，不使用 .formStyle(.grouped)：
            // sheet 内嵌 grouped Form + EditButton 在部分 iOS 版本会在 present 时崩溃。
            .navigationTitle("第三方音源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
                ToolbarItem(placement: .navigation) {
                    EditButton()
                }
            }
            .sheet(isPresented: $showImportSheet) {
                ThirdPartySourceImportSheet(mode: importMode)
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: [
                    UTType(filenameExtension: "js") ?? .javaScript,
                    UTType(filenameExtension: "json") ?? .json,
                    UTType(filenameExtension: "txt") ?? .plainText,
                    .data,
                    .item
                ],
                allowsMultipleSelection: false
            ) { result in
                do {
                    guard let url = try result.get().first else { return }
                    let sources = try ThirdPartySourceImportParser.parse(fileURL: url)
                    store.addSources(sources.map { source in
                        var updated = source
                        updated.id = UUID().uuidString
                        return updated
                    })
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
            .sheet(item: $editingSource) { source in
                ThirdPartySourceEditorSheet(source: source)
            }
            .alert("导入失败", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("好", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 520)
        #endif
    }
}

enum ThirdPartySourceImportMode: String, CaseIterable, Identifiable {
    case paste
    case url
    case file

    var id: String { rawValue }

    var title: String {
        switch self {
        case .paste: return "粘贴文本"
        case .url: return "远程 URL"
        case .file: return "本地文件"
        }
    }

    var buttonTitle: String {
        switch self {
        case .paste: return "粘贴音源配置或脚本"
        case .url: return "从 URL 导入音源"
        case .file: return "从文件导入音源"
        }
    }

    var systemImage: String {
        switch self {
        case .paste: return "doc.on.clipboard"
        case .url: return "link"
        case .file: return "folder"
        }
    }
}

// MARK: - 列表行

private struct ThirdPartySourceRow: View {
    let source: ThirdPartySource
    let onEdit: () -> Void
    @ObservedObject private var store = ThirdPartySourceStore.shared

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(source.name.isEmpty ? "未命名音源" : source.name)
                    .font(.body)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(action: onEdit) {
                Image(systemName: "pencil.circle")
                    .font(.title3)
            }
            .buttonStyle(.borderless)
            Toggle("", isOn: Binding(
                get: { source.enabled },
                set: { store.updateEnabled(id: source.id, enabled: $0) }
            ))
            .labelsHidden()
        }
    }

    private var subtitle: String {
        var parts: [String] = []
        if source.script?.isEmpty == false {
            parts.append("脚本")
        } else {
            parts.append("URL 模板")
        }
        if let platform = source.headers["source"], !platform.isEmpty {
            parts.append("平台 \(platform)")
        }
        parts.append("音质 \(source.quality)")
        return parts.joined(separator: " · ")
    }
}

// MARK: - 粘贴 / URL 导入

private struct ThirdPartySourceImportSheet: View {
    @Environment(\.dismiss) private var dismiss
    let mode: ThirdPartySourceImportMode
    @ObservedObject private var store = ThirdPartySourceStore.shared

    @State private var text = ""
    @State private var urlString = ""
    @State private var importing = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                switch mode {
                case .paste:
                    Section {
                        TextEditor(text: $text)
                            .frame(minHeight: 220)
                            .font(.system(.footnote, design: .monospaced))
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                    } header: {
                        Text("音源 JSON 配置或 JS 脚本")
                    } footer: {
                        Text("支持：JSON 音源配置、SERVER_SCRIPT_CONFIG / module.exports 片段、带 @name 注释头的 URL 模板、完整 LX Music / BakaMusic 风格脚本。")
                    }
                case .url:
                    Section {
                        TextField("https://example.com/source.json", text: $urlString)
                            .keyboardType(.URL)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                    } footer: {
                        Text("支持返回音源 JSON / 配置 / JS 脚本的任意链接。")
                    }
                default:
                    EmptyView()
                }
            }
            .formStyle(.grouped)
            .navigationTitle(mode.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(importing ? "导入中…" : "导入") {
                        Task { await importSource() }
                    }
                    .disabled(importing || (mode == .paste ? text.isEmpty : urlString.isEmpty))
                }
            }
            .alert("导入失败", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("好", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
        }
    }

    private func importSource() async {
        importing = true
        defer { importing = false }
        do {
            let sources: [ThirdPartySource]
            switch mode {
            case .paste:
                sources = try ThirdPartySourceImportParser.parse(text: text)
            case .url:
                guard let url = URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                    throw ThirdPartySourceImportError.invalidURL
                }
                sources = try await ThirdPartySourceImportParser.fetch(url: url)
            case .file:
                return
            }
            store.addSources(sources.map { source in
                var updated = source
                updated.id = UUID().uuidString
                return updated
            })
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - 手动新建 / 编辑

private struct ThirdPartySourceEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = ThirdPartySourceStore.shared

    enum DraftKind: String, CaseIterable, Identifiable {
        case keyword = "keyword"
        case script = "script"

        var id: String { rawValue }
        var title: String { self == .keyword ? "URL 模板" : "JS 脚本" }
    }

    @State private var name: String
    @State private var kind: DraftKind
    @State private var platform: String
    @State private var quality: ThirdPartyAudioQuality
    @State private var template: String
    @State private var urlPath: String
    @State private var script: String
    @State private var headersText: String
    @State private var enabled: Bool

    private let sourceID: String?

    init(source: ThirdPartySource) {
        _name = State(initialValue: source.name)
        _kind = State(initialValue: DraftKind(rawValue: source.kind) ?? (source.script?.isEmpty == false ? .script : .keyword))
        _platform = State(initialValue: source.headers["source"] ?? "wy")
        _quality = State(initialValue: ThirdPartyAudioQuality(sourceValue: source.quality) ?? .kb320)
        _template = State(initialValue: source.template)
        _urlPath = State(initialValue: source.urlPath)
        _script = State(initialValue: source.script ?? "")
        let metadataKeys: Set<String> = ["source", "quality", "qualities", "qualityOptions", "qualitys", "br", "level"]
        _headersText = State(initialValue: source.headers
            .filter { !metadataKeys.contains($0.key) }
            .sorted { $0.key < $1.key }
            .map { "\($0.key): \($0.value)" }
            .joined(separator: "\n"))
        _enabled = State(initialValue: source.enabled)
        self.sourceID = source.id
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("基本信息") {
                    TextField("音源名称", text: $name)
                    Picker("类型", selection: $kind) {
                        ForEach(DraftKind.allCases) { kind in
                            Text(kind.title).tag(kind)
                        }
                    }
                    Picker("平台", selection: $platform) {
                        Text("网易云").tag("wy")
                        Text("QQ音乐").tag("tx")
                        Text("酷狗").tag("kg")
                    }
                    Picker("音质", selection: $quality) {
                        ForEach(ThirdPartyAudioQuality.allCases) { quality in
                            Text(quality.displayName).tag(quality)
                        }
                    }
                    Toggle("启用", isOn: $enabled)
                }

                if kind == .keyword {
                    Section {
                        TextField(
                            "https://api.example.com/url?source={source}&songId={id}&quality={quality}",
                            text: $template
                        )
                        .font(.system(.footnote, design: .monospaced))
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        TextField("字段路径（默认 url，多路径用 | 分隔）", text: $urlPath)
                            .font(.system(.footnote, design: .monospaced))
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                    } header: {
                        Text("URL 模板")
                    } footer: {
                        Text("占位符：{id} {source} {quality} {name} {keyword} {artist} {apiKey}；响应 JSON 中的播放地址按字段路径取出，例如 data.url。")
                    }
                } else {
                    Section {
                        TextEditor(text: $script)
                            .frame(minHeight: 220)
                            .font(.system(.footnote, design: .monospaced))
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                    } header: {
                        Text("JS 音源脚本（LX / Baka 风格）")
                    }
                }

                Section {
                    TextEditor(text: $headersText)
                        .frame(minHeight: 80)
                        .font(.system(.footnote, design: .monospaced))
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                } header: {
                    Text("请求头（每行 key: value）")
                } footer: {
                    Text("常用：Cookie、Referer、apiKeys（逗号分隔的密钥池，对应模板中的 {apiKey}）。")
                }
            }
            .formStyle(.grouped)
            .navigationTitle(sourceID == nil ? "新建音源" : "编辑音源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                  || (kind == .keyword ? template.isEmpty : script.isEmpty))
                }
            }
        }
    }

    private func save() {
        var headers: [String: String] = [:]
        for line in headersText.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let parts = trimmed.split(maxSplits: 1, omittingEmptySubsequences: false) { $0 == ":" }
            if parts.count == 2 {
                headers[String(parts[0]).trimmingCharacters(in: .whitespacesAndNewlines)] =
                    String(parts[1]).trimmingCharacters(in: .whitespaces)
            }
        }
        if !platform.isEmpty {
            headers["source"] = platform
        }

        let source = ThirdPartySource(
            id: sourceID ?? UUID().uuidString,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            kind: kind.rawValue,
            template: kind == .keyword ? template.trimmingCharacters(in: .whitespacesAndNewlines) : "",
            urlPath: urlPath.isEmpty ? "url" : urlPath,
            headers: headers,
            quality: quality.rawValue,
            script: kind == .script ? script : nil,
            enabled: enabled
        )
        store.upsert(source)
        dismiss()
    }
}
