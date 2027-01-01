import Foundation
import AVFoundation
import CoreMedia

// Single source, explicit activation, hardware operations serialized with every
// other PixyConsole control. Generation tokens invalidate queued work on stop.
final class SoftwareTracker: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    private let hardware: DispatchQueue
    // Hardware queue only. Keep the signs stable for one tracking session.
    private var videoOrientation: TrackingVideoOrientation?
    private func readOrientation() -> TrackingVideoOrientation? {
        let h=Int(pc_video_feature(1,-1)), v=Int(pc_video_feature(2,-1)), auto=Int(pc_video_feature(4,-1))
        guard (0...1).contains(h), (0...1).contains(v), auto==0 else { return nil }
        return TrackingVideoOrientation(horizontal:h==1,vertical:v==1)
    }
    func validateVideoOrientation() -> Bool {
        guard let expected=videoOrientation, let actual=readOrientation(), actual == expected else {
            // Invalidate before releasing the slot, so an enqueued correction
            // cannot move the gimbal while the main queue processes the stop.
            videoOrientation=nil
            return false
        }
        return true
    }
    private let captureQueue = DispatchQueue(label: "PixyConsole.softwareTracking.capture", qos: .userInitiated)
    private let frameQueue = DispatchQueue(label: "PixyConsole.softwareTracking.frames", qos: .userInitiated)
    private let slot = DispatchSemaphore(value: 1)
    private let lock = NSLock()
    private var activeToken: UUID?
    private var radiusScale = 1.0
    private var session: AVCaptureSession?
    private var timer: DispatchSourceTimer?
    private var detector = TrackingFaceDetector()
    private var selector = SubjectSelector()
    private var controller = TrackingController()
    private var recovery = EdgeRecovery()
    private var currentToken: UUID?
    private var lastAnalysis = -Double.infinity, lastFrame = -Double.infinity, lastMove = -Double.infinity
    private var lastIssued: TrackingPlan?
    private var needsHold = false
    private var lastStatus = ""
    var onStatus: ((String) -> Void)?
    var onStopped: ((UUID, String) -> Void)?
    init(hardware: DispatchQueue) { self.hardware = hardware; super.init() }
    private func snapshot() -> UUID? {
        lock.lock(); defer { lock.unlock() }; return activeToken
    }
    private func valid(_ token: UUID) -> Bool { snapshot() == token }
    func setResponsiveness(_ value:Double) {
        lock.lock(); defer { lock.unlock() }; radiusScale=TrackingController.radiusScale(for:value)
    }
    private func currentRadiusScale() -> Double {
        lock.lock(); defer { lock.unlock() }; return radiusScale
    }
    private func status(_ text: String, token: UUID) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.valid(token) else { return }
            self.onStatus?(text)
        }
    }
    private func reportStop(_ text: String, token: UUID) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.valid(token) else { return }
            self.onStopped?(token, text)
        }
    }
    func start(token: UUID) {
        lock.lock(); activeToken = token; lock.unlock()
        frameQueue.async { [weak self] in
            guard let self, self.valid(token) else { return }
            self.reset(for: token)
            self.timer?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: self.frameQueue)
            timer.schedule(deadline: .now()+0.085, repeating: .milliseconds(85), leeway: .milliseconds(5))
            timer.setEventHandler { [weak self] in self?.tick(token: token) }
            self.timer = timer; timer.resume()
        }
        hardware.async { [weak self] in
            guard let self, self.valid(token) else { return }
            let mode = pc_mode(-1)
            guard mode == 0 || mode == 3 else { self.reportStop("Camera not in Standard mode", token: token); return }
            guard let orientation=self.readOrientation() else { self.reportStop("Video orientation unavailable; disable auto-rotate",token:token); return }
            self.videoOrientation=orientation
            self.captureQueue.async { self.authorize(token) }
        }
    }
    func stop(waitForCapture: Bool = false) {
        lock.lock(); let hadActive = activeToken != nil; activeToken = nil; lock.unlock()
        guard hadActive else { return }
        // Invalidate immediately, then enqueue release ahead of subsequent manual work.
        hardware.async { _ = pt_release() }
        frameQueue.async { [weak self] in self?.timer?.cancel(); self?.timer = nil }
        if waitForCapture { captureQueue.sync { stopCapture() } }
        else { captureQueue.async { [weak self] in self?.stopCapture() } }
    }
    // Background state polling never queues ahead of an in-flight correction.
    func tryHardwarePoll(_ work: @escaping () -> Void) -> Bool {
        guard slot.wait(timeout:.now()) == .success else { return false }
        hardware.async { [weak self] in
            defer { self?.slot.signal() }
            work()
        }
        return true
    }
    private func authorize(_ token: UUID) {
        guard valid(token) else { return }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: configure(token)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                guard let self else { return }
                self.captureQueue.async {
                    guard self.valid(token) else { return }
                    if granted { self.configure(token) } else { self.reportStop("Camera permission denied", token: token) }
                }
            }
        default: reportStop("Allow camera access in System Settings", token: token)
        }
    }
    private func configure(_ token: UUID) {
        guard valid(token) else { return }
        guard pc_selected_pid() == 0x00c0, let camera = VideoFormatControl.device() else { reportStop("Exactly one verified PIXY 4K camera must be connected",token:token); return }
        guard !camera.isInUseByAnotherApplication else { reportStop("Camera is in use; close the other app",token:token); return }
        do {
            let input = try AVCaptureDeviceInput(device: camera)
            let output = AVCaptureVideoDataOutput()
            output.alwaysDiscardsLateVideoFrames = true
            output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            let capture = AVCaptureSession()
            capture.beginConfiguration()
            guard capture.canAddInput(input) else { capture.commitConfiguration(); reportStop("Camera input unavailable",token:token); return }
            capture.addInput(input)
            if capture.canSetSessionPreset(.hd1920x1080) { capture.sessionPreset = .hd1920x1080 }
            else if capture.canSetSessionPreset(.hd1280x720) { capture.sessionPreset = .hd1280x720 }
            guard capture.canAddOutput(output) else { capture.commitConfiguration(); reportStop("Camera output unavailable",token:token); return }
            capture.addOutput(output); output.setSampleBufferDelegate(self, queue: frameQueue)
            if let connection = output.connection(with: .video), connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false; connection.isVideoMirrored = false
            }
            capture.commitConfiguration()
            guard valid(token) else { return }
            session = capture; capture.startRunning()
            guard valid(token), capture.isRunning else { stopCapture(); reportStop("Camera could not start",token:token); return }
            status("Searching for a face",token:token)
        } catch { reportStop("Camera unavailable: "+error.localizedDescription,token:token) }
    }
    private func stopCapture() { session?.stopRunning(); session = nil }
    private func reset(for token: UUID) {
        currentToken = token; selector.reset(); controller.reset(); recovery.reset()
        lastAnalysis = -.infinity; lastFrame = -.infinity; lastMove = -.infinity
        lastIssued = nil; needsHold = false; lastStatus = ""
    }
    private func updateStatus(_ text: String, token: UUID) {
        guard text != lastStatus else { return }; lastStatus = text; status(text, token: token)
    }
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let token = snapshot(), let image = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now-lastAnalysis >= 0.085 else { return }; lastAnalysis = now
        process(detector.detect(image, token: token), token: token)
    }
    private func tick(token: UUID) {
        guard valid(token) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        // Stale input is never edge recovery: cancel the rolling target.
        if now-lastFrame >= 0.35 {
            selector.reset(); controller.reset(); recovery.reset(); lastIssued = nil
            updateStatus("Waiting for camera frames",token:token)
            if needsHold { issueHold(token:token,quiet:false) }
        }
    }
    private func process(_ frame: TrackingFaceFrame, token: UUID) {
        let now = ProcessInfo.processInfo.systemUptime
        guard valid(token), frame.isFresh(token: token, now: now) else { return }
        if currentToken != token { reset(for:token) }
        lastFrame = frame.time
        let succeeded = frame.succeeded && frame.inferenceMS < 300
        let observations = frame.faces.map { SubjectObservation(rect:$0.rect, confidence:$0.confidence, kind:.face) }
        let selection = selector.select(succeeded ? observations : [],at:frame.time,kind:.face)
        let scale=currentRadiusScale()
        let normal = controller.plan(for:selection?.1,rawPoint:selection?.0.aim,aspectRatio:frame.aspect,radiusScale:scale,at:frame.time)
        var plan = normal
        if succeeded {
            if let selection { recovery.observe(selection.0,plan:normal,at:frame.time) }
            else if let next = recovery.lost(at:frame.time,eligible:!observations.contains { $0.confidence>=0.42 }) { plan=next }
        } else { recovery.reset() }
        let correction = plan.correction
        updateStatus(selection == nil ? (plan.zone == .recovering ? "Recovering at frame edge" : "No face detected") : plan.zone == .hold ? "Subject centered" : "Following face",token:token)
        let normalizedRadius=selection.map { TrackingController.radius(for:$0.0.aim,aspectRatio:frame.aspect)/scale }
        let quiet=QuietStopPolicy.eligible(previous:lastIssued,current:plan,rawRadius:normalizedRadius,inferenceOK:succeeded)
        let verifySettled=QuietStopPolicy.canVerifySettled(previous:lastIssued,current:plan,rawRadius:normalizedRadius,inferenceOK:succeeded)
        let waiting = quiet && frame.time-lastMove < QuietStopPolicy.wait
        if needsHold && !waiting && ((!correction.moving && !plan.coasting) || !succeeded) {
            issueHold(token:token,quiet:quiet,verifySettled:verifySettled); return
        }
        guard (selection != nil || plan.zone == .recovering), correction.moving, succeeded,
              frame.time-lastMove >= 0.16, slot.wait(timeout:.now()) == .success else { return }
        lastMove=frame.time; lastIssued=plan; needsHold=true
        controller.issued(plan,at:frame.time)
        if plan.zone == .recovering { recovery.issued(correction) }
        let speed=plan.speed
        hardware.async { [weak self] in
            guard let self else { return }; defer { self.slot.signal() }
            guard self.valid(token),ProcessInfo.processInfo.systemUptime-frame.time<0.25 else { return }
            guard let orientation=self.videoOrientation else { self.reportStop("Video orientation unavailable",token:token); return }
            let physical=orientation.motorCorrection(correction)
            if pt_nudge(Float(physical.pan),Float(physical.tilt),Float(speed)) != 0 {
                let error=String(cString:pc_error()); _ = pt_release()
                self.reportStop("Tracking stopped: "+error,token:token)
            }
        }
    }
    private func issueHold(token:UUID,quiet:Bool,verifySettled:Bool=false) {
        guard slot.wait(timeout:.now()) == .success else { return }
        needsHold=false
        hardware.async { [weak self] in
            guard let self else { return }; defer { self.slot.signal() }
            guard self.valid(token) else { return }
            if (quiet ? pt_finish_settle() : verifySettled ? pt_hold_centered() : pt_hold()) != 0 {
                _ = pt_release(); self.reportStop("Tracking stopped: hold unavailable",token:token)
            }
        }
    }
}
