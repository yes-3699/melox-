import Foundation
import OSLog
import JavaScriptCore
import CommonCrypto

// MARK: - JS 桥接协议（自 Beans Music 移植，适配 MeloX）

@objc protocol MeloXLXScriptBufferExports: JSExport {
    func from(_ text: String, _ encoding: String) -> NSDictionary
    func bufToString(_ buffer: JSValue?, _ encoding: String) -> String
}

@objc protocol MeloXLXScriptUtilsExports: JSExport {
    var buffer: MeloXLXScriptBufferBridge { get }
    var crypto: MeloXLXScriptCryptoBridge { get }
}

@objc protocol MeloXLXScriptCryptoExports: JSExport {
    func md5(_ value: String) -> String
    func aesEncrypt(_ data: String, _ mode: String, _ key: String, _ iv: String) -> NSDictionary
}

@objc protocol MeloXLXScriptBridgeExports: JSExport {
    func request(_ url: String, _ options: JSValue?, _ callback: JSValue?)
    func on(_ event: String, _ handler: JSValue)
    func send(_ event: String, _ payload: JSValue?)
    var EVENT_NAMES: NSDictionary { get }
    var env: NSDictionary { get }
    var utils: MeloXLXScriptUtilsBridge { get }
    var version: String { get }
    var currentScriptInfo: NSDictionary { get }
}

@objc protocol MeloXLXScriptDoneExports: JSExport {
    func resolve(_ value: JSValue?)
    func reject(_ value: JSValue?)
}

// MARK: - Buffer 桥

final class MeloXLXScriptBufferBridge: NSObject, MeloXLXScriptBufferExports {
    func from(_ text: String, _ encoding: String) -> NSDictionary {
        Self.dictionary(for: data(from: text, encoding: encoding))
    }

    func bufToString(_ buffer: JSValue?, _ encoding: String) -> String {
        guard let data = data(from: buffer) else {
            return buffer?.toString() ?? ""
        }
        switch encoding.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "base64":
            return data.base64EncodedString()
        case "hex":
            return data.map { String(format: "%02x", $0) }.joined()
        case "utf-8", "utf8":
            return String(data: data, encoding: .utf8) ?? ""
        default:
            return String(data: data, encoding: .utf8) ?? ""
        }
    }

    static func dictionary(for data: Data) -> NSDictionary {
        [
            "__meloxBuffer": true,
            "base64": data.base64EncodedString(),
            "hex": data.map { String(format: "%02x", $0) }.joined(),
            "text": String(data: data, encoding: .utf8) ?? ""
        ]
    }

    private func data(from text: String, encoding: String) -> Data {
        switch encoding.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "base64":
            return Data(base64Encoded: text, options: [.ignoreUnknownCharacters]) ?? Data()
        case "hex":
            var value = text
                .replacingOccurrences(of: "0x", with: "")
                .replacingOccurrences(of: " ", with: "")
                .replacingOccurrences(of: "\n", with: "")
                .replacingOccurrences(of: "\r", with: "")
            if !value.count.isMultiple(of: 2) {
                value = "0" + value
            }
            var result = Data()
            var index = value.startIndex
            while index < value.endIndex {
                let next = value.index(index, offsetBy: 2)
                if let byte = UInt8(value[index..<next], radix: 16) {
                    result.append(byte)
                }
                index = next
            }
            return result
        default:
            return Data(text.utf8)
        }
    }

    private func data(from buffer: JSValue?) -> Data? {
        guard let object = buffer?.toObject() else { return nil }
        let dictionary: [String: Any]
        if let value = object as? [String: Any] {
            dictionary = value
        } else if let value = object as? NSDictionary {
            dictionary = value.reduce(into: [String: Any]()) { result, pair in
                if let key = pair.key as? String {
                    result[key] = pair.value
                }
            }
        } else if let text = object as? String {
            return Data(text.utf8)
        } else {
            return nil
        }

        if let base64 = dictionary["base64"] as? String,
           let data = Data(base64Encoded: base64, options: [.ignoreUnknownCharacters]) {
            return data
        }
        if let hex = dictionary["hex"] as? String {
            return data(from: hex, encoding: "hex")
        }
        if let text = dictionary["text"] as? String {
            return Data(text.utf8)
        }
        return nil
    }
}

final class MeloXLXScriptUtilsBridge: NSObject, MeloXLXScriptUtilsExports {
    let buffer = MeloXLXScriptBufferBridge()
    let crypto = MeloXLXScriptCryptoBridge()
}

