import Foundation
import OSLog

// MARK: - 远程 UNM 换源客户端
// 参考 Melodia core/source/UnmApiClient.kt：
//   GET {server}/match?id={songId}&source={source?}
//   响应 {code: 200, data: {url, source}}
//   - 网络异常最多尝试 2 次，业务失败不重试
//   - 返回试听片段（musicrep-ts）视为未命中
//   - 服务连通性测试：GET {server}/inner/version

struct UnmMatchResult: Sendable {
    let url: URL
    let source: String?
}

enum UnmApiClient {

    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        // Melodia 的 unmClient 读取超时 30s：上游需实时解析，不能比官方 API 更短。
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 35
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    private static let maxAttempts = 2

    /// 匹配歌曲并返回播放直链。source 为空时由服务端自动轮询（对应 Melodia 的 unmAutoMatch）。
    static func matchSong(serverURL: String, songID: Int, source: String? = nil) async -> UnmMatchResult? {
        guard let base = normalizedBase(serverURL) else { return nil }

        var components = URLComponents(string: base + "/match")
        var queryItems = [URLQueryItem(name: "id", value: String(songID))]
        if let source, !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            queryItems.append(URLQueryItem(name: "source", value: source))
        }
        components?.queryItems = queryItems
        guard let url = components?.url else { return nil }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Melodia/1.0", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        for attempt in 1...maxAttempts {
            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else { return nil }
                guard (200..<300).contains(http.statusCode) else {
                    ThirdPartySourceLog.trace("远程 UNM HTTP \(http.statusCode)：\(safeSummary(url))")
                    return nil
                }

                let parsed = try? JSONSerialization.jsonObject(with: data)
                guard let object = parsed as? [String: Any],
                      let code = (object["code"] as? NSNumber)?.intValue,
                      code == 200,
                      let payload = object["data"] as? [String: Any],
                      let urlText = (payload["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !urlText.isEmpty,
                      urlText.hasPrefix("http://") || urlText.hasPrefix("https://"),
                      let playURL = URL(string: urlText) else {
                    let message = ((parsed as? [String: Any])?["message"] as? String) ?? ""
                    ThirdPartySourceLog.trace("远程 UNM 返回无效数据：\(safeSummary(url)) \(message)")
                    return nil
                }

                if isTrialPlayURL(playURL) {
                    ThirdPartySourceLog.trace("远程 UNM 返回试听片段，跳过：\(safeSummary(playURL))")
                    return nil
                }

                let matchedSource = (payload["source"] as? String) ?? source
                ThirdPartySourceLog.trace("远程 UNM 命中：\(matchedSource ?? "auto") \(safeSummary(playURL))")
                return UnmMatchResult(url: playURL, source: matchedSource)
            } catch let error as URLError {
                // 仅网络异常重试；服务端业务失败（非 2xx / 解析失败）直接判未命中。
                ThirdPartySourceLog.trace("远程 UNM 网络异常 第\(attempt)/\(maxAttempts)次：\(error.localizedDescription)")
                if attempt == maxAttempts { return nil }
            } catch {
                ThirdPartySourceLog.trace("远程 UNM 请求异常：\(error.localizedDescription)")
                return nil
            }
        }
        return nil
    }

    /// 设置页「测试连接」：对应 Melodia 的 /inner/version 探测。
    static func testConnection(serverURL: String) async -> Bool {
        guard let base = normalizedBase(serverURL),
              let url = URL(string: base + "/inner/version") else { return false }
        do {
            let (data, response) = try await session.data(for: URLRequest(url: url))
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode) else { return false }
            let text = String(data: data, encoding: .utf8) ?? ""
            return text.localizedCaseInsensitiveContains("version") || text.contains("200")
        } catch {
            return false
        }
    }

    private static func normalizedBase(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func isTrialPlayURL(_ url: URL) -> Bool {
        url.absoluteString.localizedCaseInsensitiveContains("musicrep-ts")
    }

    private static func safeSummary(_ url: URL) -> String {
        "\(url.host ?? "?")\(url.path.isEmpty ? "/" : url.path)"
    }
}
