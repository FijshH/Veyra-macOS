// SPDX-License-Identifier: GPL-3.0-only
// Chronological presentation queue for real + ML-interpolated frames.
//
// Guarantees (covered by VeyraCoreTests):
//  * Frames are presented strictly in content-time order: A -> M(A,B) -> B -> M(B,C) -> C ...
//    An interpolated midframe is never shown after the real frame it precedes.
//  * A real frame that is waiting for its midframe is held at most `interpolationDeadline`;
//    if the midframe is late or fails, the real frame is shown directly (no backwards jump).
//  * Queue depth is bounded so capture-to-display latency can never grow without limit.

import Foundation

public struct PacedFrame<Frame> {
    public let frame: Frame
    /// Sequence number of the real frame this entry belongs to. For a midframe M(A,B) this is B's seq.
    public let seq: UInt64
    public let isInterpolated: Bool

    /// Monotonic content-time key: M(A,B) sorts between A and B.
    public var chronoKey: Double { Double(seq) - (isInterpolated ? 0.5 : 0.0) }
}

public final class FramePacer<Frame> {
    private struct Entry {
        let paced: PacedFrame<Frame>
        /// Minimum time since the previous present before this entry may be shown.
        var minGap: Double
    }

    private struct Awaiting {
        let frame: Frame
        let seq: UInt64
        let deadline: Double
    }

    /// Display refresh interval (seconds). 60 Hz by default.
    public var displayInterval: Double = 1.0 / 60.0
    /// Low-latency mode (no frame generation): a new real frame replaces anything still pending.
    public var latestOnly = false

    private var queue: [Entry] = []
    private var awaiting: Awaiting?
    private var lastPresentTime: Double = -Double.infinity
    private var lastPresentedKey: Double = -Double.infinity

    private var lastRealTimestamp: Double?
    private var intervals: [Double] = []
    private let intervalWindow = 9

    public private(set) var droppedFrames: UInt64 = 0
    public private(set) var lateInterpolations: UInt64 = 0

    public init() {}

    public func reset() {
        queue.removeAll()
        awaiting = nil
        lastPresentTime = -Double.infinity
        lastPresentedKey = -Double.infinity
        lastRealTimestamp = nil
        intervals.removeAll()
    }

    /// Median spacing between unique real frames (content frame interval), default 1/30 s.
    public var contentInterval: Double {
        guard !intervals.isEmpty else { return 1.0 / 30.0 }
        let sorted = intervals.sorted()
        return sorted[sorted.count / 2]
    }

    /// True when the content rate is low enough (<= ~40 fps on a 60 Hz display) that
    /// a midframe can be shown between consecutive real frames.
    public var interpolationUseful: Bool {
        intervals.count >= 3 && contentInterval >= displayInterval * 1.5
    }

    /// Maximum time a real frame waits for its midframe before being shown without it.
    public var interpolationDeadline: Double {
        min(max(contentInterval * 0.6, 0.012), 0.028)
    }

    public var pendingCount: Int { queue.count + (awaiting == nil ? 0 : 1) }

    /// Records the content timestamp (PTS seconds) of a unique real frame. Call before `submitReal`.
    public func noteRealTimestamp(_ ts: Double) {
        if let last = lastRealTimestamp {
            let d = ts - last
            if d > 0.004 && d < 0.25 {
                intervals.append(d)
                if intervals.count > intervalWindow { intervals.removeFirst() }
            } else if d <= 0 || d >= 0.25 {
                // Discontinuity (file loop, signal loss): restart the estimate.
                intervals.removeAll()
            }
        }
        lastRealTimestamp = ts
    }