// MARK: - Crypto 桥（CommonCrypto：MD5 + AES-ECB/CBC）

final class MeloXLXScriptCryptoBridge: NSObject, MeloXLXScriptCryptoExports {
    func md5(_ value: String) -> String {
        let data = Data(value.utf8)
        var digest = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        data.withUnsafeBytes { buffer in
            _ = CC_MD5(buffer.baseAddress, CC_LONG(data.count), &digest)
        }
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    func aesEncrypt(_ data: String, _ mode: String, _ key: String, _ iv: String) -> NSDictionary {
        let input = Data(data.utf8)
        let keyData = normalize(Data(key.utf8))
        let ivData = normalize(Data(iv.utf8))
        let usesECB = mode.lowercased().contains("ecb")
        let options = usesECB
            ? CCOptions(kCCOptionPKCS7Padding | kCCOptionECBMode)
            : CCOptions(kCCOptionPKCS7Padding)

        var output = [UInt8](repeating: 0, count: input.count + kCCBlockSizeAES128)
        var outputLength: size_t = 0
        let status = keyData.withUnsafeBytes { keyBytes in
            ivData.withUnsafeBytes { ivBytes in
                input.withUnsafeBytes { inputBytes in
                    CCCrypt(
                        CCOperation(kCCEncrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        options,
                        keyBytes.baseAddress,
                        keyData.count,
                        usesECB ? nil : ivBytes.baseAddress,
                        inputBytes.baseAddress,
                        input.count,
                        &output,
                        output.count,
                        &outputLength
                    )
                }
            }
        }
        guard status == kCCSuccess else {
            return MeloXLXScriptBufferBridge.dictionary(for: Data())
        }
        return MeloXLXScriptBufferBridge.dictionary(for: Data(output.prefix(outputLength)))
    }

    private func normalize(_ data: Data) -> Data {
        if data.count == kCCKeySizeAES128 {
            return data
        }
        if data.count > kCCKeySizeAES128 {
            return data.prefix(kCCKeySizeAES128)
        }
        return data + Data(repeating: 0, count: kCCKeySizeAES128 - data.count)
    }
}

final class MeloXLXScriptDoneBridge: NSObject, MeloXLXScriptDoneExports {
    var onResolve: ((Any?) -> Void)?
    var onReject: ((String) -> Void)?
    private var finished = false

    func resolve(_ value: JSValue?) {
        guard !finished else { return }
        finished = true
        onResolve?(value?.toObject())
    }

    func reject(_ value: JSValue?) {
        guard !finished else { return }
        finished = true
        onReject?(value?.toString() ?? "Script rejected")
    }
}

// MARK: - lx 桥（脚本通过 lx.request / lx.on 访问原生网络与事件）

final class MeloXLXScriptBridge: NSObject, MeloXLXScriptBridgeExports {
    private let runtimeQueue: DispatchQueue
    private let session: URLSession
    weak var runtime: MeloXLXScriptRuntime?

    let EVENT_NAMES: NSDictionary = [
        "request": "request",
        "inited": "inited",
        "updateAlert": "updateAlert"
    ]

    let env: NSDictionary = [
        "platform": "ios",
        "os": "iOS",
        "device": "iPhone",
        "isMobile": true
    ]

    let utils = MeloXLXScriptUtilsBridge()
    let version: String
    let currentScriptInfo: NSDictionary

    init(runtimeQueue: DispatchQueue, source: ThirdPartySource, script: String) {
        self.runtimeQueue = runtimeQueue
        // 严格对齐 Beans：LX 脚本生态以 1.6.5.x 为版本基准，脚本普遍用 lx.version
        // 判断兼容性并决定注册哪些解析入口/走哪条 API 分支。绝不能把 MeloX 自己的
        // App 版本号（2.0）传给脚本，否则脚本会判定版本不兼容导致全部音源失效。
        self.version = "1.6.5.1"
        // 对齐 Melodia LxPluginEngine.runScript + lxScriptInfoJs：
        // 从脚本注释头解析 name/description/version/author 注入 currentScriptInfo。
        // 部分脚本会读这些字段决定是否启用某接口/校验授权。
        let header = Self.parseScriptHeader(script)
        self.currentScriptInfo = [
            "name": header["name"] ?? source.name,
            "description": header["description"] ?? "",
            "version": header["version"] ?? (source.headers["version"] ?? ""),
            "author": header["author"] ?? "",
            "rawScript": script
        ]
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 12
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: config)
    }

    func request(_ url: String, _ options: JSValue?, _ callback: JSValue?) {
        guard let callback else { return }
        let requestOptions = dictionary(from: options?.toObject())
        guard let requestURL = URL(string: url) else {
            runtimeQueue.async {
                callback.call(withArguments: [["message": "Invalid URL"], NSNull()])
            }
            return
        }

        var request = URLRequest(url: requestURL)
        request.httpMethod = (requestOptions["method"] as? String)?.uppercased() ?? "GET"
        if let timeout = requestOptions["timeout"] as? NSNumber {
            request.timeoutInterval = timeout.doubleValue / 1000.0 > 0 ? timeout.doubleValue / 1000.0 : request.timeoutInterval
        } else if let timeout = requestOptions["timeout"] as? Double {
            request.timeoutInterval = timeout > 0 ? timeout / 1000.0 : request.timeoutInterval
        }

        let headers = dictionary(from: requestOptions["headers"])
        if !headers.isEmpty {
            for (key, value) in headers {
                request.setValue(String(describing: value), forHTTPHeaderField: key)
            }
        }
        if request.value(forHTTPHeaderField: "User-Agent") == nil {
            request.setValue("lx-music", forHTTPHeaderField: "User-Agent")
        }
        if let body = requestOptions["body"] {
            if let bodyData = body as? Data {
                request.httpBody = bodyData
            } else if let string = body as? String {
                request.httpBody = string.data(using: .utf8)
            } else {
                let dict = dictionary(from: body)
                if dict["__meloxBuffer"] as? Bool == true,
                   let base64 = dict["base64"] as? String {
                    request.httpBody = Data(base64Encoded: base64, options: [.ignoreUnknownCharacters])
                } else if JSONSerialization.isValidJSONObject(dict),
                          let data = try? JSONSerialization.data(withJSONObject: dict) {
                    request.httpBody = data
                    if request.value(forHTTPHeaderField: "Content-Type") == nil {
                        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    }
                }
            }
        }

        session.dataTask(with: request) { [weak self] data, response, error in
            guard let self else { return }
            self.runtimeQueue.async {
                if let error {
                    ThirdPartySourceLog.trace("lx.request 网络失败：\(error.localizedDescription) url=\(String(url.prefix(120)))")
                    callback.call(withArguments: [["message": error.localizedDescription], NSNull()])
                    return
                }
                guard let http = response as? HTTPURLResponse else {
                    ThirdPartySourceLog.trace("lx.request 无 HTTP 响应：\(String(url.prefix(120)))")
                    callback.call(withArguments: [["message": "No HTTP response"], NSNull()])
                    return
                }
                if http.statusCode >= 400 {
                    ThirdPartySourceLog.trace("lx.request HTTP \(http.statusCode)：\(String(url.prefix(120)))")
                }
                let parsed = self.parseBody(data)
                let responseType = requestOptions["responseType"] as? String
                let body: Any = responseType?.lowercased() == "text" ? parsed.text : parsed.value
                let headers = http.allHeaderFields.reduce(into: [String: String]()) { result, pair in
                    result[String(describing: pair.key)] = String(describing: pair.value)
                }
                let responseObject: [String: Any] = [
                    "statusCode": http.statusCode,
                    "headers": headers,
                    "body": body,
                    "bodyText": parsed.text,
                    "ok": (200..<300).contains(http.statusCode)
                ]
                // 对齐 Melodia LxScriptHost.handleHttp：只有网络层抛异常才算错误；
                // HTTP 状态码 >=400 仍把响应体照常回传给脚本（部分接口错误体里
                // 也带可用数据/明确错误信息，脚本需要自行判断）。
                // 同时按 Melodia 的 __melodia_handle_http_response 传第 3 个参数 body。
                callback.call(withArguments: [NSNull(), responseObject, body])
            }
        }.resume()
    }

    func on(_ event: String, _ handler: JSValue) {
        runtime?.register(handler: handler, for: event)
    }

    func send(_ event: String, _ payload: JSValue?) {
        runtime?.receive(event: event, payload: payload?.toObject())
    }

    private func parseBody(_ data: Data?) -> (value: Any, text: String) {
        guard let data else { return (NSNull(), "") }
        let text = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .utf16)
            ?? data.base64EncodedString()
        if let json = try? JSONSerialization.jsonObject(with: data) {
            return (json, text)
        }
        return (text, text)
    }

