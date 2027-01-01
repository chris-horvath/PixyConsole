import Foundation
import CoreGraphics

enum SubjectKind: String, CaseIterable, Identifiable { case face = "Face", body = "Upper body"; var id: String { rawValue } }
struct SubjectObservation {
    let rect: CGRect
    let confidence: Float
    let kind: SubjectKind
    var aim: CGPoint {
        // Vision uses a bottom-left coordinate system.
        CGPoint(x: rect.midX, y: kind == .face ? rect.midY : rect.minY + rect.height * 0.72)
    }
}
struct TrackingCorrection: Equatable {
    let pan: Double
    let tilt: Double
    static let zero = Self(pan: 0, tilt: 0)
    var moving: Bool { abs(pan) > 0.001 || abs(tilt) > 0.001 }
}
// Image-space correction remains in the displayed frame. A firmware flip
// changes the corresponding physical motor sign, not the tracking speed.
struct TrackingVideoOrientation: Equatable {
    let horizontal: Bool
    let vertical: Bool
    func motorCorrection(_ correction: TrackingCorrection) -> TrackingCorrection {
        TrackingCorrection(pan: horizontal ? -correction.pan : correction.pan,
                           tilt: vertical ? -correction.tilt : correction.tilt)
    }
}
// Speed-adaptive low-pass filtering, based on the 1 Euro filter
// (Casiez, Roussel & Vogel, CHI 2012). Slow facial landmark noise is rejected
// more strongly; faster real motion increases cutoff to keep latency low.
struct AdaptivePointFilter {
    private var lastRaw: CGPoint?
    private var filtered: CGPoint?
    private var lastTime: Double?
    private var velocity = CGPoint.zero
    mutating func reset() { self = Self() }
    mutating func update(_ point: CGPoint, at now: Double) -> CGPoint {
        guard let raw=lastRaw, let prior=filtered, let time=lastTime,
              now>time, now-time<0.7 else {
            lastRaw=point;filtered=point;lastTime=now;velocity = .zero;return point
        }
        let dt=max(0.01,min(0.25,now-time))
        func alpha(_ cutoff:Double)->Double { let r=2 * .pi * cutoff * dt;return r/(1+r) }
        let derivativeAlpha=alpha(1.5)
        velocity.x += derivativeAlpha*((point.x-raw.x)/dt-velocity.x)
        velocity.y += derivativeAlpha*((point.y-raw.y)/dt-velocity.y)
        let motion=hypot(velocity.x * 16.0/9.0,velocity.y)
        let cutoff=min(7.5,1.7+5.0*motion)
        let blend=alpha(cutoff)
        let result=CGPoint(x:prior.x+blend*(point.x-prior.x),y:prior.y+blend*(point.y-prior.y))
        lastRaw=point;filtered=result;lastTime=now;return result
    }
}
struct SubjectSelector {
    private var previous: SubjectObservation?
    private var lastSeen = -Double.infinity
    private var pointFilter = AdaptivePointFilter()
    private let reacquisitionDelay = 0.65
    mutating func reset() { previous = nil; pointFilter.reset(); lastSeen = -.infinity }
    mutating func select(_ candidates: [SubjectObservation], at time: Double, kind: SubjectKind = .face) -> (SubjectObservation, CGPoint)? {
        if let old = previous, old.kind != kind { reset() }
        let valid = candidates.filter { $0.kind == kind && $0.confidence >= 0.42 && $0.rect.width > 0.025 && $0.rect.height > 0.025 && $0.rect.midX.isFinite && $0.rect.midY.isFinite }
        guard !valid.isEmpty else { if time - lastSeen > reacquisitionDelay { reset() }; return nil }
        let choice: SubjectObservation?
        if let old = previous, time - lastSeen <= reacquisitionDelay {
            // Track the same nearby individual rather than jumping to a larger face across the frame.
            let nearby = valid.filter { hypot($0.aim.x - old.aim.x, $0.aim.y - old.aim.y) < 0.28 }
            choice = nearby.min { first, second in
                func score(_ c: SubjectObservation) -> CGFloat { hypot(c.aim.x-old.aim.x,c.aim.y-old.aim.y) + (c.kind == old.kind ? 0 : 0.035) }
                return score(first) < score(second)
            }
            guard choice != nil else { return nil }
        } else {
            // Never silently switch between face and upper body: it changes framing.
            choice = valid.max { a,b in
                func score(_ c: SubjectObservation) -> CGFloat { c.rect.width*c.rect.height + CGFloat(c.confidence)*0.08 - abs(c.aim.x-0.5)*0.12 }
                return score(a) < score(b)
            }
            pointFilter.reset()
        }
        guard let choice else { return nil }
        let point = pointFilter.update(choice.aim,at:time)
        previous = choice; lastSeen = time
        return (choice,point)
    }
}
enum TrackingZone: String, CaseIterable {
    case hold = "Hold", settling = "Centering", near = "Slow", medium = "Medium", far = "Fast", recovering = "Recovering"
}
struct TrackingPlan {
    let correction: TrackingCorrection
    let zone: TrackingZone
    let radius: Double
    let speed: Double
    let finalMove: Bool
    let coasting: Bool
    init(correction:TrackingCorrection,zone:TrackingZone,radius:Double,speed:Double,finalMove:Bool=false,coasting:Bool=false) {
        self.correction=correction;self.zone=zone;self.radius=radius;self.speed=speed;self.finalMove=finalMove;self.coasting=coasting
    }
    static let idle = Self(correction: .zero, zone: .hold, radius: 0, speed: 0)
}
// A single, bounded continuation if a confidently tracked face disappears
// at an actual image edge. This is not a room scan: no direction changes,
// no renewed motion without a stable reacquisition, and no movement on
// unrecognized/failed frames elsewhere in the image.
struct EdgeRecovery {
    static let duration=2.5
    static let maxTravel=24.0
    private var lastSeen = -Double.infinity
    private var lastAim: CGPoint?
    private var lastDirection = TrackingCorrection.zero
    private var initialSpeed = 0.0
    private var started: Double?
    private var used = false
    private var visibleSince: Double?
    private var remaining = maxTravel

