#if canImport(CoreServices)
import CoreServices
import Foundation
import Logging

/// Watches transcript folders with FSEvents and calls `onChange` once writes
/// settle, which keeps token counts updating while Claude Code, Claude Desktop
/// and Codex sessions run. During a long stretch of writes it still calls at
/// least every `maxDelay` seconds instead of waiting for the writes to stop.
public final class TranscriptWatcher: @unchecked Sendable {
    private var streamRef: FSEventStreamRef?
    private let queue = DispatchQueue(label: "com.controltower.transcript-watcher", qos: .utility)
    private let onChange: @Sendable () -> Void
    private let logger = Logger(label: "com.controltower.transcript-watcher")

    // Only touched on `queue`, where FSEvents delivers events.
    private var debouncer: ChangeDebouncer
    private var pendingWork: DispatchWorkItem?

    /// - Parameters:
    ///   - latency: how long FSEvents gathers events before delivering them.
    ///   - quietPeriod: how long writes must pause before `onChange` is called.
    ///   - maxDelay: the longest `onChange` waits while writes keep coming;
    ///     nil waits for a pause however long that takes.
    public init?(
        paths: [String],
        latency: TimeInterval = 1.0,
        quietPeriod: TimeInterval = 2.0,
        maxDelay: TimeInterval? = 5.0,
        onChange: @escaping @Sendable () -> Void
    ) {
        guard !paths.isEmpty else { return nil }
        self.onChange = onChange
        self.debouncer = ChangeDebouncer(quietPeriod: quietPeriod, maxDelay: maxDelay)

        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            let watcher = Unmanaged<TranscriptWatcher>.fromOpaque(info).takeUnretainedValue()
            watcher.handleEvents()
        }

        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            paths as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            latency,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagNoDefer)
        ) else {
            return nil
        }

        self.streamRef = stream
        FSEventStreamSetDispatchQueue(stream, self.queue)
        if !FSEventStreamStart(stream) {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.streamRef = nil
            return nil
        }
        self.logger.info("Watching transcript roots: \(paths)")
    }

    private func handleEvents() {
        let now = ProcessInfo.processInfo.systemUptime
        let fireAt = self.debouncer.eventOccurred(at: now)
        self.pendingWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.debouncer.didFire()
            self.pendingWork = nil
            self.onChange()
        }
        self.pendingWork = work
        self.queue.asyncAfter(deadline: .now() + max(0, fireAt - now), execute: work)
    }

    public func stop() {
        guard let stream = self.streamRef else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.streamRef = nil
    }

    deinit {
        self.stop()
    }
}
#endif