    private func dictionary(from raw: Any?) -> [String: Any] {
        if let value = raw as? [String: Any] {
            return value
        }
        if let value = raw as? NSDictionary {
            return value.reduce(into: [String: Any]()) { result, pair in
                if let key = pair.key as? String {
                    result[key] = pair.value
                }
            }
        }
        return [:]
    }

    /// 对齐 Melodia LxScriptSupport.parseScriptHeader：从脚本前 50 行注释头
    /// 解析 @name / @description / @version / @author。
    private static func parseScriptHeader(_ script: String) -> [String: String] {
        var result: [String: String] = [:]
        let keys = ["@name", "@description", "@version", "@author"]
        for line in script.split(separator: "\n").prefix(50) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            for key in keys where trimmed.contains(key) {
                if let range = trimmed.range(of: key) {
                    let value = trimmed[range.upperBound...]
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !value.isEmpty { result[String(key.dropFirst())] = value }
                }
            }
        }
        return result
    }
}

// MARK: - 单脚本运行时（脚本执行必须串行在同一队列，保证 JSContext 线程安全）

final class MeloXLXScriptRuntime {
    private let sourceID: String
    private let queue = DispatchQueue(label: "MeloX.LXScriptRuntime")
    private let context: JSContext
    private let bridge: MeloXLXScriptBridge
    private var handlers: [String: JSValue] = [:]

