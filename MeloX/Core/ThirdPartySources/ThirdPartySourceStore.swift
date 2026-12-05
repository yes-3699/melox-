import Foundation
import Combine
import OSLog

// MARK: - 第三方音源模型（自 Beans Music 移植）
// kind：音源类型标识，"keyword"（URL 模板）/ "script"（LX / Baka 风格 JS 脚本）。
// template：请求 URL 模板，支持 {id}、{source}、{quality} 等占位符。
// headers：可选的请求头与内置元数据（source / apiKeys / qualities 等）。
// quality：默认音质选择。
// script：LX / Baka 风格 JS 脚本内容。
struct ThirdPartySource: Identifiable, Codable, Hashable, Sendable {
    var id = UUID().uuidString
    var name: String
    var kind: String = "keyword"
    var template: String
    var urlPath: String = "url"
    var headers: [String: String] = [:]
    var quality: String = "320k"
    var script: String?
    var enabled: Bool = true

    enum CodingKeys: String, CodingKey {
        case id, name, kind, template, urlPath, headers, quality, script, enabled
    }

    init(
        id: String = UUID().uuidString,
        name: String,
        kind: String = "keyword",
        template: String,
        urlPath: String = "url",
        headers: [String: String] = [:],
        quality: String = "320k",
        script: String? = nil,
        enabled: Bool = true
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.template = template
        self.urlPath = urlPath
        self.headers = headers
        self.quality = quality
        self.script = script
        self.enabled = enabled
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? "未命名音源"
        kind = try container.decodeIfPresent(String.self, forKey: .kind) ?? "keyword"
        template = try container.decodeIfPresent(String.self, forKey: .template) ?? ""
        urlPath = try container.decodeIfPresent(String.self, forKey: .urlPath) ?? "url"
        headers = try container.decodeIfPresent([String: String].self, forKey: .headers) ?? [:]
        quality = try container.decodeIfPresent(String.self, forKey: .quality) ?? headers["quality"] ?? "320k"
        script = try container.decodeIfPresent(String.self, forKey: .script)
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    }
}

// MARK: - 第三方音源播放模式
enum ThirdPartyPlaybackMode: String, CaseIterable, Identifiable, Codable {
    /// 关闭：不使用第三方音源
    case off
    /// 兜底：官方解析失败 / 仅试听 / VIP 受限时使用
    case fallback
    /// 优先：直接使用第三方音源，失败再走官方
    case prefer

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: return "关闭"
        case .fallback: return "失败兜底"
        case .prefer: return "优先使用"
        }
    }
}

// MARK: - 第三方音源音质
enum ThirdPartyAudioQuality: String, CaseIterable, Identifiable, Sendable {
    case kb128 = "128k"
    case kb320 = "320k"
    case flac = "flac"
    case flac24bit = "flac24bit"
    case hires = "hires"
    case atmos = "atmos"
    case atmosPlus = "atmos_plus"
    case master = "master"

    static let storageKey = "melox.thirdPartyAudioQuality"

    var id: String { rawValue }

    /// 兼容第三方脚本常见的音质别名（例如 24bit / lossless）。
    init?(sourceValue: String) {
        let normalized = sourceValue
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        switch normalized {
        case "128", "128k", "low", "standard": self = .kb128
        case "320", "320k", "high", "exhigh": self = .kb320
        case "flac", "lossless": self = .flac
        case "24bit", "flac24", "flac24bit", "hires24": self = .flac24bit
        case "hires", "highres", "high-resolution": self = .hires
        case "atmos", "dolby": self = .atmos
        case "atmosplus", "atmos_plus", "dolbyplus": self = .atmosPlus
        case "master", "masterquality": self = .master
        default: return nil
        }
    }

    var displayName: String {
        switch self {
        case .kb128: return "128k"
        case .kb320: return "320k"
        case .flac: return "无损 FLAC"
        case .flac24bit: return "FLAC 24 位"
        case .hires: return "Hi-Res"
        case .atmos: return "Atmos"
        case .atmosPlus: return "Atmos+"
        case .master: return "Master"
        }
    }

    /// 当前第三方音源优先音质。
    static var current: ThirdPartyAudioQuality {
        UserDefaults.standard.string(forKey: storageKey)
            .flatMap { ThirdPartyAudioQuality(sourceValue: $0) } ?? .kb320
    }

