import Foundation
import OSLog

// MARK: - 第三方音源解析调度服务（自 Beans Music 移植，MeloX 为网易云单平台客户端）
// 入口：并发尝试用户导入且启用的音源（脚本音源 + URL 模板音源），最快命中即返回。
// 脚本音源兼容 LX Music / BakaMusic 风格（providerCode 固定为网易云 "wy"）。

enum ThirdPartySourceService {
    struct Resolved: Sendable {
        let url: URL
        let source: String
        let quality: ThirdPartyAudioQuality

        var sourceTitle: String { source }

        init(url: URL, source: String, quality: ThirdPartyAudioQuality = .kb320) {
            self.url = url
            self.source = source
            self.quality = quality
        }
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 7
        config.timeoutIntervalForResource = 12
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    static let providerCode = "wy"

    /// 入口：并发尝试启用音源，返回第一个可用播放地址。
    static func resolve(
        name: String,
        artists: String,
        neteaseID: Int,
        quality: ThirdPartyAudioQuality = .current,
        excludedHosts: Set<String> = []
    ) async -> Resolved? {
        let hasSongIdentity = !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !artists.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard hasSongIdentity, neteaseID > 0 else { return nil }

        let sources = ThirdPartySourceStore.shared.enabledSources
        let sourceSummary = sources.map { source -> String in
            let hasScript = source.script?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            let type = hasScript ? "脚本" : (source.template.isEmpty ? "空" : "模板")
            return "\(source.name)[\(type)]"
        }.joined(separator: "、")
        ThirdPartySourceLog.trace("解析开始：\(name) ID=\(neteaseID) 启用音源=\(sources.count) 明细=\(sourceSummary)")

        // 远程 UNM 是独立通道：没有本地音源时也能单独工作（对齐 Melodia AudioSourceRouter）。
        let store = ThirdPartySourceStore.shared
        let unmEnabled = store.isUnmConfigured
        if unmEnabled {
            ThirdPartySourceLog.trace("远程 UNM 已启用：\(store.unmServerURL)")
        } else if sources.isEmpty {
            ThirdPartySourceLog.trace("没有启用的第三方音源，且远程 UNM 未配置")
            return nil
        }

        // 相同配置只保留每个请求指纹的第一个，避免重复请求同一个服务。
        var seen = Set<String>()
        let uniqueSources = sources.filter { seen.insert(requestFingerprint(for: $0)).inserted }

        // 慢源/失效源不要拖住播放：全部候选一起请求，最快命中的播放地址直接返回。
        return await withTaskGroup(of: Resolved?.self) { group in
            if unmEnabled {
                // 只捕获纯值，避免把 ObservableObject 带进 @Sendable 闭包。
                let serverURL = store.unmServerURL
                let autoMatch = store.unmAutoMatch
                let provider = providerCode
                group.addTask {
                    guard let matched = await UnmApiClient.matchSong(
                        serverURL: serverURL,
                        songID: neteaseID,
                        source: autoMatch ? nil : provider
                    ) else { return nil }
                    return Resolved(
                        url: matched.url,
                        source: "远程 UNM (\(matched.source ?? "auto"))",
                        quality: .kb320
                    )
                }
            }
            for source in uniqueSources {
                group.addTask {
                    // 内联判断，避免在 @Sendable 闭包中调用可能被推断为 @MainActor 的静态方法。
                    let kind = source.kind.lowercased()
                    let isScript = kind.contains("script")
                        || source.script?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                    if isScript {
                        return await scriptSourceRequest(
                            source: source,
                            name: name,
                            artists: artists,
                            neteaseID: neteaseID,
                            preferredQuality: quality,
                            excludedHosts: excludedHosts
                        )
                    }
                    return await presetSourceRequest(
                        source: source,
                        name: name,
                        artists: artists,
                        neteaseID: neteaseID,
                        preferredQuality: quality,
                        excludedHosts: excludedHosts
                    )
                }
            }
            for await result in group {
                if let result {
                    ThirdPartySourceLog.trace("命中音源：\(result.source) \(safeURLSummary(result.url))")
                    group.cancelAll()
                    return result
                }
            }
            ThirdPartySourceLog.trace("全部音源未命中：\(name)")
            return nil
        }
    }

