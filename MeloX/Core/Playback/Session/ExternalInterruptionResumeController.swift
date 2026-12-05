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

    private var isEnabled = true
    private var userIntent: UserPlaybackIntent = .pausedByUser
    private var isCurrentlyPlaying = false
    private var activeSession: InterruptionSession?
    private var lastUserPauseAt: Date?
    private var debounceTask: Task<Void, Never>?
    private var pollingTask: Task<Void, Never>?
    private var onResumeRequested: (() -> Void)?

    func configure(isEnabled: Bool, onResumeRequested: @escaping () -> Void) {
        self.isEnabled = isEnabled
        self.onResumeRequested = onResumeRequested
        if !isEnabled { cancelWaiting() }
    }

    func updateEnabled(_ enabled: Bool) {
        isEnabled = enabled
        if !enabled { cancelWaiting() }
    }

    func onIsPlayingChanged(_ playing: Bool) {
        isCurrentlyPlaying = playing
        if playing {
            userIntent = .playing
            // 已经重新出声（例如系统 gave shouldResume 的快速路径），作废等待。
            if activeSession != nil { cancelWaiting() }
        }
    }

    func onExplicitUserPlay() {
        userIntent = .playing
        if activeSession != nil { cancelWaiting() }
    }

    func onExplicitUserPause() {
        userIntent = .pausedByUser
        lastUserPauseAt = Date()
        if activeSession != nil { cancelWaiting() }
    }

    func onTrackTransition(newSongID: Int?) {
        guard activeSession != nil else { return }
        userIntent = .pausedByUser
        cancelWaiting()
    }

    func onAudioInterruptionBegan(routeDisconnected: Bool, songID: Int?) {
        guard isEnabled, userIntent == .playing, !routeDisconnected else { return }
        if let lastUserPauseAt,
           Date().timeIntervalSince(lastUserPauseAt) < Self.pauseGracePeriod {
            return
        }
        // 不用 isCurrentlyPlaying 做硬门槛：恢复播放后引擎状态仍在切换，
        // 连续中断（短视频连播）到达时该标志可能暂时为 false，
        // 若据此忽略就会造成「恢复两三秒后彻底不再恢复」。
        // 用户意图为 playing 就足以判定这是外部打断。
        activeSession = InterruptionSession(songID: songID, startedAt: Date())
        debounceTask?.cancel()
        debounceTask = nil
        startPollingFallback()
    }

    func onAudioInterruptionEnded() {
        checkAndScheduleResume()
    }

    private func isExternalAudioActive() -> Bool {
        AVAudioSession.sharedInstance().isOtherAudioPlaying
    }

    private func checkAndScheduleResume() {
        guard let session = activeSession else { return }
        guard userIntent == .playing else {
            cancelWaiting()
            return
        }
        let elapsed = Date().timeIntervalSince(session.startedAt)
        guard elapsed <= Self.maxInterruptionWindow else {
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
                  !self.isExternalAudioActive() else { return }
            guard Date().timeIntervalSince(startedAt)
                    <= Self.maxInterruptionWindow else {
                self.cancelWaiting()
                return
            }
            self.cancelWaiting()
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