    /// 按第三方接口的平台代码返回可用档位。
    static func supported(providerCode: String) -> [ThirdPartyAudioQuality] {
        switch providerCode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "kw", "mg":
            return [.kb128, .kb320, .flac, .flac24bit, .hires]
        case "kg":
            return [.kb128, .kb320, .flac, .flac24bit, .hires, .atmos, .master]
        case "tx":
            return allCases
        case "wy":
            return [.kb128, .kb320, .flac, .flac24bit, .hires, .atmos, .master]
        case "git":
            return [.kb128, .kb320, .flac]
        default:
            return allCases
        }
    }

    /// 从高到低的降级链。
    var fallbackChain: [ThirdPartyAudioQuality] {
        switch self {
        case .kb128:
            return [.kb128]
        case .kb320:
            return [.kb320, .kb128]
        case .flac:
            return [.flac, .kb320, .kb128]
        case .flac24bit:
            return [.flac24bit, .flac, .kb320, .kb128]
        case .hires:
            return [.hires, .flac24bit, .flac, .kb320, .kb128]
        case .atmos:
            return [.atmos, .hires, .flac24bit, .flac, .kb320, .kb128]
        case .atmosPlus:
            return [.atmosPlus, .atmos, .hires, .flac24bit, .flac, .kb320, .kb128]
        case .master:
            return [.master, .atmosPlus, .atmos, .hires, .flac24bit, .flac, .kb320, .kb128]
        }
    }

    /// 映射到 MeloX 的播放音质展示档位。
    var meloXQuality: MusicQuality? {
        switch self {
        case .kb128: return .standard
        case .kb320: return .high
        case .flac, .flac24bit: return .lossless
        case .hires: return .hiResolution
        case .atmos, .atmosPlus: return .immersiveSurround
        case .master: return .ultraClearMaster
        }
    }
}

// MARK: - 音源日志（同时落盘到 UserDefaults，便于 LiveContainer 内自助诊断）
enum ThirdPartySourceLog {
    static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "MeloX",
        category: "ThirdPartySource"
    )

    private static let diagnosticKey = "melox.thirdParty.diagnosticLog"
    private static let maxLines = 200

    /// 关键节点的诊断日志。UserDefaults 线程安全，App 崩溃后仍保留。
    static func trace(_ message: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let line = "\(formatter.string(from: Date())) \(message)"
        var lines = UserDefaults.standard.stringArray(forKey: diagnosticKey) ?? []
        lines.append(line)
        if lines.count > maxLines {
            lines = Array(lines.suffix(maxLines))
        }
        UserDefaults.standard.set(lines, forKey: diagnosticKey)
    }

    static var recentLines: [String] {
        UserDefaults.standard.stringArray(forKey: diagnosticKey) ?? []
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: diagnosticKey)
    }
}

// MARK: - 第三方音源管理（只保存用户导入的音源配置）
final class ThirdPartySourceStore: ObservableObject {
    static let shared = ThirdPartySourceStore()

    static let playbackModeKey = "melox.thirdPartyPlaybackMode"
    private let presetsKey = "melox.unblock.presets"

    @Published var sources: [ThirdPartySource] {
        didSet { save() }
    }

    var enabledSources: [ThirdPartySource] {
        sources.filter(\.enabled)
    }

    var hasEnabledSources: Bool {
        sources.contains(where: \.enabled)
    }