    // MARK: - URL 模板音源

    private static func presetSourceRequest(
        source: ThirdPartySource,
        name: String,
        artists: String,
        neteaseID: Int,
        preferredQuality: ThirdPartyAudioQuality,
        excludedHosts: Set<String>
    ) async -> Resolved? {
        guard !source.template.isEmpty else { return nil }
        if let provider = source.headers["source"], !provider.isEmpty, provider != providerCode {
            return nil
        }
        guard neteaseID > 0 else { return nil }
        let songIDs = [String(neteaseID)]

        let apiKeys = orderedAPIKeys(for: source)
        let apiKeyPlaceholders = ["{apiKey}", "{apikey}", "{key}"]
        let requiresAPIKey = apiKeyPlaceholders.contains { source.template.contains($0) }
        if requiresAPIKey && apiKeys.isEmpty {
            ThirdPartySourceLog.logger.debug("第三方音源缺少请求密钥：\(source.name)，已跳过请求")
            return nil
        }

        for songID in songIDs {
            var baseURLString = source.template
            let idValues: [String: String] = [
                "{id}": songID,
                "{songId}": songID,
                "{songid}": songID,
                "{songID}": songID,
                "{songmid}": songID,
                "{mid}": songID,
                "{hash}": songID
            ]
            for (placeholder, value) in idValues {
                baseURLString = baseURLString.replacingOccurrences(of: placeholder, with: value)
            }
            baseURLString = baseURLString.replacingOccurrences(of: "{source}", with: providerCode)
            baseURLString = baseURLString.replacingOccurrences(of: "{name}", with: urlEncoded(name))
            let keyword = ([name, artists].filter { !$0.isEmpty }).joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            baseURLString = baseURLString.replacingOccurrences(of: "{keyword}", with: urlEncoded(keyword))
            baseURLString = baseURLString.replacingOccurrences(of: "{artist}", with: urlEncoded(artists))

            for (qualityIndex, quality) in qualityCandidates(for: source, preferredQuality: preferredQuality).enumerated() {
                if qualityIndex > 0 {
                    ThirdPartySourceLog.logger.debug("第三方音源自动降级：\(source.name) 音质=\(quality)")
                }
                let urlString = replacingQualityPlaceholders(in: baseURLString, with: quality)
                let keyLabel = " 音质=\(quality)"
                if !apiKeys.isEmpty {
                    for (originalIndex, apiKey) in apiKeys {
                        let keyedURLString = apiKeyPlaceholders.reduce(urlString) { result, placeholder in
                            result.replacingOccurrences(of: placeholder, with: urlEncoded(apiKey))
                        }
                        guard let url = URL(string: keyedURLString) else { continue }
                        if let resolved = await presetSourceRequestOnce(
                            source: source,
                            url: url,
                            apiKey: apiKey,
                            keyIndex: originalIndex + 1,
                            keyTotal: apiKeys.count,
                            quality: quality,
                            keyLabel: keyLabel,
                            excludedHosts: excludedHosts
                        ) {
                            rememberWorkingKey(originalIndex, for: source)
                            return resolved
                        }
                    }
                } else if !requiresAPIKey,
                          let url = URL(string: urlString),
                          let resolved = await presetSourceRequestOnce(
                            source: source,
                            url: url,
                            apiKey: nil,
                            keyIndex: 0,
                            keyTotal: 0,
                            quality: quality,
                            keyLabel: keyLabel,
                            excludedHosts: excludedHosts
                          ) {
                    return resolved
                }
            }
        }

        if !apiKeys.isEmpty {
            ThirdPartySourceLog.logger.debug("第三方音源全部密钥未命中：\(source.name) 共 \(apiKeys.count) 个")
        }
        return nil
    }