    /// Submits a unique real frame. When `interpolationRequested`, the frame is held until its
    /// midframe arrives (or the deadline passes) so the midframe is presented first.
    public func submitReal(_ frame: Frame, seq: UInt64, now: Double, interpolationRequested: Bool) {
        if latestOnly && !interpolationRequested {
            droppedFrames += UInt64(queue.count + (awaiting == nil ? 0 : 1))
            queue.removeAll()
            awaiting = nil
            queue.append(Entry(paced: PacedFrame(frame: frame, seq: seq, isInterpolated: false), minGap: 0))
            return
        }
        // A previous real frame still waiting for its midframe: give up on that midframe.
        if let w = awaiting {
            awaiting = nil
            lateInterpolations += 1
            queue.append(Entry(paced: PacedFrame(frame: w.frame, seq: w.seq, isInterpolated: false), minGap: 0))
        }

        // Catch up: any unpresented midframe older than a pending real frame is stale, and
        // only the newest pending real frame is kept once the queue is backed up.
        if let lastRealIdx = queue.lastIndex(where: { !$0.paced.isInterpolated }) {
            var kept: [Entry] = []
            for (i, e) in queue.enumerated() {
                if i < lastRealIdx {
                    droppedFrames += 1
                    continue
                }
                var e2 = e
                e2.minGap = 0
                kept.append(e2)
            }
            queue = kept
        }

        let entry = Entry(paced: PacedFrame(frame: frame, seq: seq, isInterpolated: false), minGap: 0)
        if interpolationRequested {
            awaiting = Awaiting(frame: frame, seq: seq, deadline: now + interpolationDeadline)
        } else {
            queue.append(entry)
        }
        trimQueue()
    }

    /// Delivers the midframe that sits immediately before real frame `seq`.
    /// Returns false (and discards it) if it is stale or arrived after its deadline.
    @discardableResult
    public func submitInterpolated(_ frame: Frame, beforeSeq seq: UInt64, now: Double) -> Bool {
        guard let w = awaiting, w.seq == seq else { return false }
        awaiting = nil
        let mid = PacedFrame(frame: frame, seq: seq, isInterpolated: true)
        if mid.chronoKey <= lastPresentedKey {
            queue.append(Entry(paced: PacedFrame(frame: w.frame, seq: w.seq, isInterpolated: false), minGap: 0))
            return false
        }
        queue.append(Entry(paced: mid, minGap: 0))
        // Hold the real frame for half a content interval after the midframe, minus half a vsync
        // so it lands on the next display refresh.
        let gap = max(contentInterval * 0.5 - displayInterval * 0.5, 0)
        queue.append(Entry(paced: PacedFrame(frame: w.frame, seq: w.seq, isInterpolated: false), minGap: gap))
        trimQueue()
        return true
    }

    /// Midframe for `seq` failed (VT error / scene cut): release the real frame immediately.
    public func interpolationFailed(beforeSeq seq: UInt64) {
        guard let w = awaiting, w.seq == seq else { return }
        awaiting = nil
        queue.append(Entry(paced: PacedFrame(frame: w.frame, seq: w.seq, isInterpolated: false), minGap: 0))
        trimQueue()
    }

    /// Non-mutating: would `dequeue(now:)` return a frame?
    public func hasPresentable(now: Double) -> Bool {
        if let w = awaiting, now >= w.deadline { return true }
        guard let first = queue.first(where: { $0.paced.chronoKey > lastPresentedKey }) else { return false }
        return now + displayInterval * 0.25 >= lastPresentTime + first.minGap
    }

    /// Called once per display refresh. Returns the frame to show now, or nil to keep showing
    /// the previously presented frame.
    public func dequeue(now: Double) -> PacedFrame<Frame>? {
        if let w = awaiting, now >= w.deadline {
            awaiting = nil
            lateInterpolations += 1
            queue.append(Entry(paced: PacedFrame(frame: w.frame, seq: w.seq, isInterpolated: false), minGap: 0))
        }
        // Never go backwards in content time.
        while let first = queue.first, first.paced.chronoKey <= lastPresentedKey {
            queue.removeFirst()
            droppedFrames += 1
        }
        guard let first = queue.first else { return nil }
        let tolerance = displayInterval * 0.25
        if now + tolerance < lastPresentTime + first.minGap {
            return nil
        }
        queue.removeFirst()
        lastPresentTime = now
        lastPresentedKey = first.paced.chronoKey
        return first.paced
    }

    private func trimQueue() {
        // At most: previous real + midframe + real (FG catch-up), or two real frames (no FG).
        while queue.count > 3 {
            queue.removeFirst()
            droppedFrames += 1
        }
    }
}