    mutating func reset() { self = Self() }
    mutating func observe(_ subject:SubjectObservation,plan:TrackingPlan,at now:Double) {
        if visibleSince == nil {visibleSince=now}
        if now-(visibleSince ?? now)>=0.35 {used=false;remaining=Self.maxTravel}
        started=nil
        let r=subject.rect, aim=subject.aim
        let dt=now-lastSeen
        let vx:Double,vy:Double
        if let previous=lastAim,dt>0.01,dt<0.24 {
            vx=(aim.x-previous.x)/dt;vy=(aim.y-previous.y)/dt
        } else {vx=0;vy=0}
        lastAim=aim;lastSeen=now
        guard subject.kind == .face,subject.confidence>=0.55 else {
            lastDirection = .zero;initialSpeed=0;return
        }
        // A quick exit can occur while the regular controller is still
        // inside its hysteresis window. Permit the edge continuation if
        // recent raw motion independently corroborates the outward direction.
        let fastLeft = vx < -0.22, fastRight = vx > 0.22
        let fastDown = vy < -0.24, fastUp = vy > 0.24
        let leftEdge = r.minX<=0.075 && aim.x<0.24
        let rightEdge = r.maxX>=0.925 && aim.x>0.76
        let bottomEdge = r.minY<=0.075 && aim.y<0.24
        let topEdge = r.maxY>=0.925 && aim.y>0.79
        let pan = leftEdge && (plan.correction.pan>0 || fastLeft) ? 1.0 :
                  rightEdge && (plan.correction.pan<0 || fastRight) ? -1.0 : 0
        let tilt = bottomEdge && (plan.correction.tilt<0 || fastDown) ? -1.0 :
                   topEdge && (plan.correction.tilt>0 || fastUp) ? 1.0 : 0
        let norm=hypot(pan,tilt)
        lastDirection = norm>0 ? .init(pan:pan/norm,tilt:tilt/norm) : .zero
        // Preserve the last active motor speed instead of capping it at
        // 12°/s. A fast departure directly from Hold starts conservatively
        // at a speed inferred from the last two visible face centers.
        let measured=max(abs(vx)*60,abs(vy)*45)
        initialSpeed=plan.correction.moving ? min(24,max(3,plan.speed)) : min(20,max(8,measured))

    }

