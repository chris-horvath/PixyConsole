import Foundation

// Hardware-queue-owned indicator policy. Never touch Privacy. Native AI owns
// its transition cues and its unmuted status; only a confirmed muted tracking
// session may temporarily override the native status with red/blue.
struct StatusLEDIndicator {
    static let interval: TimeInterval = 1.0
    static let nativeTransitionGrace: TimeInterval = 2.0
    private var appliedColor: Int?
    private var appliedMode: Int?
    private var lastMode: Int?
    private var graceUntil: TimeInterval = 0
    private var alternating = false
    private var alternationFailed = false
    private var nextSwitch: TimeInterval = 0
    private var pendingColor = 1
    private var attemptedMode = -1
    private var attemptedColor = -1
    private var failedAttempts = 0

    func alternationDue(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        alternating && !alternationFailed && now >= max(graceUntil, nextSwitch)
    }

    mutating func synchronize(mode: Int, mic: Int, softwareTracking: Bool,
                              now: TimeInterval = ProcessInfo.processInfo.systemUptime,
                              write: (Int, Int) -> Bool) -> Bool {
        guard mode == 0 || mode == 1 || mode == 3 else {
            self = Self()
            return true
        }
        if lastMode != mode {
            if lastMode == 1 || mode == 1 {
                // The firmware controls its own blue entry flash and green exit.
                graceUntil = now + Self.nativeTransitionGrace
                appliedColor = nil; appliedMode = nil
                alternating = false; alternationFailed = false
            }
            lastMode = mode
            attemptedMode = -1; attemptedColor = -1; failedAttempts = 0
        }
        guard mic == 0 || mic == 1 else { alternating = false; return true }
        let tracking = mode == 1 || softwareTracking
        let wantsAlternation = tracking && mic == 1
        if wantsAlternation != alternating {
            alternating = wantsAlternation; alternationFailed = false
            pendingColor = 1; nextSwitch = now
            attemptedMode = -1; attemptedColor = -1; failedAttempts = 0
        }
        // Do not write during the native entry or exit cue, even on mute changes.
        guard now >= graceUntil else { return true }
        if alternating && !alternationFailed {
            guard now >= nextSwitch else { return true }
            let desired = pendingColor
            if desired == appliedColor && appliedMode == mode {
                pendingColor = desired == 1 ? 2 : 1
                nextSwitch = now + Self.interval
                return true
            }
            let success = apply(desired, mode: mode, write: write)
            // No catch-up writes: late or failed writes never accumulate. The
            // next attempt is at least one second later, motor work comes first.
            nextSwitch = now + Self.interval
            if success { pendingColor = desired == 1 ? 2 : 1 }
            else if failedAttempts >= 2 { alternationFailed = true }
            return success
        }
        if mode == 1 && mic == 0 {
            // Return to blue once if the host had overridden the native LED.
            // Subsequent unmuted native colors are owned by the firmware.
            guard appliedColor != nil else { return true }
            if appliedColor == 2 { appliedColor = nil; appliedMode = nil; return true }
            let ok = apply(2, mode: mode, write: write)
            if ok { appliedColor = nil; appliedMode = nil }
            return ok
        }
        let desired = mic == 1 ? 1 : softwareTracking ? 2 : 0
        if desired == 0 && appliedColor == nil { return true }
        return apply(desired, mode: mode, write: write)
    }

    private mutating func apply(_ desired: Int, mode: Int, write: (Int, Int) -> Bool) -> Bool {
        if attemptedMode != mode || attemptedColor != desired {
            attemptedMode = mode; attemptedColor = desired; failedAttempts = 0
        }
        if desired == appliedColor && mode == appliedMode { return true }
        guard failedAttempts < 2 else { return false }
        if write(desired, mode) {
            appliedColor = desired == 0 ? nil : desired
            appliedMode = desired == 0 ? nil : mode
            failedAttempts = 0
            return true
        }
        failedAttempts += 1
        return false
    }

    mutating func restoreOnQuit(mode: Int, write: (Int, Int) -> Bool) {
        if appliedColor != nil {
            if mode == 0 || mode == 3 { _ = write(0, mode) }
            else if mode == 1 && appliedColor == 1 { _ = write(2, mode) }
        }
        self = Self()
    }
}