    init?(source: ThirdPartySource, script: String) {
        sourceID = source.id
        guard let context = JSContext() else { return nil }
        self.context = context
        self.bridge = MeloXLXScriptBridge(runtimeQueue: queue, source: source, script: script)
        self.bridge.runtime = self

        context.exceptionHandler = { _, exception in
            if let exception {
                let message = exception.toString() ?? String(describing: exception)
                ThirdPartySourceLog.trace("脚本执行异常：\(String(message.prefix(300)))")
                ThirdPartySourceLog.logger.debug("第三方脚本执行异常：\(exception)")
            }
        }

        context.setObject(bridge, forKeyedSubscript: "lx" as NSString)
        var initialized = false
        queue.sync {
            context.evaluateScript("if (typeof globalThis === 'undefined') { var globalThis = this; }")
            context.evaluateScript("if (typeof global === 'undefined') { globalThis.global = globalThis; }")
            context.evaluateScript("if (typeof self === 'undefined') { globalThis.self = globalThis; }")
            context.evaluateScript("if (typeof globalThis.lx === 'undefined') { globalThis.lx = lx; }")
            context.evaluateScript("if (typeof console === 'undefined') { globalThis.console = { log: function() {}, info: function() {}, debug: function() {}, warn: function() {}, error: function() {} }; }")
            context.evaluateScript("if (typeof module === 'undefined') { var module = { exports: {} }; var exports = module.exports; }")
            context.evaluateScript("""
            (function() {
                var nativeLX = globalThis.lx || lx;
                var meloxEnv = {
                    platform: nativeLX.env && nativeLX.env.platform ? nativeLX.env.platform : 'ios',
                    os: nativeLX.env && nativeLX.env.os ? nativeLX.env.os : 'iOS',
                    device: nativeLX.env && nativeLX.env.device ? nativeLX.env.device : 'iPhone',
                    isMobile: true
                };
                meloxEnv.toString = function() {
                    return String(this.platform || 'ios');
                };
                globalThis.lx = {
                    EVENT_NAMES: nativeLX.EVENT_NAMES,
                    env: meloxEnv,
                    utils: nativeLX.utils,
                    version: nativeLX.version,
                    currentScriptInfo: nativeLX.currentScriptInfo,
                    on: function(event, handler) {
                        return nativeLX.on(event, handler);
                    },
                    send: function(event, payload) {
                        return nativeLX.send(event, payload);
                    },
                    request: function(url, options, callback) {
                        if (typeof options === 'function') {
                            callback = options;
                            options = {};
                        }
                        if (typeof callback === 'function') {
                            return nativeLX.request(url, options || {}, callback);
                        }
                        return new Promise(function(resolve, reject) {
                            nativeLX.request(url, options || {}, function(error, response) {
                                if (error && error.message) reject(error);
                                else resolve(response);
                            });
                        });
                    }
                };
                if (typeof globalThis.fetch !== 'function') {
                    globalThis.fetch = function(url, options) {
                        return globalThis.lx.request(url, options || {}).then(function(response) {
                            return {
                                ok: response.ok,
                                status: response.statusCode,
                                statusCode: response.statusCode,
                                headers: response.headers,
                                text: function() {
                                    return Promise.resolve(response.bodyText || String(response.body || ''));
                                },
                                json: function() {
                                    return Promise.resolve(
                                        typeof response.body === 'string'
                                            ? JSON.parse(response.body)
                                            : response.body
                                    );
                                }
                            };
                        });
                    };
                }
                if (typeof globalThis.customFetch !== 'function') {
                    globalThis.customFetch = function(url, options) {
                        return globalThis.lx.request(url, options || {}).then(function(response) {
                            if (response && typeof response.bodyText === 'string') {
                                return response.bodyText;
                            }
                            if (response && typeof response.body === 'string') {
                                return response.body;
                            }
                            return JSON.stringify(response && response.body ? response.body : {});
                        });
                    };
                }
                if (typeof globalThis.Buffer === 'undefined') {
                    var makeMeloxBuffer = function(value, encoding) {
                        if (value && value.__meloxBuffer) {
                            return value;
                        }
                        var text = value === null || typeof value === 'undefined'
                            ? ''
                            : String(value);
                        var buffer = nativeLX.utils.buffer.from(text, encoding || 'utf8');
                        buffer.toString = function(outputEncoding) {
                            return nativeLX.utils.buffer.bufToString(buffer, outputEncoding || 'utf8');
                        };
                        return buffer;
                    };
                    globalThis.Buffer = {
                        from: makeMeloxBuffer,
                        isBuffer: function(value) {
                            return !!(value && value.__meloxBuffer);
                        }
                    };
                }
                if (typeof Promise.any !== 'function') {
                    Promise.any = function(iterable) {
                        return new Promise(function(resolve, reject) {
                            var values = Array.prototype.slice.call(iterable || []);
                            if (!values.length) {
                                reject(new Error('All promises were rejected'));
                                return;
                            }
                            var pending = values.length;
                            var errors = [];
                            values.forEach(function(value, index) {
                                Promise.resolve(value).then(resolve, function(error) {
                                    errors[index] = error;
                                    pending -= 1;
                                    if (pending === 0) {
                                        reject(new Error('All promises were rejected'));
                                    }
                                });
                            });
                        });
                    };
                }
                if (!JSON.__meloxOriginalParse) {
                    JSON.__meloxOriginalParse = JSON.parse;
                    JSON.parse = function(value) {
                        return value !== null && typeof value === 'object'
                            ? value
                            : JSON.__meloxOriginalParse(value);
                    };
                }
                // 对齐 Melodia：Melodia 用 WebView 执行脚本，天然带全套 Web API。
                // MeloX 用 JavaScriptCore，缺失这些宿主 API，混淆脚本（墨澜/栖弦等）
                // 会直接报错或走错分支。这里补齐最小可用实现。
                if (typeof globalThis.setTimeout !== 'function') {
                    globalThis.setTimeout = function(fn) {
                        var args = Array.prototype.slice.call(arguments, 2);
                        Promise.resolve().then(function() {
                            if (typeof fn === 'function') { fn.apply(globalThis, args); }
                        });
                        return 0;
                    };
                }
                if (typeof globalThis.clearTimeout !== 'function') {
                    globalThis.clearTimeout = function() {};
                }
                if (typeof globalThis.setInterval !== 'function') {
                    globalThis.setInterval = function(fn) {
                        return globalThis.setTimeout(fn);
                    };
                }
                if (typeof globalThis.clearInterval !== 'function') {
                    globalThis.clearInterval = function() {};
                }
                if (typeof globalThis.btoa !== 'function') {
                    globalThis.btoa = function(s) {
                        var bytes = nativeLX.utils.buffer.from(String(s), 'utf8');
                        return nativeLX.utils.buffer.bufToString(bytes, 'base64');
                    };
                }
                if (typeof globalThis.atob !== 'function') {
                    globalThis.atob = function(s) {
                        var bytes = nativeLX.utils.buffer.from(String(s), 'base64');
                        return nativeLX.utils.buffer.bufToString(bytes, 'utf8');
                    };
                }
                if (typeof globalThis.TextEncoder !== 'function') {
                    globalThis.TextEncoder = function() {
                        this.encode = function(s) {
                            return nativeLX.utils.buffer.from(String(s), 'utf8');
                        };
                    };
                }
                if (typeof globalThis.TextDecoder !== 'function') {
                    globalThis.TextDecoder = function() {
                        this.decode = function(b) {
                            return nativeLX.utils.buffer.bufToString(b, 'utf8');
                        };
                    };
                }
            })();
            """)
            context.evaluateScript("globalThis.cerumusic = { request: function(url, options, callback) { return globalThis.lx.request(url, options, callback); }, utils: globalThis.lx.utils, env: globalThis.lx.env, version: globalThis.lx.version, currentScriptInfo: globalThis.lx.currentScriptInfo, NoticeCenter: function() {}, stopRequests: function() {} }; ")
            _ = context.evaluateScript(script)
            if let initError = context.exception {
                ThirdPartySourceLog.trace("脚本加载异常：\(String((initError.toString() ?? "").prefix(300)))")
            }
            if context.exception == nil {
                _ = context.evaluateScript("globalThis.__meloxPlugin = module.exports;")
                _ = context.evaluateScript("globalThis.__meloxMusicPlugin = globalThis.MusicPlugin || {};")
                initialized = context.exception == nil
            }
        }
        if !initialized {
            ThirdPartySourceLog.trace("脚本运行时初始化失败（可能有语法/API 不兼容）")
            return nil
        }
    }

