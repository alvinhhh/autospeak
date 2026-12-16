import Darwin
import Foundation
import os

/// Wake one or more blocked pipe readers when a request is cancelled or
/// its deadline is shortened. Closing the writer leaves EOF observable by
/// every waiter, including one that has not entered poll yet.
final class PipeWakeup: Sendable {
    private let reader: Int32
    private let writer: Int32
    private let signalled = OSAllocatedUnfairLock(initialState: false)

    init() {
        var pair: [Int32] = [-1, -1]
        if pipe(&pair) == 0 {
            if fcntl(pair[0], F_SETFD, FD_CLOEXEC) == 0, fcntl(pair[1], F_SETFD, FD_CLOEXEC) == 0 {
                reader = pair[0]
                writer = pair[1]
                return
            }
            close(pair[0])
            close(pair[1])
        }
        reader = -1
        writer = -1
    }

    deinit {
        signal()
        if reader >= 0 { close(reader) }
    }

    var isSignalled: Bool { signalled.withLock { $0 } }

    func signal() {
        signalled.withLock { fired in
            guard !fired else { return }
            fired = true
            if writer >= 0 { close(writer) }
        }
    }

    /// Sample isSignalled before reading the deadline. After handling a
    /// signal, wait only on the original stream for its remaining budget.
    func wait(_ stream: inout pollfd, until deadline: ContinuousClock.Instant, observing: Bool) -> Int32 {
        let remaining = ContinuousClock.now.duration(to: deadline)
        guard remaining > .zero else { return 0 }
        let (s, a) = remaining.components
        let ms = Int32(clamping: s * 1_000 + (a + 999_999_999_999_999) / 1_000_000_000_000_000)
        guard observing else { return poll(&stream, 1, ms) }
        // Under descriptor pressure keep cancellation responsive.
        guard reader >= 0 else { return poll(&stream, 1, min(35, ms)) }
        var streams = [stream, pollfd(fd: reader, events: Int16(POLLIN), revents: 0)]
        let ready = poll(&streams, 2, ms)
        guard ready > 0, streams[1].revents == 0 else { return ready < 0 ? ready : 0 }
        stream = streams[0]
        return 1
    }
}
