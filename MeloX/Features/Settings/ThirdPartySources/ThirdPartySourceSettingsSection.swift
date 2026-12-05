import SwiftUI
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif

// MARK: - 设置页入口
// 用 NavigationLink 而不是 Button + sheet：Form 里的 Section 对 sheet 支持不稳定，
// 导航跳转是 Form 原生能力，不会有 present 宿主问题。

struct ThirdPartySourceSettingsSection: View {
    @ObservedObject private var store = ThirdPartySourceStore.shared

    var body: some View {
        Section {
            Picker("第三方音源", selection: Binding(
                get: { store.playbackMode },
                set: { store.playbackMode = $0 }
            )) {
                ForEach(ThirdPartyPlaybackMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }

            NavigationLink {
                ThirdPartySourceManagerView()
            } label: {
                HStack {
                    Text("管理 / 导入音源")
                    Spacer()
                    Text("\(store.enabledSources.count) 个启用")
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("第三方音源")
        } footer: {
            Text("支持导入 LX Music / BakaMusic 风格的 JS 音源脚本或 URL 模板音源，用于播放失败、仅试听或 VIP 受限歌曲的兜底播放。")
        }
    }
}

// MARK: - 音源管理页
// 保守实现：List + NavigationLink，不用 Form/.formStyle(.grouped)/EditButton/onDelete/onMove。
// 这些组合在部分 iOS 版本上会在页面构建时就崩溃。

struct ThirdPartySourceManagerView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = ThirdPartySourceStore.shared

    @State private var importMode: ThirdPartySourceImportMode = .paste
    @State private var showImportSheet = false
    @State private var showFilePicker = false
    @State private var editingSource: ThirdPartySource?
    @State private var errorMessage: String?
    @State private var diagnosticLines: [String] = []
    @State private var unmServerURL: String = ThirdPartySourceStore.shared.unmServerURL
    @State private var unmTestResult: String?
    @State private var unmTesting = false

    var body: some View {
        List {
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
                Toggle("启用远程 UNM 兜底", isOn: Binding(
                    get: { store.unmRemoteFallbackEnabled },
                    set: { store.unmRemoteFallbackEnabled = $0 }
                ))
                TextField("https://unm.example.com", text: $unmServerURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .keyboardType(.URL)
                    .onChange(of: unmServerURL) { newValue in
                        store.unmServerURL = newValue
                    }
                Toggle("自动匹配音源（服务端轮询）", isOn: Binding(
                    get: { store.unmAutoMatch },
                    set: { store.unmAutoMatch = $0 }
                ))
                Button {
                    let serverURL = store.unmServerURL
                    Task { @MainActor in
                        unmTesting = true
                        let ok = await UnmApiClient.testConnection(serverURL: serverURL)
                        unmTestResult = ok ? "连接成功" : "连接失败，请检查地址或服务"
                        unmTesting = false
                    }
                } label: {
                    HStack {
                        Text(unmTesting ? "测试中…" : "测试连接")
                        Spacer()
                        if let result = unmTestResult {
                            Text(result)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .disabled(unmTesting || store.unmServerURL.isEmpty)
            } header: {
                Text("远程 UNM 服务")
            } footer: {
                Text("填写你自己的 UNM Utils 服务根地址（不带 /match）。本地脚本全部失败时作为兜底换源；留空则不启用。")
            }

            Section {
                if store.sources.isEmpty {
                    Text("还没有音源，先导入一个吧。")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(store.sources) { source in
                        ThirdPartySourceRow(source: source) {
                            editingSource = source
                        }
                    }
                }
            } header: {
                Text("音源列表（\(store.sources.count)）")
            } footer: {
                Text("顺序即尝试顺序，可点「编辑」调整平台与音质。")
            }

            Section("导入音源") {
                Picker("导入方式", selection: $importMode) {
                    ForEach(ThirdPartySourceImportMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)

                Button {
                    if importMode == .file {
                        showFilePicker = true
                    } else {
                        showImportSheet = true
                    }
                } label: {
                    Label(importMode.buttonTitle, systemImage: importMode.systemImage)
                }

                Button {
                    editingSource = ThirdPartySource(name: "", kind: "keyword", template: "")
                } label: {
                    Label("手动新建音源", systemImage: "plus.square")
                }
            }

            Section {
                if diagnosticLines.isEmpty {
                    Text("暂无解析记录。导入音源后播放一首 VIP / 无版权歌曲，再回到这里查看。")
                        .foregroundStyle(.secondary)
                        .font(.footnote)
                } else {
                    ForEach(Array(diagnosticLines.suffix(40)), id: \.self) { line in
                        Text(line)
                            .font(.system(.caption2, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }
                HStack {
                    Button("清空日志") {
                        ThirdPartySourceLog.clear()
                        diagnosticLines = []
                    }
                    Spacer()
                    #if canImport(UIKit)
                    Button("复制日志") {
                        UIPasteboard.general.string = ThirdPartySourceLog.recentLines.joined(separator: "\n")
                    }
                    #endif
                }
                .font(.footnote)
            } header: {
                Text("诊断日志")
            } footer: {
                Text("这里记录音源解析与播放中断恢复过程。排查「切视频后不恢复/恢复又停」时，请复现后回来复制日志发我（含 [恢复诊断] 行）。")
            }
        }
        .onAppear { diagnosticLines = ThirdPartySourceLog.recentLines }
        .navigationTitle("第三方音源")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showImportSheet) {
            ThirdPartySourceImportSheet(mode: importMode)
        }
        // 与 Beans 原版一致：用 UIDocumentPickerViewController(asCopy: true)。
        // asCopy 会把文件复制进 App 沙箱，返回可直接读取的 URL，不需要安全作用域授权；
        // SwiftUI .fileImporter 返回的 URL 在 LiveContainer 里读不到，这是导入无反应的根因。
        #if canImport(UIKit)
        .fullScreenCover(isPresented: $showFilePicker) {
            ThirdPartySourceDocumentPicker(
                onPick: { url in
                    showFilePicker = false
                    importFile(url)
                },
                onCancel: { showFilePicker = false }
            )
            .ignoresSafeArea()
        }
        #endif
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

    /// 与 Beans 原版 importFile 一致：picker 用 asCopy 返回沙箱内可直接读取的 URL。
    private func importFile(_ url: URL) {
        ThirdPartySourceLog.trace("文件导入：\(url.lastPathComponent)")
        do {
            let sources = try ThirdPartySourceImportParser.parse(fileURL: url)
            guard !sources.isEmpty else {
                errorMessage = "文件中没有识别到可用的音源配置（\(url.lastPathComponent)）"
                ThirdPartySourceLog.trace("文件导入失败：未识别到音源")
                return
            }
            let normalized = sources.map { source in
                var updated = source
                updated.id = UUID().uuidString
                return updated
            }
            store.addSources(normalized)
            ThirdPartySourceLog.trace("文件导入成功：\(normalized.count) 个音源")
            importMode = .paste
        } catch {
            errorMessage = "读取或解析文件失败：\(error.localizedDescription)"
            ThirdPartySourceLog.trace("文件导入失败：\(error.localizedDescription)")
        }
    }
}

#if canImport(UIKit)
/// 与 Beans 原版 SourceDocumentPicker 逐行一致。
/// asCopy: true 让系统把文件复制进 App 沙箱，规避 LiveContainer 下 .fileImporter
/// 返回的安全作用域 URL 无法读取的问题。
private struct ThirdPartySourceDocumentPicker: UIViewControllerRepresentable {
    let onPick: (URL) -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: [.json, .plainText, .item],
            asCopy: true
        )
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = false
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let parent: ThirdPartySourceDocumentPicker
        init(_ parent: ThirdPartySourceDocumentPicker) { self.parent = parent }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let url = urls.first else { return }
            parent.onPick(url)
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            parent.onCancel()
        }
    }
}
#endif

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
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(source.name.isEmpty ? "未命名音源" : source.name)
                        .font(.body)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { source.enabled },
                    set: { store.updateEnabled(id: source.id, enabled: $0) }
                ))
                .labelsHidden()
            }
            HStack(spacing: 16) {
                Button("编辑", action: onEdit)
                Button("上移") { store.moveSource(id: source.id, by: -1) }
                Button("下移") { store.moveSource(id: source.id, by: 1) }
                Spacer()
                Button("删除", role: .destructive) {
                    store.removeSource(id: source.id)
                }
            }
            .font(.caption)
        }
        .padding(.vertical, 2)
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
            List {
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
                        Text("粘贴脚本或 JSON 内容本身。支持：完整 LX / BakaMusic 风格 JS 脚本、JSON 音源配置、SERVER_SCRIPT_CONFIG 片段。如果是 http(s) 订阅链接，请切换到「远程 URL」再导入。")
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
                case .file:
                    EmptyView()
                }
            }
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
            List {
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