    mutating func lost(at now:Double, eligible:Bool) -> TrackingPlan? {
        visibleSince=nil
        guard eligible,now.isFinite else {started=nil;lastDirection = .zero;used=true;return nil}
        if started == nil {
            guard !used,lastDirection.moving,now-lastSeen<=0.23 else {return nil}
            used=true;started=lastSeen;remaining=Self.maxTravel
        }
        guard let start=started,now-start<Self.duration,remaining>=0.15 else {started=nil;return nil}
        let t=max(0,min(1,(now-start)/Self.duration))
        let ease=t*t*(3-2*t)
        let speed=max(3,initialSpeed+(3-initialSpeed)*ease)
        let travel=min(5.3,remaining,speed*0.44)
        guard travel>=0.15 else {return nil}
        return .init(correction:.init(pan:lastDirection.pan*travel,tilt:lastDirection.tilt*travel),zone:.recovering,radius:0,speed:speed)
    }

    // Only dispatched corrections consume the bounded travel budget.
    mutating func issued(_ correction:TrackingCorrection) {
        remaining=max(0,remaining-hypot(correction.pan,correction.tilt))
    }
}
struct TrackingController {
    // Face centroid at 35% down from the top: natural headroom. Vision's
    // normalized coordinates run upwards; the overlay shares this target.
    static let desired = CGPoint(x: 0.5,y: 0.65)
    // All radii are fractions of frame height: the display circles are truly round.
    // Exit the large ring to acquire motion; continue into the small centering
    // tolerance before re-arming the large idle dead zone.
    static let deadRadius = 0.13
    // Exact-pixel centering causes persistent correction at the motor's
    // resolution and USB latency. Allow a stable inner half of the hold ring.
    static let settleRadius = 0.065
    static let settleBand = 0.10
    static let settleDuration = 0.60
    static let nearRadius = 0.27
    static let mediumRadius = 0.43
    private(set) var zone: TrackingZone = .hold
    private(set) var recentring = false
    private var speed = 0.0
    private var lastTime: Double?
    private var withinBandSince: Double?
    private var outsideSince: Double?
    private var lastDistance: Double?
    private var radialVelocity = 0.0
    private var finalUntil: Double?
    private var finalCorrection = TrackingCorrection.zero
    private var finalSpeed = 0.0
    private var directionX = 0.0
    private var directionY = 0.0
    mutating func reset() { zone = .hold; recentring = false; speed = 0; lastTime = nil; withinBandSince = nil; outsideSince = nil; lastDistance = nil; radialVelocity = 0; finalUntil=nil; finalCorrection = .zero; finalSpeed=0; directionX = 0; directionY = 0 }
    // Start the terminal move window only when the hardware slot is acquired,
    // not every frame the plan is computed.
    mutating func issued(_ plan:TrackingPlan,at now:Double) {
        guard plan.finalMove else {return}
        finalCorrection=plan.correction;finalSpeed=plan.speed
        finalUntil=now+min(1.05,max(0.55,hypot(plan.correction.pan,plan.correction.tilt)/plan.speed+0.32))
    }
    static func radius(for point: CGPoint, aspectRatio: Double = 16.0/9.0) -> Double {
        hypot((point.x-desired.x)*aspectRatio,point.y-desired.y)
    }
    static let maxSpeed = 36.0
    // Slider 0...100: a smaller normalized set of rings is more responsive.
    static func radiusScale(for responsiveness: Double) -> Double {
        1.30-0.006*max(0,min(100,responsiveness))
    }
    // Increase the existing speed curve progressively: +10% in the inner
    // region and +50% at the outer edge. No discontinuities between rings.
    static func responsiveness(for radius: Double) -> Double {
        let t=max(0,min(1,(radius-deadRadius)/(0.53-deadRadius)))
        return 1.10+0.40*t*t*(3-2*t)
    }
    // Smooth distance-based braking envelope. Always constrain the inner
    // ring, not only while the derivative crosses a threshold. Smaller rings
    // get extra braking distance during a real approach, avoiding abrupt
    // stops at higher responsiveness while keeping the outer speed available.
    static func approachCeiling(distance: Double, closing: Double, radiusScale: Double) -> Double {
        func smoothstep(_ value: Double) -> Double {
            let t=max(0,min(1,value))
            return t*t*(3-2*t)
        }
        let closingWeight=smoothstep((closing-0.02)/0.12)
        let physicalDistance=distance*(1-(1-min(1,radiusScale))*closingWeight)
        let fraction=smoothstep((physicalDistance-settleRadius)/(0.38-settleRadius))
        return 3.3+(maxSpeed-3.3)*fraction
    }
    static func desiredSpeed(for radius: Double) -> Double {
        let t=max(0,min(1,(radius-0.026)/(0.53-0.026)))
        return (3+21*t*t*(3-2*t))*responsiveness(for:radius)
    }
    mutating func plan(for point: CGPoint?, rawPoint: CGPoint? = nil, aspectRatio: Double = 16.0/9.0, radiusScale: Double = 1, at now: Double = ProcessInfo.processInfo.systemUptime) -> TrackingPlan {
        guard let point,point.x.isFinite,point.y.isFinite,(0...1).contains(point.x),(0...1).contains(point.y),aspectRatio.isFinite,aspectRatio>0,radiusScale.isFinite,radiusScale>0,now.isFinite else {reset();return .idle}
        let x=(point.x-Self.desired.x)*aspectRatio, y=point.y-Self.desired.y
        let r=hypot(x,y)/radiusScale
        let raw=rawPoint ?? point
        guard raw.x.isFinite,raw.y.isFinite else {reset();return .idle}
        let rawX=(raw.x-Self.desired.x)*aspectRatio, rawY=raw.y-Self.desired.y
        let rawRadius=hypot(rawX,rawY)/radiusScale
        let dt=max(0.01,min(0.20,lastTime.map {now-$0} ?? 0.10));lastTime=now
        func hold() -> TrackingPlan {
            .init(correction:.zero,zone:.hold,radius:r,speed:0)
        }
        if let until=finalUntil {
            // Let the last finite position target finish while the subject
            // remains inside the larger hold circle. A genuine new exit
            // interrupts it immediately. Never issue repeated micro targets.
            if rawRadius>Self.deadRadius+0.012 || r>Self.deadRadius+0.024 {
                finalUntil=nil;finalCorrection = .zero;finalSpeed=0
            } else {
                let crossedX=finalCorrection.pan*rawX>0 && abs(rawX)>0.025
                let crossedY=finalCorrection.tilt*rawY<0 && abs(rawY)>0.025
                if now>=until || rawRadius<0.025 || crossedX || crossedY {reset();return hold()}
                zone = .settling
                return .init(correction:.zero,zone:.settling,radius:r,speed:finalSpeed,coasting:true)
            }
        }
        if !recentring {
            // Require a genuine exit, not a single jittery face detection.
            guard rawRadius>Self.deadRadius+0.012, r>Self.deadRadius else {
                outsideSince=nil;lastDistance=nil;radialVelocity=0;zone = .hold;speed=0;directionX=0;directionY=0;return hold()
            }
            if outsideSince == nil { outsideSince=now }
            guard rawRadius > Self.deadRadius+0.055 || now-(outsideSince ?? now)>=0.14 else {
                zone = .hold;return hold()
            }
            recentring=true;outsideSince=nil
        }
        let distance=min(r,rawRadius)
        // Estimate how quickly the image error is already closing. This
        // includes camera motion, intentionally: never accelerate on this
        // prediction, only begin braking ahead of measured transport delay.
        if let prior=lastDistance {
            let measured=max(-1.5,min(1.5,(distance-prior)/dt))
            radialVelocity += (measured-radialVelocity)*(1-exp(-dt/0.18))
        }
        lastDistance=distance
        // Predict the closing motion earlier, smoothly engaging the brake
        // inside the medium ring. Never apply this to an outward target.
        let brakeBlend=max(0,min(1,(0.36-distance)/0.12))
        let closing=max(0,-radialVelocity)*brakeBlend*brakeBlend*(3-2*brakeBlend)
        let predicted=max(0,distance-min(0.10,closing*0.30))
        let anticipatoryHold = rawRadius<=Self.settleBand && r<=Self.deadRadius &&
                               closing>0.08 && predicted<=Self.settleRadius
        // Finish capture once comfortably inside the inner half. If the
        // motor and detector cannot achieve this immediately, allow at most
        // 0.6 s of fine corrections inside the wider settling band.
        if rawRadius <= Self.settleBand, r <= Self.settleBand+0.012 {
            if withinBandSince == nil { withinBandSince=now }
        } else { withinBandSince=nil }
        let stableInBand = withinBandSince.map { now-$0 >= Self.settleDuration } ?? false
        if (rawRadius<=Self.settleRadius && r<=Self.settleRadius+0.018) || stableInBand || anticipatoryHold {
            reset();return hold()
        }
        // Ignore filtered lag once the actual face reaches the inner half.
        guard rawRadius>Self.settleRadius, r>0.001 else {
            zone = .settling;speed=0;directionX=0;directionY=0;return .init(correction:.zero,zone:.settling,radius:r,speed:0)
        }
        if distance < Self.deadRadius {zone = .settling}
        else if distance < Self.nearRadius {zone = .near}
        else if distance < Self.mediumRadius {zone = .medium}
        else {zone = .far}
        let desired=Self.desiredSpeed(for:predicted)
        // A time-based exponential ease coupled with acceleration limits.
        // Low maximum acceleration at startup; gentle braking near the target.
        let tau = desired > speed ? 0.27 : 0.20
        let delta = (desired-speed) * (1-exp(-dt/tau))
        let boost=Self.responsiveness(for:predicted)
        // Keep the rise eased, with enough braking authority for the higher
        // approach speed. The terminal nudge retains its proven 3–5°/s limit.
        let brakingBoost=max(boost,speed/24)
        speed=max(3,min(Self.maxSpeed,speed+max(-26*brakingBoost*dt,min(18*boost*dt,delta))))
        // The final few degrees should be a naturally finishing finite
        // move, not a delayed stop at 5.01–5.5°/s followed by a second write.
        // Apply the continuous ceiling before calculating the rolling target,
        // so both motor speed and endpoint ease down together.
        speed=min(speed,Self.approachCeiling(distance:distance,closing:closing,radiusScale:radiusScale))
        // Keep rolling targets overlapping the measured USB round trip.
        let angleScale = 2 * tan(55.0 / 2 * .pi / 180)
        let angularPan = atan(x * angleScale) * 180 / .pi
        let angularTilt = atan(y * angleScale) * 180 / .pi
        let angularRadius = hypot(angularPan, angularTilt)
        let rawAngularRadius = atan(rawRadius * radiusScale * angleScale) * 180 / .pi
        let targetX = x*rawX>0 && abs(rawX)>0.012 ? -angularPan/angularRadius : 0
        let targetY = y*rawY>0 && abs(rawY)>0.012 ? angularTilt/angularRadius : 0
        // Smooth changes of direction as well as scalar speed. Never continue
        // in an outdated direction after the raw target crosses an axis.
        func easedAxis(_ previous:Double,_ target:Double)->Double {
            guard target != 0 else { return 0 }
            let start = previous*target < 0 ? 0 : previous
            return start + (target-start)*(1-exp(-dt/0.15))
        }
        directionX=easedAxis(directionX,targetX);directionY=easedAxis(directionY,targetY)
        let strength=hypot(directionX,directionY)
        guard strength>0.001 else {return .init(correction:.zero,zone:zone,radius:r,speed:0)}
        let motorSpeed=max(3,min(Self.maxSpeed,speed*strength))
        let angularBraking = atan(predicted * radiusScale * angleScale) * 180 / .pi
        // Scale rolling endpoints with speed so faster motion does not stop
        // between commands. Retain the angular error bound and shrink the
        // endpoint allowance as the face approaches the composition point.
        let panLimit=7.5*boost
        let tiltLimit=5.5*boost
        let lead=min(panLimit,motorSpeed*0.46,max(0.13,min(angularRadius,rawAngularRadius,angularBraking)*0.68))
        func bounded(_ value:Double,_ limit:Double,_ raw:Double)->Double {
            let maxError = max(0.10,abs(atan(raw*angleScale)*180 / .pi)*0.68)
            return abs(value)<0.10 ? 0 : max(-min(limit,maxError),min(min(limit,maxError),value))
        }
        let pan = bounded(directionX/strength*lead,panLimit,rawX)
        let tilt = bounded(directionY/strength*lead,tiltLimit,rawY)
        let correction=TrackingCorrection(pan:pan,tilt:tilt)
        if rawRadius<=Self.settleBand && r<=Self.settleBand+0.012 && correction.moving && motorSpeed<=7 {
            // Close to the crosshair: one gentle finite target rather than
            // several 1–2 degree adjustments. Aim into the inner half,
            // not an exact pixel, and don't extend the existing error bound.
            let finalLength=min(2.4,max(0.3,hypot(correction.pan,correction.tilt)))
            let norm=hypot(correction.pan,correction.tilt)
            let final = TrackingCorrection(pan:correction.pan/norm*finalLength,tilt:correction.tilt/norm*finalLength)
            return .init(correction:final,zone:.settling,radius:r,speed:min(5,max(3,motorSpeed)),finalMove:true)
        }
        return .init(correction:correction,zone:zone,radius:r,speed:correction.moving ? motorSpeed : 0)
    }
}