    private static func presetSourceRequestOnce(
        source: ThirdPartySource,
        url: URL,
        apiKey: String?,
        keyIndex: Int,
        keyTotal: Int,
        quality: String,
        keyLabel: String,
        excludedHosts: Set<String>
    ) async -> Resolved? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 7
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("MeloX-UserSource/1.0", forHTTPHeaderField: "User-Agent")
        if let apiKey, !apiKey.isEmpty {
            request.setValue(apiKey, forHTTPHeaderField: "X-API-Key")
        }
        let fullKeyLabel = (keyTotal > 1 ? " 密钥=\(keyIndex)/\(keyTotal)" : "") + keyLabel
        let metadataKeys: Set<String> = [
            "source", "quality", "qualities", "qualityOptions", "qualitys",
            "br", "level", "apiKey", "apiKeys", "apiKeyQuery"
        ]
        for (key, value) in source.headers where !metadataKeys.contains(key) {
            let resolvedValue = value
                .replacingOccurrences(of: "{quality}", with: quality)
                .replacingOccurrences(of: "{source}", with: source.headers["source"] ?? "")
            request.setValue(resolvedValue, forHTTPHeaderField: key)
        }
        request.setValue(quality, forHTTPHeaderField: "quality")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            ThirdPartySourceLog.trace("请求失败：\(source.name)\(fullKeyLabel) \(error.localizedDescription)")
            return nil
        }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            ThirdPartySourceLog.trace("HTTP \(status)：\(source.name)\(fullKeyLabel) 域名=\(url.host ?? "?")（模板源）")
            return nil
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            ThirdPartySourceLog.trace("响应格式错误：\(source.name)\(fullKeyLabel)")
            return nil
        }
        if let code = responseCode(from: obj), code != 0 && code != 200 {
            let message = obj["message"] as? String ?? obj["msg"] as? String ?? "code=\(code)"
            ThirdPartySourceLog.trace("接口返回失败：\(source.name)\(fullKeyLabel) \(message)")
            return nil
        }
        guard let value = valueAtAnyPath(obj, source.urlPath),
              let resolvedURL = value as? String, !resolvedURL.isEmpty,
              let rawPlayURL = URL(string: resolvedURL),
              let playURL = playablePlaybackURL(from: rawPlayURL, source: source, keyLabel: fullKeyLabel, excludedHosts: excludedHosts) else {
            ThirdPartySourceLog.trace("响应无播放地址：\(source.name)\(fullKeyLabel) 路径=\(source.urlPath)")
            return nil
        }
        if rawPlayURL != playURL {
            ThirdPartySourceLog.logger.debug(
                "第三方音源切换 QQ CDN 节点：\(rawPlayURL.host ?? "?") -> \(playURL.host ?? "?")"
            )
        }
        ThirdPartySourceLog.logger.info("第三方音源命中：\(source.name)\(fullKeyLabel)")
        return Resolved(
            url: playURL,
            source: source.name,
            quality: ThirdPartyAudioQuality(sourceValue: quality) ?? .kb320
        )
    }

    /// 部分第三方接口会固定返回不稳定的 QQ CDN 节点。
    /// 不在这里做 Range 探测：部分 QQ CDN 会拒绝探测请求，但播放器
    /// 带完整请求头后仍可正常播放。实际失败由播放器反馈，再换下一个节点。
    private static func playablePlaybackURL(from rawURL: URL, source: ThirdPartySource, keyLabel: String, excludedHosts: Set<String>) -> URL? {
        let candidates = qqPlaybackURLCandidates(for: rawURL)
        for candidate in candidates {
            guard let host = candidate.host?.lowercased() else { continue }
            if excludedHosts.contains(host) {
                ThirdPartySourceLog.logger.debug(
                    "第三方音源跳过已失败节点：\(source.name)\(keyLabel) 域名=\(host)"
                )
                continue
            }
            ThirdPartySourceLog.logger.debug("第三方音源选择播放地址：\(source.name)\(keyLabel) \(safeURLSummary(candidate))")
            return candidate
        }
        return nil
    }

    private static func qqPlaybackURLCandidates(for url: URL) -> [URL] {
        guard let host = url.host?.lowercased(), isQQPlaybackHost(host) else {
            return [url]
        }
        let hosts = [
            host,
            "isure6.ptqqmusic.gitv.tv",
            "isure.stream.qqmusic.qq.com",
            "dl.stream.qqmusic.qq.com",
            "ws.stream.qqmusic.qq.com",
            "streamoc.music.tc.qq.com"
        ]
        var seen = Set<String>()
        return hosts.compactMap { replacement in
            guard seen.insert(replacement).inserted else { return nil }
            return replacingHost(of: url, with: replacement)
        }
    }

    private static func replacingHost(of url: URL, with replacementHost: String) -> URL? {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.host = replacementHost
        return components?.url ?? url
    }

    private static func isQQPlaybackHost(_ host: String) -> Bool {
        host.contains("qq.com") || host.contains("qqmusic") || host.contains("ptqqmusic") || host.contains("gitv.tv")
    }

    // MARK: - 脚本音源

    private static func scriptSourceRequest(
        source: ThirdPartySource,
        name: String,
        artists: String,
        neteaseID: Int,
        preferredQuality: ThirdPartyAudioQuality,
        excludedHosts: Set<String>
    ) async -> Resolved? {
        guard let script = source.script?.trimmingCharacters(in: .whitespacesAndNewlines), !script.isEmpty else { return nil }
        // 与 Beans 原版一致：脚本音源不受平台头限制（isScriptSource 永远放行），
        // 很多 LX 脚本注释头写 source: tx / all，硬编码 wy 过滤会误杀它们。
        guard neteaseID > 0 else { return nil }

        let qualities = qualityCandidates(for: source, preferredQuality: preferredQuality)
        for (qualityIndex, quality) in qualities.enumerated() {
            if qualityIndex > 0 {
                ThirdPartySourceLog.logger.debug("脚本音源自动降级：\(source.name) 音质=\(quality)")
            }
            if let resolved = await LXScriptSourceRunner.shared.resolve(
                source: source,
                script: script,
                songID: String(neteaseID),
                name: name,
                artists: artists,
                quality: quality,
                excludedHosts: excludedHosts
            ) {
                ThirdPartySourceLog.trace("脚本音源命中：\(source.name) 音质=\(quality)")
                return resolved
            }
        }
        ThirdPartySourceLog.trace("脚本音源未返回播放地址：\(source.name)")
        return nil
    }

    // MARK: - 共用工具

    private static func replacingQualityPlaceholders(in template: String, with quality: String) -> String {
        ["{quality}", "{br}", "{level}"].reduce(template) { result, placeholder in
            result.replacingOccurrences(of: placeholder, with: quality)
        }
    }

    private static func qualityCandidates(for source: ThirdPartySource, preferredQuality: ThirdPartyAudioQuality) -> [String] {
        let provider = providerCode
        let supported = Set(ThirdPartySourceStore.supportedQualities(for: source, providerCode: provider))
        let platformSupported = Set(ThirdPartyAudioQuality.supported(providerCode: provider))
        let sourceDefault = ThirdPartyAudioQuality(sourceValue: source.quality)
        let platformDefault = ThirdPartyAudioQuality.kb320

        var ordered: [ThirdPartyAudioQuality] = []
        ordered.append(contentsOf: preferredQuality.fallbackChain)
        if let sourceDefault, sourceDefault != preferredQuality {
            ordered.append(contentsOf: sourceDefault.fallbackChain)
        }
        if platformDefault != preferredQuality && platformDefault != sourceDefault {
            ordered.append(contentsOf: platformDefault.fallbackChain)
        }

        let filtered = ordered.filter {
            platformSupported.contains($0) && (supported.isEmpty || supported.contains($0))
        }
        var seen = Set<String>()
        let result = filtered.compactMap { quality -> String? in
            let trimmed = quality.rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty || !seen.insert(trimmed).inserted ? nil : trimmed
        }
        if !result.isEmpty { return result }

        // 若源只声明了非标准档位，至少尝试它声明过的档位，不越过能力表强行请求未知音质。
        if !supported.isEmpty {
            return ThirdPartySourceStore
                .supportedQualities(for: source, providerCode: provider)
                .map(\.rawValue)
        }

        var fallbackSeen = Set<String>()
        return ordered.compactMap { quality -> String? in
            let trimmed = quality.rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty || !fallbackSeen.insert(trimmed).inserted ? nil : trimmed
        }
    }

    /// 第三方播放地址的请求头，对齐 Beans 原版 setupPlayer：
    /// 各平台 CDN 需要对应 Referer / UA，缺少时会被防盗链拒绝（典型表现：
    /// 进入 playing 后立刻 -11849 / 403，听起来像"放不出来"）。
    static func playbackHeaders(for url: URL) -> [String: String] {
        let host = url.host?.lowercased() ?? ""
        if host.contains("qq.com") || host.contains("qqmusic") || host.contains("gitv.tv") {
            return [
                "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:80.0) Gecko/20100101 Firefox/80.0",
                "Referer": "https://y.qq.com/"
            ]
        }
        if host.contains("kugou.com") || host.contains("kgimg.com") {
            return [
                "User-Agent": "Android15-1070-11440-46-0-DiscoveryDRADProtocol-wifi",
                "Referer": "https://www.kugou.com/"
            ]
        }
        // 对齐 Beans 原版：网易云 126.net 不加自定义头（AVPlayerItem(url:) 直连）。
        // 之前自创的 Referer/UA 会让格式探测与实际播放两次请求拿到不同结果，
        // 诱发 AudioConverter SIGBUS，故移除。
        return [:]
    }

    private static func safeURLSummary(_ url: URL) -> String {
        let host = url.host ?? "?"
        let path = url.path.isEmpty ? "/" : url.path
        let shortPath = path.count > 72 ? String(path.prefix(72)) + "..." : path
        return "\(host)\(shortPath)"
    }

    private static func requestFingerprint(for source: ThirdPartySource) -> String {
        let headers = source.headers
            .filter { $0.key != "source" }
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: "&")
        let scriptFingerprint = source.script?.hashValue.description ?? ""
        return "\(source.template)|\(source.urlPath)|\(headers)|\(source.quality)|\(scriptFingerprint)"
    }

    private static func sourceAPIKeys(for source: ThirdPartySource) -> [String] {
        var keys: [String] = []
        if let raw = source.headers["apiKeys"], !raw.isEmpty {
            keys.append(contentsOf: raw
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty })
        }
        if let raw = source.headers["apiKey"]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            keys.append(raw)
        }
        var seen = Set<String>()
        return keys.filter { seen.insert($0).inserted }
    }

    private static func orderedAPIKeys(for source: ThirdPartySource) -> [(Int, String)] {
        let keys = sourceAPIKeys(for: source)
        var seen = Set<String>()
        let unique = keys.enumerated().compactMap { index, key -> (Int, String)? in
            seen.insert(key).inserted ? (index, key) : nil
        }
        let preferred = UserDefaults.standard.integer(forKey: preferredKeyIndexDefaultsKey(for: source))
        guard let hit = unique.firstIndex(where: { $0.0 == preferred }), hit > 0 else {
            return unique
        }
        var reordered = unique
        let item = reordered.remove(at: hit)
        reordered.insert(item, at: 0)
        return reordered
    }

    private static func rememberWorkingKey(_ index: Int, for source: ThirdPartySource) {
        UserDefaults.standard.set(index, forKey: preferredKeyIndexDefaultsKey(for: source))
    }

    private static func preferredKeyIndexDefaultsKey(for source: ThirdPartySource) -> String {
        "melox.unblock.preferredKeyIndex.\(source.id)"
    }

    private static func responseCode(from object: [String: Any]) -> Int? {
        if let code = object["code"] as? Int {
            return code
        }
        if let code = object["code"] as? NSNumber {
            return code.intValue
        }
        if let code = object["code"] as? String {
            return Int(code)
        }
        return nil
    }

    /// 多个点分路径取值：data.music|data.url|url。
    private static func valueAtAnyPath(_ obj: Any, _ paths: String) -> Any? {
        for path in paths.split(separator: "|") {
            if let value = valueAtPath(obj, String(path)) {
                return value
            }
        }
        return nil
    }

    /// 点分路径取值：url / data.url / data.audioUrl ...
    private static func valueAtPath(_ obj: Any, _ path: String) -> Any? {
        var current: Any = obj
        for key in path.split(separator: ".") {
            if let dict = current as? [String: Any], let next = dict[String(key)] {
                current = next
            } else if let dict = current as? NSDictionary, let next = dict[String(key)] {
                current = next
            } else {
                return nil
            }
        }
        return current
    }

    private static func urlEncoded(_ string: String) -> String {
        string.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? string
    }
}
