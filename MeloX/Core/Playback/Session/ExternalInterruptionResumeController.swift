#if os(iOS)
import AVFoundation

/// 对齐 Melodia `ExternalInterruptionResumeController`：
/// 外部音视频打断播放后，主动检测外部音频何时停止，再从中断处恢复。
/// 不依赖 `AVAudioSession.InterruptionOptions.shouldResume`
/// ——视频类 App 结束中断时通常不带该 option。
@MainActor
final class ExternalInterruptionResumeController {
    private enum UserPlaybackIntent {
        case playing
        case pausedByUser

        var label: String {
            switch self {
            case .playing: return "playing"
            case .pausedByUser: return "pausedByUser"
            }
        }
    }

    private struct InterruptionSession {
        let songID: Int?
        let startedAt: Date
    }

    /// 短视频连续切换防抖：外部音频停止后需持续静默这么久才恢复。
    private static let debounceDelay: TimeInterval = 1.5
    /// 打断超过 10 分钟则放弃等待，避免无限挂起。
    private static let maxInterruptionWindow: TimeInterval = 10 * 60
    /// 用户主动暂停后的竞态保护窗：此期间收到的焦点丢失视为误报。
    private static let pauseGracePeriod: TimeInterval = 0.8
    /// 中断结束通知可能缺失，用轮询兜底检测外部音频状态。
    private static let pollInterval: TimeInterval = 1.0
    /// 恢复出声后的保护窗：忽略视频退出尾部的短暂假中断，
    /// 避免刚恢复就被二次打断掐掉（用户反馈「恢复两三秒后又停」）。
    private static let resumeGuardWindow: TimeInterval = 2.5

    private var isEnabled = true
    private var userIntent: UserPlaybackIntent = .pausedByUser
    private var isCurrentlyPlaying = false
    private var activeSession: InterruptionSession?
    private var lastUserPauseAt: Date?
    private var resumeGuardUntil: Date?
    private var debounceTask: Task<Void, Never>?
    private var pollingTask: Task<Void, Never>?
    private var onResumeRequested: (() -> Void)?

    private func trace(_ message: String) {
        ThirdPartySourceLog.trace("[自动恢复] \(message)")
    }

    func configure(isEnabled: Bool, onResumeRequested: @escaping () -> Void) {
        self.isEnabled = isEnabled
        self.onResumeRequested = onResumeRequested
        if !isEnabled { cancelWaiting() }
        trace("配置完成 enabled=\(isEnabled)")
    }

    func updateEnabled(_ enabled: Bool) {
        isEnabled = enabled
        if !enabled {
            cancelWaiting()
            resumeGuardUntil = nil
        }
        trace("开关变更 enabled=\(enabled)")
    }

    /// 对齐 Melodia：onIsPlayingChanged 只更新状态与意图，
    /// 不作废等待；作废等待由 onPlaybackStarted / onExplicitUserPlay 负责。
    func onIsPlayingChanged(_ playing: Bool) {
        isCurrentlyPlaying = playing
        if playing { userIntent = .playing }
    }

    /// Melodia 的 onPlaybackStarted：确认真正恢复出声后作废等待。
    func onPlaybackStarted() {
        userIntent = .playing
        if activeSession != nil {
            trace("恢复出声确认，作废等待")
            cancelWaiting()
        }
    }

    func onExplicitUserPlay() {
        userIntent = .playing
        resumeGuardUntil = nil
        if activeSession != nil { cancelWaiting() }
        trace("用户主动播放")
    }

    func onExplicitUserPause() {
        userIntent = .pausedByUser
        lastUserPauseAt = Date()
        resumeGuardUntil = nil
        if activeSession != nil {
            trace("用户主动暂停，作废等待")
            cancelWaiting()
        }
    }

    func onTrackTransition(newSongID: Int?) {
        guard activeSession != nil else { return }
        userIntent = .pausedByUser
        trace("等待期间切歌，作废等待 song=\(newSongID.map(String.init) ?? "nil")")
        cancelWaiting()
    }

