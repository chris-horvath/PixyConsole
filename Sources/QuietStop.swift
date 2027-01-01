import Foundation

// A finite short move can finish naturally only while a valid subject is
// still comfortably centered. Any loss or new move cancels the grace period.
enum QuietStopPolicy {
    static let wait = 1.25
    static func eligible(previous: TrackingPlan?, current: TrackingPlan,
                         rawRadius: Double?, inferenceOK: Bool) -> Bool {
        guard inferenceOK, let previous, let rawRadius, rawRadius.isFinite,
              rawRadius <= 0.10, current.zone == .hold,
              !current.correction.moving, previous.correction.moving,
              previous.zone != .recovering, previous.speed <= 5.5,
              previous.speed >= 3.0 else { return false }
        let length=hypot(previous.correction.pan,previous.correction.tilt)
        guard length>0.001,length<=2.4 else {return false}
        // The bridge rounds the vector components to whole-degree speeds.
        // A 5.02°/s diagonal is not a fast move if both actual axes are <=5.
        let axisSpeed=max(abs(previous.correction.pan),abs(previous.correction.tilt))*previous.speed/length
        return axisSpeed.rounded(.toNearestOrAwayFromZero)<=5
    }
    static func canVerifySettled(previous:TrackingPlan?,current:TrackingPlan,rawRadius:Double?,inferenceOK:Bool)->Bool {
        guard inferenceOK,let rawRadius,rawRadius.isFinite,rawRadius<=TrackingController.deadRadius,
              current.zone == .hold,!current.correction.moving,let previous,
              previous.zone != .recovering,previous.correction.moving else {return false}
        return true
    }
}