    /// 播放模式：关闭 / 失败兜底 / 优先使用。
    var playbackMode: ThirdPartyPlaybackMode {
        get {
            ThirdPartyPlaybackMode(
                rawValue: UserDefaults.standard.string(forKey: Self.playbackModeKey) ?? ""
            ) ?? .fallback
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: Self.playbackModeKey)
        }
    }

    // MARK: - 远程 UNM 换源服务（对齐 Melodia SourcePreferences）
    static let unmServerURLKey = "melox.unm.serverURL"
    static let unmRemoteFallbackEnabledKey = "melox.unm.remoteFallbackEnabled"
    static let unmAutoMatchKey = "melox.unm.autoMatch"

    /// 服务地址默认留空，由用户填写（Melodia 同样没有内置公共服务器）。
    var unmServerURL: String {
        get { UserDefaults.standard.string(forKey: Self.unmServerURLKey) ?? "" }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            UserDefaults.standard.set(trimmed, forKey: Self.unmServerURLKey)
            objectWillChange.send()
        }
    }

    /// 是否在本地音源未命中时启用远程 UNM 兜底（默认关闭）。
    var unmRemoteFallbackEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: Self.unmRemoteFallbackEnabledKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.unmRemoteFallbackEnabledKey)
            objectWillChange.send()
        }
    }

    /// 不传 source，由服务端自动轮询（Melodia 默认 true）。
    var unmAutoMatch: Bool {
        get {
            guard UserDefaults.standard.object(forKey: Self.unmAutoMatchKey) != nil else { return true }
            return UserDefaults.standard.bool(forKey: Self.unmAutoMatchKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.unmAutoMatchKey)
            objectWillChange.send()
        }
    }

    var isUnmConfigured: Bool {
        unmRemoteFallbackEnabled && !unmServerURL.isEmpty
    }

    /// 第三方解析是否可用：本地导入音源或远程 UNM 任一启用即可。
    var isThirdPartyResolutionAvailable: Bool {
        hasEnabledSources || isUnmConfigured
    }

    private let defaults = UserDefaults.standard

    private init() {
        if let data = defaults.data(forKey: presetsKey),
           let list = try? JSONDecoder().decode([ThirdPartySource].self, from: data) {
            var seen = Set<String>()
            sources = list.filter { seen.insert($0.id).inserted }
        } else {
            sources = []
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(sources) {
            defaults.set(data, forKey: presetsKey)
        }
    }

    func addSource(_ source: ThirdPartySource) {
        upsert(source)
    }

    func addSources(_ newSources: [ThirdPartySource]) {
        guard !newSources.isEmpty else { return }
        var merged = sources
        for source in newSources {
            if let index = merged.firstIndex(where: { $0.id == source.id }) {
                merged[index] = source
            } else {
                merged.append(source)
            }
        }
        sources = merged
        save()
    }

    func upsert(_ source: ThirdPartySource) {
        var merged = sources
        if let index = merged.firstIndex(where: { $0.id == source.id }) {
            merged[index] = source
        } else {
            merged.append(source)
        }
        sources = merged
        save()
    }

    func moveSource(id: String, by offset: Int) {
        guard let index = sources.firstIndex(where: { $0.id == id }) else { return }
        let target = min(max(0, index + offset), max(0, sources.count - 1))
        guard target != index else { return }
        var reordered = sources
        let item = reordered.remove(at: index)
        reordered.insert(item, at: target)
        sources = reordered
        save()
    }

    func updateEnabled(id: String, enabled: Bool) {
        guard let index = sources.firstIndex(where: { $0.id == id }) else { return }
        var updated = sources
        updated[index].enabled = enabled
        sources = updated
        save()
    }

    @discardableResult
    func removeSource(id: String) -> Bool {
        let originalCount = sources.count
        sources.removeAll { $0.id == id }
        save()
        return sources.count != originalCount
    }
}

// MARK: - 音质能力推断
extension ThirdPartySourceStore {
    func availableThirdPartyQualities() -> [ThirdPartyAudioQuality] {
        let options = enabledSources
            .flatMap { Self.supportedQualities(for: $0) }
            .uniquePreservingOrder()
        return options.isEmpty ? ThirdPartyAudioQuality.allCases : options
    }

    static func supportedQualities(
        for source: ThirdPartySource,
        providerCode: String? = nil
    ) -> [ThirdPartyAudioQuality] {
        let explicit = explicitQualities(
            from: source.headers["qualities"] ?? source.headers["qualityOptions"] ?? source.headers["qualitys"]
        )
        if !explicit.isEmpty {
            if let providerCode {
                let platform = Set(ThirdPartyAudioQuality.supported(providerCode: providerCode))
                return explicit.filter { platform.contains($0) }
            }
            return explicit
        }

        if let script = source.script,
           let explicit = scriptQualities(from: script),
           !explicit.isEmpty {
            if let providerCode {
                let platform = Set(ThirdPartyAudioQuality.supported(providerCode: providerCode))
                return explicit.filter { platform.contains($0) }
            }
            return explicit
        }

        if let providerCode {
            return ThirdPartyAudioQuality.supported(providerCode: providerCode)
        }

        if let sourceProvider = source.headers["source"] ?? source.headers["platform"] {
            return ThirdPartyAudioQuality.supported(providerCode: sourceProvider)
        }

        return ThirdPartyAudioQuality.allCases
    }

    private static func explicitQualities(from raw: String?) -> [ThirdPartyAudioQuality] {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return [] }
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;|/[]\"'"))
        return raw
            .components(separatedBy: separators)
            .compactMap { ThirdPartyAudioQuality(sourceValue: $0) }
            .uniquePreservingOrder()
    }

    private static func scriptQualities(from script: String) -> [ThirdPartyAudioQuality]? {
        let pattern = #"(?i)(?:qualitys?|qualityOptions)\s*[:=]\s*\[([^\]]*)\]"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(
                in: script,
                options: [],
                range: NSRange(script.startIndex..<script.endIndex, in: script)
              ),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: script) else {
            return nil
        }
        return explicitQualities(from: String(script[range]))
    }
}

private extension Array where Element: Hashable {
    func uniquePreservingOrder() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}
