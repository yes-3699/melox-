import Foundation
#if canImport(Darwin)
import Darwin
#endif

// MARK: - 崩溃捕获器（用于 LiveContainer 等无法读取系统崩溃日志的环境）
// 捕获 Objective-C 异常（SwiftUI 大多数崩溃）与常见信号，写入 UserDefaults 与
// Documents/melox_crash.log；下次启动在「设置 → 通用」顶部显示，可一键复制。

private let meloXCrashLogKey = "melox.lastCrashLog"
private let meloXCrashFileName = "melox_crash.log"

private func meloXPersistCrash(_ text: String) {
    let trimmed = String(text.prefix(12000))
    UserDefaults.standard.set(trimmed, forKey: meloXCrashLogKey)
    if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
        let url = docs.appendingPathComponent(meloXCrashFileName)
        try? (trimmed + "\n").write(to: url, atomically: true, encoding: .utf8)
    }
}

private func meloXHandleException(_ exception: NSException) {
    let stack = exception.callStackSymbols.joined(separator: "\n")
    meloXPersistCrash(
        "[NSException]\nname: \(exception.name.rawValue)\nreason: \(exception.reason ?? "")\n\(stack)"
    )
}

private func meloXHandleSignal(_ sig: Int32) {
    // signal handler 内只能调用 async-signal-safe 函数：open/write/backtrace_symbols_fd。
    if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
        let path = docs.appendingPathComponent(meloXCrashFileName).path
        let fd = path.withCString { open($0, O_WRONLY | O_CREAT | O_TRUNC, 0o666) }
        if fd >= 0 {
            let header = "[Signal \(sig)]\n"
            header.withCString { _ = write(fd, $0, strlen($0)) }
            var frames = [UnsafeMutableRawPointer?](repeating: nil, count: 64)
            let count = backtrace(&frames, 64)
            backtrace_symbols_fd(&frames, Int32(count), fd)
            close(fd)
        }
    }
    _exit(1)
}

enum MeloXCrashReporter {
    /// 在 App 启动最早时机调用。
    static func install() {
        NSSetUncaughtExceptionHandler { exception in
            meloXHandleException(exception)
        }
        signal(SIGABRT, meloXHandleSignal)
        signal(SIGSEGV, meloXHandleSignal)
        signal(SIGILL, meloXHandleSignal)
        signal(SIGBUS, meloXHandleSignal)
        signal(SIGFPE, meloXHandleSignal)

        // 若上次是信号崩溃，把文件内容同步到 UserDefaults 供设置页显示，然后清空文件。
        if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            let url = docs.appendingPathComponent(meloXCrashFileName)
            if let text = try? String(contentsOf: url, encoding: .utf8), !text.isEmpty {
                UserDefaults.standard.set(String(text.prefix(12000)), forKey: meloXCrashLogKey)
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    static var storedLog: String? {
        UserDefaults.standard.string(forKey: meloXCrashLogKey)
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: meloXCrashLogKey)
        if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            try? FileManager.default.removeItem(at: docs.appendingPathComponent(meloXCrashFileName))
        }
    }
}
