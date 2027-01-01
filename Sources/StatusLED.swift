import Foundation

// Only Standard/Standby allow a host-owned status LED. Native AI Tracking and
// Privacy remain entirely firmware-owned. Muting takes priority over blue.
struct StatusLEDIndicator {
    private var appliedColor: Int?
    private var appliedMode: Int?
    private var attemptedMode = -1
    private var attemptedColor = -1
    private var failedAttempts = 0

    mutating func synchronize(mode: Int, mic: Int, softwareTracking: Bool, write: (Int, Int) -> Bool) -> Bool {
        guard mode == 0 || mode == 3 else {
            if mode == 1 || mode == 2 { appliedColor=nil; appliedMode=nil }
            attemptedMode = -1; attemptedColor = -1; failedAttempts=0
            return true
        }
        guard mic == 0 || mic == 1 else { return true }
        let desired = mic == 1 ? 1 : softwareTracking ? 2 : 0
        if attemptedMode != mode || attemptedColor != desired {
            attemptedMode=mode; attemptedColor=desired; failedAttempts=0
        }
        if desired == 0 && appliedColor == nil { return true }
        if desired == appliedColor && mode == appliedMode { return true }
        guard failedAttempts < 2 else { return false }
        if write(desired,mode) {
            appliedColor = desired == 0 ? nil : desired
            appliedMode = desired == 0 ? nil : mode
            failedAttempts=0; return true
        }
        failedAttempts += 1; return false
    }
    mutating func restoreOnQuit(mode: Int, write: (Int, Int) -> Bool) {
        if appliedColor != nil && (mode == 0 || mode == 3) { _ = write(0,mode) }
        appliedColor=nil; appliedMode=nil
    }
}