    func register(handler: JSValue, for event: String) {
        handlers[event] = handler
    }

    func receive(event: String, payload: Any?) {
        guard event == "inited" else { return }
        if let dict = payload as? [String: Any], let sources = dict["sources"] as? [String: Any] {
            ThirdPartySourceLog.logger.debug("第三方脚本初始化：\(self.sourceID) sources=\(sources.keys.sorted().joined(separator: ","))")
        } else if let dict = payload as? NSDictionary,
                  let sources = dict["sources"] as? NSDictionary {
            let names = sources.allKeys.compactMap { $0 as? String }.sorted().joined(separator: ",")
            ThirdPartySourceLog.logger.debug("第三方脚本初始化：\(self.sourceID) sources=\(names)")
        }
    }

    func invokeRequest(payload: [String: Any], timeout: TimeInterval = 12) -> Any? {
        let semaphore = DispatchSemaphore(value: 0)
        var result: Any?
        let resultLock = NSLock()
        let done = MeloXLXScriptDoneBridge()
        done.onResolve = { value in
            resultLock.lock()
            result = value
            resultLock.unlock()
            semaphore.signal()
        }
        done.onReject = { reason in
            ThirdPartySourceLog.trace("脚本 reject：\(String(reason.prefix(300)))")
            semaphore.signal()
        }

        queue.async {
            // 兼容多种注册事件名：LX 官方用 "request"，部分脚本用 "musicUrl" / "getMusicUrl"。
            let handler = self.handlers["request"]
                ?? self.handlers["musicUrl"]
                ?? self.handlers["getMusicUrl"]
            let resolverKind = self.context.evaluateScript("""
            (function() {
                if (typeof __meloxPlugin !== 'undefined' && typeof __meloxPlugin.musicUrl === 'function') {
                    return 'musicUrl';
                }
                if (typeof __meloxMusicPlugin !== 'undefined' && typeof __meloxMusicPlugin.getMusicUrl === 'function') {
                    return 'musicPluginGetMusicUrl';
                }
                if (typeof __meloxPlugin !== 'undefined' && typeof __meloxPlugin.getMusicUrl === 'function') {
                    return 'pluginGetMusicUrl';
                }
                if (typeof globalThis.musicUrl === 'function') {
                    return 'globalMusicUrl';
                }
                if (typeof globalThis.getMusicUrl === 'function') {
                    return 'globalGetMusicUrl';
                }
                return '';
            })()
            """)?.toString() ?? ""
            guard handler != nil || !resolverKind.isEmpty else {
                let registered = Array(self.handlers.keys).sorted().joined(separator: ",")
                ThirdPartySourceLog.trace("脚本无解析入口：request handler=\(handler != nil) exports解析=\(resolverKind.isEmpty ? "无" : resolverKind) 已注册事件=[\(registered)]")
                ThirdPartySourceLog.logger.debug("第三方脚本没有可用的音乐地址解析入口：\(self.sourceID)")
                semaphore.signal()
                return
            }
            if let handler {
                self.context.setObject(handler, forKeyedSubscript: "__meloxHandler" as NSString)
            }
            self.context.setObject(payload as NSDictionary, forKeyedSubscript: "__meloxPayload" as NSString)
            self.context.setObject(done, forKeyedSubscript: "__meloxDone" as NSString)
            let invocation: String
            if handler != nil {
                invocation = "__meloxHandler(__meloxPayload)"
            } else {
                switch resolverKind {
                case "musicPluginGetMusicUrl":
                    invocation = "__meloxMusicPlugin.getMusicUrl(__meloxPayload.source, __meloxPayload.info.musicInfo.musicId || __meloxPayload.info.musicInfo.songmid || __meloxPayload.info.musicInfo.id, __meloxPayload.info.type)"
                case "pluginGetMusicUrl":
                    invocation = "__meloxPlugin.getMusicUrl(__meloxPayload.source, __meloxPayload.info.musicInfo.musicId || __meloxPayload.info.musicInfo.songmid || __meloxPayload.info.musicInfo.id, __meloxPayload.info.type)"
                case "globalMusicUrl":
                    invocation = "globalThis.musicUrl(__meloxPayload.source, __meloxPayload.info.musicInfo, __meloxPayload.info.type)"
                case "globalGetMusicUrl":
                    invocation = "globalThis.getMusicUrl(__meloxPayload.source, __meloxPayload.info.musicInfo.musicId || __meloxPayload.info.musicInfo.songmid || __meloxPayload.info.musicInfo.id, __meloxPayload.info.type)"
                default:
                    invocation = "__meloxPlugin.musicUrl(__meloxPayload.source, __meloxPayload.info.musicInfo, __meloxPayload.info.type)"
                }
            }
            _ = self.context.evaluateScript("""
            (function() {
                try {
                    Promise.resolve(
                        \(invocation)
                    ).then(
                        function(value) { __meloxDone.resolve(value); },
                        function(error) { __meloxDone.reject(error && error.message ? error.message : String(error)); }
                    );
                } catch (error) {
                    __meloxDone.reject(error && error.message ? error.message : String(error));
                }
            })();
            """)
            if let callError = self.context.exception {
                ThirdPartySourceLog.trace("脚本调用异常：\(String((callError.toString() ?? "").prefix(300)))")
                semaphore.signal()
            }
        }

        let deadline = DispatchTime.now() + timeout
        if semaphore.wait(timeout: deadline) == .timedOut {
            ThirdPartySourceLog.trace("脚本调用超时 \(Int(timeout))s：多为脚本内 lx.request 异步未回传")
        }
        resultLock.lock()
        let finalResult = result
        resultLock.unlock()
        if let finalResult {
            let summary = String(describing: finalResult)
            ThirdPartySourceLog.trace("脚本返回原始值：\(String(summary.prefix(200)))")
        } else {
            ThirdPartySourceLog.trace("脚本返回空值（未 resolve 或返回 null）")
        }
        return finalResult
    }
}