    /// - Returns: true 表示处于恢复保护窗内，调用方应保持播放、不要进入中断暂停流程。
    @discardableResult
    func onAudioInterruptionBegan(routeDisconnected: Bool, songID: Int?) -> Bool {
        // 恢复刚出声后的保护窗：视频 App 退出时系统会重协商音频会话并发假中断，
        // 若此时再次 pause，就会出现「恢复两三秒后又停且不再恢复」。
        if !routeDisconnected,
           let guardUntil = resumeGuardUntil,
           Date() < guardUntil {
            trace("保护窗内忽略假中断（剩余 \(Int(guardUntil.timeIntervalSinceNow))s），保持播放")
            return true
        }
        guard isEnabled, userIntent == .playing, !routeDisconnected else {
            trace("忽略打断 enabled=\(isEnabled) intent=\(userIntent.label) routeDisconnected=\(routeDisconnected)")
            return false
        }
        if let lastUserPauseAt,
           Date().timeIntervalSince(lastUserPauseAt) < Self.pauseGracePeriod {
            trace("用户暂停保护期内忽略打断")
            return false
        }
        activeSession = InterruptionSession(songID: songID, startedAt: Date())
        debounceTask?.cancel()
        debounceTask = nil
        startPollingFallback()
        trace("确认外部打断，开始等待恢复 song=\(songID.map(String.init) ?? "nil")")
        return false
    }

    func onAudioInterruptionEnded() {
        trace("收到中断结束通知")
        checkAndScheduleResume()
    }

    private func isExternalAudioActive() -> Bool {
        AVAudioSession.sharedInstance().isOtherAudioPlaying
    }

    private func checkAndScheduleResume() {
        guard let session = activeSession else { return }
        guard userIntent == .playing else {
            trace("用户意图非播放，取消等待")
            cancelWaiting()
            return
        }
        let elapsed = Date().timeIntervalSince(session.startedAt)
        guard elapsed <= Self.maxInterruptionWindow else {
            trace("超过 10 分钟等待窗口，放弃恢复")
            cancelWaiting()
            return
        }

        if isExternalAudioActive() {
            // 外部音频还在响（短视频连续切换），重置防抖计时。
            debounceTask?.cancel()
            debounceTask = nil
            return
        }
        guard debounceTask == nil else { return }

        let startedAt = session.startedAt
        debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(
                for: .milliseconds(Int(Self.debounceDelay * 1_000))
            )
            guard let self, self.activeSession?.startedAt == startedAt else { return }
            self.debounceTask = nil
            guard self.userIntent == .playing,
                  !self.isExternalAudioActive() else {
                self.trace("防抖结束但外部音频仍活动或意图已变，放弃本次恢复")
                return
            }
            guard Date().timeIntervalSince(startedAt)
                    <= Self.maxInterruptionWindow else {
                self.cancelWaiting()
                return
            }
            self.cancelWaiting()
            // 先立保护窗再触发播放，覆盖「恢复出声 → 系统假中断」这段窗口。
            self.resumeGuardUntil = Date().addingTimeInterval(Self.resumeGuardWindow)
            self.trace("外部音频已静默 1.5s，触发从中断处恢复（保护窗 \(Int(Self.resumeGuardWindow))s）")
            self.onResumeRequested?()
        }
    }

    private func startPollingFallback() {
        pollingTask?.cancel()
        pollingTask = Task { @MainActor [weak self] in
            while true {
                guard let self, self.activeSession != nil else { return }
                try? await Task.sleep(
                    for: .milliseconds(Int(Self.pollInterval * 1_000))
                )
                self.checkAndScheduleResume()
            }
        }
    }

    private func cancelWaiting() {
        activeSession = nil
        debounceTask?.cancel()
        debounceTask = nil
        pollingTask?.cancel()
        pollingTask = nil
    }
}
#endif
