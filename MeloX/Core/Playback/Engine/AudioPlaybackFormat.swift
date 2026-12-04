@preconcurrency import AVFoundation

enum AudioPlaybackFormat {
    /// 探测音频格式。必须与 AudioStreaming 实际播放使用同一套请求头，否则第三方 CDN
    /// 两次请求可能返回不同结果：探测失败得到 nil format → AudioStreaming 用默认格式
    /// 解码真实音频流 → AudioConverter buffer 错乱 → SIGBUS（libEmbeddedSystemAUs 崩溃）。
    static func load(from url: URL, headers: [String: String] = [:]) async -> AVAudioFormat? {
        let format: AVAudioFormat
        if url.isFileURL {
            guard let file = try? AVAudioFile(forReading: url) else { return nil }
            format = file.processingFormat
        } else {
            var options: [String: Any]? = nil
            if !headers.isEmpty {
                // 用字符串字面量（与 Beans 一致）：该 key 在 iOS 属私有符号，
                // 直接引用常量可能导致编译失败，字符串形式运行时同样生效。
                options = ["AVURLAssetHTTPHeaderFieldsKey": headers]
            }
            let asset = AVURLAsset(url: url, options: options)
            guard let track = try? await asset.loadTracks(withMediaType: .audio).first,
                  let description = try? await track.load(.formatDescriptions).first else { return nil }
            format = AVAudioFormat(cmAudioFormatDescription: description)
        }
        if let layout = format.channelLayout {
            return AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: format.sampleRate,
                interleaved: true,
                channelLayout: layout
            )
        }
        return AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: format.sampleRate,
            channels: format.channelCount,
            interleaved: true
        )
    }
}