// MARK: - 脚本音源调度入口（runtime 内存缓存避免重复编译脚本）

final class LXScriptSourceRunner {
    static let shared = LXScriptSourceRunner()

    private let runtimeQueue = DispatchQueue(label: "MeloX.LXScriptSourceRunner")
    private var cache: [String: MeloXLXScriptRuntime] = [:]

    func resolve(
        source: ThirdPartySource,
        script: String,
        songID: String,
        name: String,
        artists: String,
        quality: String,
        excludedHosts: Set<String>
    ) async -> ThirdPartySourceService.Resolved? {
        await withCheckedContinuation { continuation in
            runtimeQueue.async {
                continuation.resume(returning: self.resolveSync(
                    source: source,
                    script: script,
                    songID: songID,
                    name: name,
                    artists: artists,
                    quality: quality,
                    excludedHosts: excludedHosts
                ))
            }
        }
    }

    private func resolveSync(
        source: ThirdPartySource,
        script: String,
        songID: String,
        name: String,
        artists: String,
        quality: String,
        excludedHosts: Set<String>
    ) -> ThirdPartySourceService.Resolved? {
        let runtime = runtime(for: source, script: script)
        let payload: [String: Any] = [
            "action": "musicUrl",
            "source": "wy",
            "info": [
                "type": quality,
                "musicInfo": musicInfoPayload(
                    songID: songID,
                    name: name,
                    artists: artists
                )
            ]
        ]
        guard let raw = runtime?.invokeRequest(payload: payload) else { return nil }
        guard let urlString = extractURLString(from: raw),
              let url = URL(string: urlString),
              let playable = playableURL(url, excludedHosts: excludedHosts) else {
            return nil
        }
        return ThirdPartySourceService.Resolved(
            url: playable,
            source: source.name,
            quality: ThirdPartyAudioQuality(sourceValue: quality) ?? .kb320
        )
    }

