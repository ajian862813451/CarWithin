import Foundation

/// Coordinates throttled CarPlay RTSP `forceKeyFrame` requests across local and external decoders.
///
/// Multiple outputs recovering together within `throttleNanoseconds` share one in-flight request.
/// If an early keyframe arrives and clears `wantedSince`, a new recovery request arriving before
/// `throttleNanoseconds` elapses (for example, when an instrument decoder drops that IDR during its
/// post-lock VideoToolbox cooldown) is deferred to the end of the throttle window instead of being
/// dropped with zero attempts scheduled.
struct KeyframeRequestSchedule {
    static let throttleNanoseconds: UInt64 = 250_000_000
    static let maximumAttempts = 8

    enum Decision: Equatable {
        case coalesced
        case sendNow
        case sendAfter(nanoseconds: UInt64, requestID: UInt64)
    }

    struct Attempt: Equatable {
        let number: Int
        let requestID: UInt64
        let sendToken: UInt64
    }

    struct Arrival: Equatable {
        let elapsedMilliseconds: UInt64
        let attempts: Int
    }

    private(set) var wantedSince: UInt64?
    private var lastSent: UInt64?
    private(set) var attempts = 0
    private(set) var reason = ""
    private var activeRequestID: UInt64 = 0
    private var nextRequestID: UInt64 = 1
    private var scheduledThrottleRequestID: UInt64?
    private var nextSendToken: UInt64 = 1

    var isWanted: Bool { wantedSince != nil }

    mutating func reset() {
        wantedSince = nil
        lastSent = nil
        attempts = 0
        scheduledThrottleRequestID = nil
    }

    mutating func request(reason: String, nowNanoseconds now: UInt64) -> Decision {
        if wantedSince == nil {
            wantedSince = now
            attempts = 0
            self.reason = reason
            activeRequestID = nextRequestID
            nextRequestID &+= 1
            scheduledThrottleRequestID = nil
        }
        if let last = lastSent, now < last || now - last < Self.throttleNanoseconds {
            guard attempts == 0 else { return .coalesced }
            guard scheduledThrottleRequestID != activeRequestID else { return .coalesced }
            let elapsed = now >= last ? now - last : 0
            let remaining = Self.throttleNanoseconds - elapsed
            scheduledThrottleRequestID = activeRequestID
            return .sendAfter(nanoseconds: remaining, requestID: activeRequestID)
        }
        return .sendNow
    }

    mutating func consumeScheduledThrottle(requestID: UInt64) -> Bool {
        guard wantedSince != nil, activeRequestID == requestID,
              attempts == 0, scheduledThrottleRequestID == requestID else {
            return false
        }
        scheduledThrottleRequestID = nil
        return true
    }

    mutating func beginAttempt(nowNanoseconds now: UInt64) -> Attempt? {
        guard wantedSince != nil else { return nil }
        scheduledThrottleRequestID = nil
        attempts += 1
        lastSent = now
        let token = nextSendToken
        nextSendToken &+= 1
        return Attempt(number: attempts, requestID: activeRequestID, sendToken: token)
    }

    func canRetry(requestID: UInt64, sendToken: UInt64? = nil) -> Bool {
        guard wantedSince != nil, activeRequestID == requestID else { return false }
        if let sendToken {
            return sendToken + 1 == nextSendToken
        }
        return true
    }

    mutating func abandonAfterMaximumAttempts() {
        wantedSince = nil
        scheduledThrottleRequestID = nil
    }

    mutating func arrived(nowNanoseconds now: UInt64) -> Arrival? {
        guard let since = wantedSince else { return nil }
        wantedSince = nil
        scheduledThrottleRequestID = nil
        let ms = now >= since ? (now - since) / 1_000_000 : 0
        return Arrival(elapsedMilliseconds: ms, attempts: attempts)
    }
}

/// Manages VideoToolbox 0.5 s failure cooldown and post-cooldown keyframe retry scheduling.
struct CodecCooldownRecovery {
    static let cooldownSeconds: TimeInterval = 0.5
    static let timerMarginSeconds: TimeInterval = 0.02

    enum KeyframeAction: Equatable {
        case requestNow
        case coalesced
        case scheduleAfter(delay: TimeInterval, token: UInt64)
    }

    private(set) var lastFailure: TimeInterval = -.infinity
    private var scheduledDeadline: TimeInterval?
    private var retryToken: UInt64 = 0

    func canRebuild(at now: TimeInterval) -> Bool {
        now - lastFailure >= Self.cooldownSeconds
    }

    @discardableResult
    mutating func recordFailure(at now: TimeInterval) -> Bool {
        let shouldLog = now - lastFailure > 4
        lastFailure = now
        return shouldLog
    }

    mutating func keyframeAction(at now: TimeInterval) -> KeyframeAction {
        if canRebuild(at: now) {
            scheduledDeadline = nil
            return .requestNow
        }
        let readyAt = lastFailure + Self.cooldownSeconds
        if let existing = scheduledDeadline, existing >= readyAt {
            return .coalesced
        }
        retryToken &+= 1
        scheduledDeadline = readyAt
        let delay = max(Self.timerMarginSeconds, (readyAt - now) + Self.timerMarginSeconds)
        return .scheduleAfter(delay: delay, token: retryToken)
    }

    mutating func fireScheduledKeyframe(token: UInt64, at now: TimeInterval, stillNeeded: Bool) -> KeyframeAction? {
        guard token == retryToken, scheduledDeadline != nil else { return nil }
        scheduledDeadline = nil
        guard stillNeeded else { return nil }
        return keyframeAction(at: now)
    }

    mutating func markRecovered() {
        scheduledDeadline = nil
        retryToken &+= 1
    }
}

/// Tracks stalled instrument frame pulls across iOS screen lock transitions.
struct PullStallWatchdog {
    private(set) var lastDecodedAt: TimeInterval?
    private(set) var lastPullRefresh: TimeInterval = -.infinity
    private(set) var missingEncodeSince: TimeInterval?

    struct Evaluation: Equatable {
        let rebuildEncoder: Bool
        let requestKeyframe: Bool
    }

    mutating func recordDecodedFrame(at now: TimeInterval) {
        lastDecodedAt = now
    }

    mutating func recordEncodeOutcome(succeeded: Bool, at now: TimeInterval) {
        missingEncodeSince = succeeded ? nil : (missingEncodeSince ?? now)
    }

    mutating func evaluatePull(at now: TimeInterval, waitingForIDR: Bool, canRebuildCodec: Bool) -> Evaluation {
        var rebuildEncoder = false
        if let since = missingEncodeSince, now - since >= 2 {
            missingEncodeSince = nil
            rebuildEncoder = true
        }
        let shouldRefresh: Bool
        if let lastDecodedAt {
            if waitingForIDR {
                shouldRefresh = canRebuildCodec
                    && now - lastDecodedAt >= CodecCooldownRecovery.cooldownSeconds
                    && now - lastPullRefresh >= 1
            } else {
                shouldRefresh = now - lastDecodedAt >= 5 && now - lastPullRefresh >= 5
            }
        } else {
            shouldRefresh = false
        }
        if shouldRefresh {
            lastPullRefresh = now
        }
        return Evaluation(rebuildEncoder: rebuildEncoder, requestKeyframe: shouldRefresh)
    }
}