    private func runtime(for source: ThirdPartySource, script: String) -> MeloXLXScriptRuntime? {
        let key = "\(source.id)|\(script.hashValue)"
        if let cached = cache[key] { return cached }
        guard let runtime = MeloXLXScriptRuntime(source: source, script: script) else { return nil }
        cache[key] = runtime
        return runtime
    }

    private func musicInfoPayload(
        songID: String,
        name: String,
        artists: String
    ) -> [String: Any] {
        let artistList = artists
            .split(whereSeparator: { $0 == "/" || $0 == "&" || $0 == "," })
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return [
            "id": songID,
            "songId": songID,
            "musicId": songID,
            "musicrid": songID,
            "mid": songID,
            "songmid": songID,
            "mediaId": songID,
            "media_mid": songID,
            "mediaMid": songID,
            "strMediaMid": songID,
            "copyrightId": songID,
            "contentId": songID,
            "hash": songID,
            "rid": songID,
            "name": name,
            "songName": name,
            "singer": artists,
            "artist": artists,
            "artists": artistList,
            "source": "wy",
            "album": "",
            "albumName": "",
            "albumId": "",
            "albumAudioId": "",
            "interval": "",
            "_types": [String: Any](),
            "meta": [String: Any]()
        ]
    }

    private func extractURLString(from raw: Any) -> String? {
        if let string = raw as? String {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
                return trimmed
            }
            if trimmed.hasPrefix("//") {
                return "https:" + trimmed
            }
            if (trimmed.hasPrefix("{") || trimmed.hasPrefix("[")),
               let data = trimmed.data(using: .utf8),
               let object = try? JSONSerialization.jsonObject(with: data) {
                return extractURLString(from: object)
            }
            return nil
        }
        if let array = raw as? [Any] {
            for item in array {
                if let url = extractURLString(from: item) {
                    return url
                }
            }
            return nil
        }
        if let nsArray = raw as? NSArray {
            for item in nsArray {
                if let url = extractURLString(from: item) {
                    return url
                }
            }
            return nil
        }
        if let dict = raw as? [String: Any] {
            let paths = [
                "musicUrl",
                "musicurl",
                "music",
                "url",
                "play_url",
                "playUrl",
                "src",
                "audioUrl",
                "audio_url",
                "link",
                "purl",
                "data.url",
                "data.musicUrl",
                "data.musicurl",
                "data.music",
                "data.play_url",
                "data.playUrl",
                "data.src",
                "data.audioUrl",
                "data.audio_url",
                "data.link",
                "result.url",
                "result.musicUrl",
                "result.musicurl",
                "result.music",
                "result.play_url",
                "result.playUrl",
                "result.src",
                "result.audioUrl",
                "result.link"
            ]
            for path in paths {
                if let value = valueAtPath(dict, path),
                   let url = extractURLString(from: value) {
                    return url
                }
            }
            // 部分音源返回带平台专有键的包装结构。只递归可能的载荷容器，避免误取封面 URL。
            for key in ["data", "result", "response", "body", "payload", "musicInfo"] {
                if let value = dict[key],
                   let url = extractURLString(from: value) {
                    return url
                }
            }
        }
        if let nsDict = raw as? NSDictionary {
            let dict = nsDict.reduce(into: [String: Any]()) { result, pair in
                if let key = pair.key as? String {
                    result[key] = pair.value
                }
            }
            return extractURLString(from: dict)
        }
        return nil
    }

    private func valueAtPath(_ obj: Any, _ path: String) -> Any? {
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

    /// 对齐 Melodia 的 isTrialPlayUrl：网易云试听片段 CDN 路径含 musicrep-ts，
    /// 只放出约 30 秒。命中后返回 nil，让调度器继续尝试下一个音源/音质，
    /// 全部失败时再由 PlayerStore 兜底返回官方链接，避免"命中试听片段就只放 30 秒"。
    private func isTrialPlayURL(_ url: URL) -> Bool {
        url.absoluteString.localizedCaseInsensitiveContains("musicrep-ts")
    }

    private func playableURL(_ url: URL, excludedHosts: Set<String>) -> URL? {
        guard let host = url.host?.lowercased(), !host.isEmpty else { return url }
        if excludedHosts.contains(host) { return nil }
        if isTrialPlayURL(url) {
            ThirdPartySourceLog.trace("跳过试听片段：\(host) \(url.path)")
            return nil
        }
        return url
    }
}
