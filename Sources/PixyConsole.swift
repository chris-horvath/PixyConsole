import AppKit
import SwiftUI
import Combine
import ServiceManagement

struct CameraPreset: Codable, Identifiable {
    static func isReservedName(_ name: String) -> Bool {
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return ["Startup", "Default", "Default (Startup)"].contains { cleaned.caseInsensitiveCompare($0) == .orderedSame }
    }
    var id = UUID()
    let name: String
    let pan: Int32, tilt: Int32
    let zoom: Int
}
private struct DefaultPosition: Codable {
    let pan: Int32
    let tilt: Int32
    // Older saved defaults have no zoom field; keep their position and zoom behavior.
    let zoom: Int?
    static let center = Self(pan: 0, tilt: 0, zoom: nil)
    static let storageKey = "defaultCameraPosition"
    func differs(fromPan pan: Double, tilt: Double, zoom: Int?, fallbackZoom: Int? = nil, zoomRange: ClosedRange<Int>? = nil) -> Bool {
        if abs(Double(self.pan) / 3600 - pan) >= 0.5 || abs(Double(self.tilt) / 3600 - tilt) >= 0.5 { return true }
        guard let zoom, let baseline = self.zoom ?? fallbackZoom else { return false }
        let expected = zoomRange.map { min(max(baseline, $0.lowerBound), $0.upperBound) } ?? baseline
        return zoom != expected
    }
}
// Only an explicit Privacy action performs this sequence. Never reopen a camera
// that is already private. Closing takes priority even when centering fails.
private struct CameraModeTransition {
    let actual: Int
    let centeringFailed: Bool

    static func apply(_ requested: Int, mode: (Int) -> Int, center: () -> Bool) -> Self {
        if requested == 0 {
            let current = mode(-1)
            // Turning the camera on must not disable gesture-enabled Tracking.
            return Self(actual: current == 2 ? mode(0) : current, centeringFailed: false)
        }
        guard requested == 2 else { return Self(actual: mode(requested), centeringFailed: false) }
        var current = mode(-1)
        if current == 2 { return Self(actual: 2, centeringFailed: false) }
        if current == 1 { current = mode(0) }
        let centered = (current == 0 || current == 3) && center()
        var actual = mode(2)
        // If a transient reply was lost, retry the privacy command once.
        if actual != 2 { actual = mode(2) }
        return Self(actual: actual, centeringFailed: !centered)
    }
}


// General is the one-time first-use default for the verified wired 4K.
// Never change audio settings in Privacy, native Tracking or an active video app.
private enum NoiseCancellationDefaultPolicy {
    static let value = 2
    static let key = "noiseCancellationInitialized4K"
    static func shouldInitialize(productID: Int, mode: Int, current: Int, inUse: Bool, formatKnown: Bool, initialized: Bool, attempted: Bool) -> Bool {
        productID == 0x00c0 && (1...3).contains(current) &&
        (mode == 3 || (mode == 0 && formatKnown)) && !inUse && !initialized && !attempted
    }
}

final class CameraModel: ObservableObject {
    @Published var panelMaxHeight: CGFloat = 700
    private var poweringOff = false
    @Published private(set) var softwareTrackingActive = false
    @Published private(set) var softwareTrackingStatus = ""
    @Published private(set) var trackingResponsiveness: Double = {
        guard let value=UserDefaults.standard.object(forKey:"trackingResponsiveness") as? NSNumber,
              value.doubleValue.isFinite else {return 50}
        return max(0,min(100,value.doubleValue))
    }()
    func setTrackingResponsiveness(_ value:Double) {
        guard softwareTrackingActive,value.isFinite else {return}
        let clamped=max(0,min(100,value.rounded()))
        guard clamped != trackingResponsiveness else {return}
        trackingResponsiveness=clamped
        UserDefaults.standard.set(clamped,forKey:"trackingResponsiveness")
        softwareTracker.setResponsiveness(clamped)
    }
    private var softwareTrackingToken: UUID?
    private var trackingLEDRequested = false
    // Hardware-queue-owned LED intent, never read from the capture queue.
    private var trackingLEDActive = false
    private func updateTrackingLED(_ enabled: Bool) {
        guard trackingLEDRequested != enabled else { return }
        trackingLEDRequested = enabled
        queue.async {
            self.trackingLEDActive = enabled
            let mode = Int(pc_mode(-1)), mic = Int(pc_mic(-1))
            _ = self.syncMicrophoneIndicator(mode:mode,mic:mic)
        }
    }
    private lazy var softwareTracker: SoftwareTracker = {
        let tracker = SoftwareTracker(hardware: queue)
        tracker.onStatus = { [weak self] status in
            guard let self, self.softwareTrackingActive else { return }
            self.softwareTrackingStatus = status
            // Blue indicates actual video analysis, not pending permission.
            self.updateTrackingLED(!status.hasPrefix("Waiting") && status != "Starting…")
        }
        tracker.onStopped = { [weak self] token, status in
            guard let self, self.softwareTrackingToken == token else { return }
            self.stopSoftwareTracking(status:status)
        }
        return tracker
    }()
    var softwareTrackingAvailable: Bool { softwareTrackingActive || (cameraPID == 0x00c0 && manualControlsAvailable && !editingDefault) }
    func setSoftwareTracking(_ enabled: Bool) {
        if !enabled { stopSoftwareTracking(); return }
        guard !softwareTrackingActive, softwareTrackingAvailable else { return }
        let token = UUID()
        softwareTrackingToken = token
        softwareTrackingActive = true; softwareTrackingStatus = "Starting…"
        editingDefault = false
        softwareTracker.setResponsiveness(trackingResponsiveness)
        softwareTracker.start(token:token)
    }
    private func stopSoftwareTracking(status: String = "", waitForCapture: Bool = false) {
        guard softwareTrackingActive else { return }
        softwareTracker.stop(waitForCapture:waitForCapture)
        updateTrackingLED(false)
        softwareTrackingToken = nil; softwareTrackingActive = false; softwareTrackingStatus = status
    }
    func validateTrackingMode() {
        if softwareTrackingActive && (!connected || (mode != 0 && mode != 3) || poweringOff) {
            stopSoftwareTracking(status:"Tracking stopped: camera mode changed")
        }
    }
    @Published private var defaultPosition = (try? JSONDecoder().decode(DefaultPosition.self, from: UserDefaults.standard.data(forKey: DefaultPosition.storageKey) ?? Data())) ?? .center
    @Published private(set) var editingDefault = false
    private var defaultPending = true
    private var defaultEditingZoom: Int?
    var zoomUsable: Bool {
        zoomAvailable && zoomMin < zoomMax && videoFormat.current?.supportsDigitalZoom == true
    }
    var zoomHelp: String {
        if videoFormat.current?.supportsDigitalZoom == false { return VideoFormatOption.zoomRestriction }
        if videoFormat.current == nil { return "Video format unavailable" }
        if !zoomUsable { return "Digital zoom unavailable" }
        return "Digital zoom available except at 4K or 1080p / 60 fps."
    }
    private var currentZoom: Int? { zoomUsable ? zoom : nil }
    private var currentZoomRange: ClosedRange<Int>? { zoomUsable && zoomMin <= zoomMax ? zoomMin...zoomMax : nil }
    private static func availablePresetZoom(_ requested: Int?) -> Int32 {
        guard VideoFormatControl.read().current?.supportsDigitalZoom == true else { return -1 }
        return Int32(requested ?? -1)
    }
    var manualControlsAvailable: Bool { connected && positionStateAvailable && !busy && !jogging && !softwareTrackingActive && (mode == 0 || mode == 3) }
    var cameraOn: Bool { connected && (mode == 0 || mode == 1 || mode == 3) }
    var cameraPowerAvailable: Bool { connected && !busy && !jogging && (0...3).contains(mode) }
    var micControlAvailable: Bool { cameraPowerAvailable && cameraOn && mic >= 0 }
    func setCameraPower(_ on: Bool) {
        guard cameraPowerAvailable, on != cameraOn else { return }
        poweringOff = !on
        if !on { stopSoftwareTracking(waitForCapture:true) }
        setMode(on ? 0 : 2)
    }
    var defaultChanged: Bool {
        editingDefault && defaultPosition.differs(fromPan: pan, tilt: tilt, zoom: currentZoom, fallbackZoom: defaultEditingZoom, zoomRange: currentZoomRange)
    }
    func recallDefault() {
        guard manualControlsAvailable else { return }
        editingDefault = false
        let position = defaultPosition
        perform { Int(pc_preset(position.pan, position.tilt, Self.availablePresetZoom(position.zoom))) }
    }
    func editDefault() {
        guard manualControlsAvailable else { return }
        if editingDefault {
            if defaultChanged { saveDefault() } else { editingDefault = false }
            return
        }
        // Begin at the stored framing; legacy defaults use the current zoom as the editing baseline.
        defaultEditingZoom = currentZoom
        editingDefault = true
        let position = defaultPosition
        if position.differs(fromPan: pan, tilt: tilt, zoom: currentZoom, zoomRange: currentZoomRange) {
            perform { Int(pc_preset(position.pan, position.tilt, Self.availablePresetZoom(position.zoom))) }
        }
    }
    private func saveDefault() {
        guard manualControlsAvailable, defaultChanged else { return }
        busy = true
        queue.async {
            var state = PCState()
            let success = pc_capture(&state) == 0
            let failure = success ? nil : String(cString: pc_error())
            let zoomCanBeSaved = success && state.zoomOK != 0 && VideoFormatControl.read().current?.supportsDigitalZoom == true
            DispatchQueue.main.async {
                self.busy = false
                if let failure { self.message = failure; return }
                let position = DefaultPosition(pan: state.pan, tilt: state.tilt, zoom: zoomCanBeSaved ? Int(state.zoom) : self.defaultPosition.zoom)
                if let data = try? JSONEncoder().encode(position) {
                    UserDefaults.standard.set(data, forKey: DefaultPosition.storageKey)
                    self.defaultPosition = position
                    self.editingDefault = false
                    self.apply(state, success: true)
                    self.message = "Connected"
                }
            }
        }
    }
    func cancelDefaultEdit() { editingDefault = false }
    private func applyDefaultIfNeeded() {
        // Never move the camera out of Privacy or interfere with AI Tracking.
        if mode == 2 { defaultPending = true; editingDefault = false }
        if mode == 1 { editingDefault = false }
        guard cameraPID == 0x00c0, defaultPending, manualControlsAvailable, !editingDefault else { return }
        defaultPending = false
        recallDefault()
    }
    @Published var presets: [CameraPreset] = (try? JSONDecoder().decode([CameraPreset].self, from: UserDefaults.standard.data(forKey: "cameraPresets") ?? Data())) ?? []
    private func persistPresets() {
        if let data = try? JSONEncoder().encode(presets) { UserDefaults.standard.set(data, forKey: "cameraPresets") }
    }
    func savePreset(_ name: String) {
        let cleaned = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
        guard !cleaned.isEmpty, manualControlsAvailable, !editingDefault, !CameraPreset.isReservedName(cleaned) else { return }
        busy = true
        queue.async {
            var state = PCState()
            let success = pc_capture(&state) == 0
            let failure = success ? nil : String(cString: pc_error())
            let zoomCanBeSaved = success && state.zoomOK != 0 && VideoFormatControl.read().current?.supportsDigitalZoom == true
            DispatchQueue.main.async {
                self.busy = false
                if let failure { self.message = failure; return }
                self.presets.append(CameraPreset(name: cleaned, pan: state.pan, tilt: state.tilt, zoom: zoomCanBeSaved ? Int(state.zoom) : -1))
                self.persistPresets(); self.apply(state, success: true); self.message = "Connected"
            }
        }
    }
    func deletePreset(_ id: UUID) { presets.removeAll { $0.id == id }; persistPresets() }
    func recall(_ preset: CameraPreset) {
        guard manualControlsAvailable, !editingDefault else { return }
        perform { Int(pc_preset(preset.pan,preset.tilt,Self.availablePresetZoom(preset.zoom))) }
    }
    @Published private(set) var audioMode = -1
    // Hardware queue only: a rejected automatic write is not retried on every poll.
    private var noiseDefaultAttempted = false
    private func readNoiseCancellation(productID: Int, mode: Int, format: VideoFormatState) -> Int {
        let current = Int(pc_audio_mode(-1))
        guard NoiseCancellationDefaultPolicy.shouldInitialize(
            productID: productID, mode: mode, current: current, inUse: format.inUse,
            formatKnown: !format.options.isEmpty,
            initialized: UserDefaults.standard.bool(forKey: NoiseCancellationDefaultPolicy.key),
            attempted: noiseDefaultAttempted
        ) else { return current }
        noiseDefaultAttempted = true
        let actual = current == NoiseCancellationDefaultPolicy.value ? current : Int(pc_audio_mode(Int32(NoiseCancellationDefaultPolicy.value)))
        if actual == NoiseCancellationDefaultPolicy.value {
            UserDefaults.standard.set(true, forKey: NoiseCancellationDefaultPolicy.key)
            return actual
        }
        // Keep the observed hardware value on rejection; do not pretend General is set.
        return Int(pc_audio_mode(-1))
    }
    @Published private(set) var autoPrivacySeconds = -1
    @Published private(set) var imageSettings = PCImageState()
    var deviceSettingsAvailable: Bool { cameraPowerAvailable && cameraOn && !softwareTrackingActive }
    func selectAudioMode(_ value: Int) {
        guard deviceSettingsAvailable, audioMode >= 1, (1...3).contains(value), value != audioMode else { return }
        busy = true
        queue.async {
            let actual = Int(pc_audio_mode(Int32(value)))
            if actual == value && pc_selected_pid() == 0x00c0 {
                UserDefaults.standard.set(true, forKey: NoiseCancellationDefaultPolicy.key)
            }
            let failure = actual == value ? nil : "Noise cancellation not confirmed"
            DispatchQueue.main.async {
                self.audioMode = actual
                self.busy = false
                self.message = failure ?? "Connected"
            }
        }
    }
    func selectAutoPrivacy(_ seconds: Int) {
        guard deviceSettingsAvailable, autoPrivacySeconds >= 0, [0,10,60,900].contains(seconds), seconds != autoPrivacySeconds else { return }
        busy = true
        queue.async {
            let actual = Int(pc_auto_privacy(Int32(seconds)))
            DispatchQueue.main.async {
                self.autoPrivacySeconds = actual
                self.busy = false
                self.message = actual == seconds ? "Connected" : "Auto Privacy setting not confirmed"
            }
        }
    }
    func selectImageControl(_ selector: Int, _ value: Int) {
        guard deviceSettingsAvailable else { return }
        busy = true
        queue.async {
            let rc = pc_image_set(Int32(selector),Int32(value))
            let failure = rc < 0 ? String(cString: pc_error()) : nil
            var state = PCImageState()
            _ = pc_image_read(&state)
            DispatchQueue.main.async {
                self.imageSettings = state
                self.busy = false
                self.message = failure ?? "Connected"
            }
        }
    }
    @Published private(set) var horizontalFlip = -1
    @Published private(set) var verticalFlip = -1
    var videoFlipAvailable: Bool { cameraPID == 0x00c0 && manualControlsAvailable }
    func selectVideoFlip(_ selector: Int, _ enabled: Bool) {
        guard videoFlipAvailable, selector == 1 || selector == 2,
              (selector == 1 ? horizontalFlip : verticalFlip) >= 0 else { return }
        busy = true
        queue.async {
            let requested:Int32 = enabled ? 1 : 0
            let actual=Int(pc_video_feature(Int32(selector),requested))
            DispatchQueue.main.async {
                if selector==1 { self.horizontalFlip=actual } else { self.verticalFlip=actual }
                self.busy=false
                self.message=actual==Int(requested) ? "Connected" : "Video flip not confirmed"
            }
        }
    }
    @Published private(set) var videoFormat = VideoFormatState()
    var videoFormatAvailable: Bool {
        connected && !busy && !jogging && !softwareTrackingActive && mode != 2 && mode >= 0 && !videoFormat.inUse && !videoFormat.options.isEmpty
    }
    func selectResolution(_ resolution: VideoResolution) {
        guard let option = videoFormat.fastestOption(for: resolution) else { return }
        selectVideoFormat(option)
    }
    func selectFrameRate(_ fps: Int) {
        guard let resolution = videoFormat.current?.resolution else { return }
        selectVideoFormat(VideoFormatOption(resolution: resolution, fps: fps))
    }
    private func selectVideoFormat(_ option: VideoFormatOption) {
        guard videoFormatAvailable, videoFormat.options.contains(option), videoFormat.current != option else { return }
        busy = true
        queue.async {
            // Recheck hardware Privacy mode before changing anything.
            let actualMode = Int(pc_mode(-1))
            guard actualMode >= 0, actualMode != 2 else {
                DispatchQueue.main.async { self.busy = false; self.mode = actualMode }
                return
            }
            let (state, failure) = VideoFormatControl.apply(option)
            DispatchQueue.main.async {
                self.videoFormat = state
                self.busy = false
                self.message = failure ?? "Connected"
            }
        }
    }
    private var polling = false
    // A valid HID mode report establishes presence independently of UVC PTZ
    // availability. Privacy must not be delayed by image-settings reads.
    @Published private var positionStateAvailable = false
    private func applyReportedStatus(mode actual: Int, mic micState: Int) {
        mode = actual; mic = micState
        connected = (0...3).contains(actual)
        if actual == 2 || actual < 0 {
            positionStateAvailable = false
            defaultPending = true
            editingDefault = false
        } else if actual == 1 { editingDefault = false }
        validateTrackingMode()
    }
    func pollStatus() {
        guard cameraPID > 0, !busy, !jogging, !polling else { return }
        polling = true
        let work = { [weak self] in
            guard let self else { return }
            let actual=Int(pc_mode(-1))
            let micState=actual>=0 ? Int(pc_mic(-1)) : -1
            // Publish the hardware state before any LED synchronization.
            DispatchQueue.main.async {
                guard !self.busy, !self.jogging else { self.polling=false; return }
                self.applyReportedStatus(mode:actual,mic:micState)
                self.polling=false
            }
            self.syncMicrophoneIndicator(mode:actual,mic:micState)
        }
        if softwareTrackingActive {
            if !softwareTracker.tryHardwarePoll(work) { polling=false }
        } else { queue.async(execute:work) }
    }
    // Extra timer ticks do not perform USB work unless an alternate color is
    // actually due. The existing camera-mode/mic polls remain authoritative.
    func pollTrackingIndicator() {
        guard cameraPID == 0x00c0, connected, mic == 1,
              mode == 1 || softwareTrackingActive, !busy, !jogging, !polling else { return }
        polling = true
        let work = { [weak self] in
            guard let self else { return }
            if self.microphoneIndicator.alternationDue() {
                let actual = Int(pc_mode(-1))
                let micState = actual >= 0 ? Int(pc_mic(-1)) : -1
                self.syncMicrophoneIndicator(mode: actual, mic: micState)
            }
            DispatchQueue.main.async { self.polling = false }
        }
        if softwareTrackingActive {
            if !softwareTracker.tryHardwarePoll(work) { polling = false }
        } else { queue.async(execute: work) }
    }
    func pollState() {
        guard !busy, !jogging, !polling else { return }
        polling = true
        if softwareTrackingActive {
            // Keep hardware mode/mic monitored, without the expensive settings
            // scan competing with each rolling gimbal correction.
            if !softwareTracker.tryHardwarePoll({
                let actual = Int(pc_mode(-1))
                let micState = Int(pc_mic(-1))
                self.syncMicrophoneIndicator(mode: actual,mic:micState)
                let orientationValid=actual>=0 && self.softwareTracker.validateVideoOrientation()
                if !orientationValid { _ = pt_release() }
                DispatchQueue.main.async {
                    self.polling=false
                    guard !self.busy else { return }
                    self.applyReportedStatus(mode:actual,mic:micState)
                    if !orientationValid { self.stopSoftwareTracking(status:"Video orientation changed") }
                }
            }) { polling = false }
            return
        }
        queue.async {
            let previous = Int(pc_selected_pid())
            let detected = Int(pc_detect_camera())
            let wirelessDetected = detected == 0 && VideoFormatControl.wirelessDevicePresent()
            if previous != Int(pc_selected_pid()) { self.microphoneIndicator = StatusLEDIndicator() }
            let actual = detected > 0 ? Int(pc_mode(-1)) : -1
            let micState = detected > 0 ? Int(pc_mic(-1)) : -1
            DispatchQueue.main.async {
                guard !self.busy, !self.jogging else { return }
                if self.cameraPID != detected {
                    self.positionStateAvailable=false; self.defaultPending=true; self.editingDefault=false
                }
                self.cameraPID=detected
                self.wirelessDetected=wirelessDetected
                self.applyReportedStatus(mode:actual,mic:micState)
            }
            self.syncMicrophoneIndicator(mode: actual, mic: micState)
            // While physically private, the UVC pose may be stale and no
            // image control is usable. Avoid slow or misleading queries.
            if actual == 2 || actual < 0 {
                DispatchQueue.main.async { self.polling=false }
                return
            }
            var state = PCState(); let success = detected > 0 && pc_read(&state) == 0
            let videoFormat = success ? VideoFormatControl.read() : VideoFormatState()
            let horizontalFlip=success && detected==0x00c0 ? Int(pc_video_feature(1,-1)) : -1
            let verticalFlip=success && detected==0x00c0 ? Int(pc_video_feature(2,-1)) : -1
            let audioMode = success ? self.readNoiseCancellation(productID: detected, mode: actual, format: videoFormat) : -1
            let autoPrivacy = success ? Int(pc_auto_privacy(-1)) : -1
            var imageSettings = PCImageState()
            if success { _ = pc_image_read(&imageSettings) }
            // The owner can fold the device during the full scan. Read the
            // final mode rather than applying a stale Standard snapshot.
            let finalMode=Int(pc_mode(-1))
            let finalMic=finalMode==actual ? micState : Int(pc_mic(-1))
            DispatchQueue.main.async {
                self.polling = false
                guard !self.busy, !self.jogging else { return }
                self.videoFormat = videoFormat
                if self.cameraPID != detected { self.defaultPending = true; self.editingDefault = false }
                self.cameraPID = detected
                self.wirelessDetected = wirelessDetected
                if finalMode != 2 { self.apply(state, success: success) }
                self.applyReportedStatus(mode:finalMode,mic:finalMic)
                self.audioMode = audioMode
                self.horizontalFlip = horizontalFlip
                self.verticalFlip = verticalFlip
                self.autoPrivacySeconds = autoPrivacy
                self.imageSettings = imageSettings
                self.validateTrackingMode()
                self.applyDefaultIfNeeded()
            }
        }
    }
    @Published private(set) var cameraPID = 0
    @Published private(set) var wirelessDetected = false
    var cameraConnectionLabel: String {
        switch cameraPID {
        case -1: return "Multiple cameras"
        case 0x00c0: return "EMEET PIXY 4K"
        case 0x0118: return "EMEET PIXY 2K"
        default: return wirelessDetected ? "EMEET PIXY 4K W" : "Not connected"
        }
    }
    var cameraConnectionHelp: String {
        switch cameraPID {
        case -1: return "Connect only one supported PIXY camera"
        case 0x00c0: return connected ? "EMEET PIXY 4K (USB)" : "EMEET PIXY 4K detected; controls unavailable"
        case 0x0118: return connected ? "EMEET PIXY 2K (experimental USB support)" : "EMEET PIXY 2K detected; controls unavailable"
        default: return wirelessDetected ? "EMEET PIXY 4K Wireless (detected; controls not yet supported)" : "No supported PIXY camera connected"
        }
    }
    @Published var connected = false
    @Published var busy = false
    @Published var jogging = false
    @Published var mode = -1
    @Published var mic = -1
    @Published var pan = 0.0
    @Published var tilt = 0.0
    @Published var zoom = 0
    @Published var zoomMin = 0
    @Published var zoomMax = 0
    @Published var zoomAvailable = false
    @Published var message = "Connecting…"
    private let queue = DispatchQueue(label: "PixyConsole.hardware")
    private var microphoneIndicator = StatusLEDIndicator()
    @discardableResult private func syncMicrophoneIndicator(mode: Int, mic: Int) -> Bool {
        // Preserve the native 2K indicator until its LED command is verified.
        guard pc_selected_pid() == 0x00c0 else { return true }
        return microphoneIndicator.synchronize(mode: mode, mic: mic, softwareTracking: trackingLEDActive) { color, expectedMode in
            guard pc_mic(-1) == Int32(mic) else { return false }
            return pc_status_led_set(Int32(color), Int32(expectedMode)) == 0
        }
    }
    private var jogTimer: Timer?
    private var jogGeneration = 0
    private var jogInFlight = false
    // Map view-relative arrow actions to physical motor directions. Fetch
    // the relevant firmware state when the gesture starts, so an external
    // orientation change cannot make a new jog move in the opposite direction.
    private static func screenMovement(pan: Int, tilt: Int) -> TrackingCorrection? {
        let pid=pc_selected_pid()
        if pid==0x0118 { return TrackingCorrection(pan:Double(pan),tilt:Double(tilt)) }
        guard pid==0x00c0 else { return nil }
        let h=pan==0 ? 0 : Int(pc_video_feature(1,-1))
        let v=tilt==0 ? 0 : Int(pc_video_feature(2,-1))
        guard (0...1).contains(h), (0...1).contains(v) else { return nil }
        return TrackingVideoOrientation(horizontal:h==1,vertical:v==1)
            .motorCorrection(TrackingCorrection(pan:Double(pan),tilt:Double(tilt)))
    }
    func startJog(_ axis: Int, _ direction: Int) {
        guard manualControlsAvailable else { return }
        jogging = true; jogGeneration += 1
        let generation = jogGeneration
        queue.async {
            let movement=Self.screenMovement(pan:axis==1 ? direction : 0,tilt:axis==2 ? direction : 0)
            let rc=movement.map { pc_jog_begin(Int32(axis),Int32(axis==1 ? $0.pan : $0.tilt)) } ?? -1
            let failure = movement == nil ? "Video orientation unavailable" : rc < 0 ? String(cString: pc_error()) : nil
            DispatchQueue.main.async {
                guard self.jogging, self.jogGeneration == generation else { return }
                if let failure { self.message = failure; self.endJog(); return }
                let timer = Timer(timeInterval: 0.055, repeats: true) { [weak self] _ in self?.jogTick(generation) }
                self.jogTimer = timer; RunLoop.main.add(timer, forMode: .common)
            }
        }
    }
    private func jogTick(_ generation: Int) {
        guard jogging, jogGeneration == generation, !jogInFlight else { return }
        jogInFlight = true
        queue.async {
            let rc = pc_jog_step()
            let failure = rc < 0 ? String(cString: pc_error()) : nil
            DispatchQueue.main.async {
                self.jogInFlight = false
                guard self.jogging, self.jogGeneration == generation else { return }
                if let failure { self.message = failure; self.endJog() }
            }
        }
    }
    func endJog() {
        guard jogging else { return }
        jogging = false; jogGeneration += 1; jogTimer?.invalidate(); jogTimer = nil
        busy = true
        queue.async {
            let rc = pc_jog_end()
            let failure = rc < 0 ? String(cString: pc_error()) : nil
            var state = PCState(); let success = pc_read(&state) == 0
            DispatchQueue.main.async {
                self.busy = false; self.apply(state, success: success)
                if let failure { self.message = failure }
            }
        }
    }
    func stopForQuit() {
        jogTimer?.invalidate()
        stopSoftwareTracking(waitForCapture:true)
        queue.sync {
            _ = pc_jog_end()
            self.microphoneIndicator.restoreOnQuit(mode: Int(pc_mode(-1))) { color, mode in
                pc_status_led_set(Int32(color), Int32(mode)) == 0
            }
        }
    }
    func refresh() { pollState() }
    // Accessibility activation of the same direction controls uses the same
    // view-relative mapping. Absolute Center and presets remain physical.
    func move(_ x: Int, _ y: Int) {
        guard manualControlsAvailable else { return }
        perform {
            guard let movement=Self.screenMovement(pan:x,tilt:y) else { return -1 }
            return Int(pc_move(Int32(movement.pan*3600),Int32(movement.tilt*3600),1))
        }
    }
    func center() { guard manualControlsAvailable else { return }; perform({ Int(pc_center_fast()) }) }
    func setZoom(_ requested: Int) {
        guard manualControlsAvailable, zoomUsable, let range = currentZoomRange else { return }
        let target = min(max(requested, range.lowerBound), range.upperBound)
        guard target != zoom else { return }
        perform {
            // Another client may have negotiated a different format or camera mode.
            guard VideoFormatControl.read().current?.supportsDigitalZoom == true else { return 0 }
            let actualMode = Int(pc_mode(-1))
            guard actualMode == 0 || actualMode == 3 else { return 0 }
            return Int(pc_zoom_set(Int32(target)))
        }
    }
    func setMode(_ requested: Int) {
        guard !busy, !jogging else { return }
        if requested != 0 { stopSoftwareTracking(waitForCapture:true) }
        busy = true
        queue.async {
            let transition = CameraModeTransition.apply(requested, mode: { Int(pc_mode(Int32($0))) }, center: { pc_selected_pid() == 0x0118 || pc_center_fast() == 0 })
            let actual = transition.actual
            let failure = actual < 0 ? String(cString: pc_error()) : nil
            let micState = Int(pc_mic(-1))
            self.syncMicrophoneIndicator(mode: actual, mic: micState)
            var state = PCState()
            let success = pc_read(&state) == 0
            let videoFormat = success ? VideoFormatControl.read() : VideoFormatState()
            DispatchQueue.main.async {
                self.videoFormat = videoFormat
                self.busy = false; self.mode = actual; self.mic = micState
                if requested != 2 || actual == 2 { self.poweringOff = false }
                self.apply(state, success: success)
                self.applyReportedStatus(mode:actual,mic:micState)
                if let failure { self.message = failure }
                else if actual == 3 { self.message = "Connected" }
                else if actual != requested && !(requested == 0 && actual == 1) { self.message = "Mode reported by camera differs" }
                else if transition.centeringFailed { self.message = "Privacy active; center position could not be confirmed" }
                else { self.message = "Mode confirmed" }
                self.applyDefaultIfNeeded()
            }
        }
    }
    func toggleMic() {
        guard micControlAvailable else { return }
        let desired = mic == 1 ? 0 : 1
        busy = true
        queue.async {
            let mode = Int(pc_mode(-1))
            guard mode == 0 || mode == 1 || mode == 3 else {
                DispatchQueue.main.async { self.mode = mode; self.busy = false; self.message = "Microphone control unavailable" }
                return
            }
            let actual = Int(pc_mic(Int32(desired)))
            let currentMode = Int(pc_mode(-1))
            let indicatorOK = self.syncMicrophoneIndicator(mode: currentMode, mic: actual)
            DispatchQueue.main.async {
                self.mode = currentMode; self.mic = actual; self.busy = false
                self.message = actual != desired ? "Microphone control unavailable" : indicatorOK ? "Microphone state confirmed" : "Microphone changed; LED unavailable"
            }
        }
    }
    private func apply(_ state: PCState, success: Bool) {
        positionStateAvailable = success
        connected = success
        if success {
            pan = Double(state.pan)/3600; tilt = Double(state.tilt)/3600
            zoom = Int(state.zoom); zoomMin = Int(state.zoomMin); zoomMax = Int(state.zoomMax)
            zoomAvailable = state.zoomOK != 0
            if editingDefault && defaultEditingZoom == nil { defaultEditingZoom = currentZoom }
        } else {
            zoomAvailable = false
            defaultPending = true
            editingDefault = false
        }
    }
    private func perform(_ operation: @escaping () -> Int, readMode: Bool = false) {
        guard !busy, !jogging else { return }; busy = true
        queue.async {
            let rc = operation()
            let failure = rc < 0 ? String(cString: pc_error()) : nil
            var state = PCState(); let success = pc_read(&state) == 0
            let readFailure = success ? nil : String(cString: pc_error())
            let actualMode = readMode ? Int(pc_mode(-1)) : nil
            let videoFormat = readMode ? (success ? VideoFormatControl.read() : VideoFormatState()) : nil
            let micState = Int(pc_mic(-1))
            if let actualMode { self.syncMicrophoneIndicator(mode: actualMode, mic: micState) }
            DispatchQueue.main.async {
                if let videoFormat { self.videoFormat = videoFormat }
                self.busy = false; self.apply(state, success: success); self.mic = micState
                if let actualMode { self.mode = actualMode }
                self.message = failure ?? readFailure ?? "Connected"
                if readMode { self.applyDefaultIfNeeded() }
            }
        }
    }
}

// Preserve the original artwork and the colored indicators at native Retina scale.
private enum CameraStatusIcon: String {
    case standard, tracking, privacy, muted = "standard_muted", mutedTracking = "tracking_muted", unavailable

    init(mode: Int, connected: Bool, mic: Int, softwareTracking: Bool = false) {
        guard connected, (0...3).contains(mode) else { self = .unavailable; return }
        if mode == 2 { self = .privacy }
        else if mic == 1 { self = (mode == 1 || softwareTracking) ? .mutedTracking : .muted }
        else if mode == 1 || softwareTracking { self = .tracking }
        else { self = .standard }
    }

    var description: String {
        switch self {
        case .standard: "Standard"
        case .tracking: "AI Tracking"
        case .privacy: "Privacy"
        case .muted: "Standard, microphone muted"
        case .mutedTracking: "AI Tracking, microphone muted"
        case .unavailable: "Disconnected or unavailable"
        }
    }

    static func label(mode: Int, connected: Bool, mic: Int, softwareTracking: Bool) -> String {
        if connected && softwareTracking && (mode == 0 || mode == 3) {
            return mic == 1 ? "Software Tracking, microphone muted" : "Software Tracking"
        }
        if connected && mode == 3 { return mic == 1 ? "Standby, microphone muted" : "Standby" }
        return Self(mode: mode, connected: connected, mic: mic, softwareTracking: softwareTracking).description
    }

    func image(dark: Bool) -> NSImage {
        if let url = Bundle.main.url(forResource: "pixy_" + rawValue + (dark ? "" : "_light"), withExtension: "svg", subdirectory: "StatusIcons"),
           let icon = NSImage(contentsOf: url) {
            icon.isTemplate = false
            icon.accessibilityDescription = description
            return icon
        }
        return NSImage(systemSymbolName: "web.camera", accessibilityDescription: description) ?? NSImage(size: NSSize(width: 24, height: 24))
    }
}

private enum PanelSection: Hashable, CaseIterable {
    case positions, tracking, video, audio, image, camera, collapsed

    func toggled(_ section: Self) -> Self {
        if self != section { return section }
        // Closing another section restores the default Saved Positions.
        // Clicking Saved Positions itself explicitly collapses every section.
        return section == .positions ? .collapsed : .positions
    }
}

private enum PopoverLayout {
    static func maxHeight(visibleHeight: CGFloat) -> CGFloat { max(100, floor(visibleHeight - 36)) }
    static func constrainedHeight(contentHeight: CGFloat, maximum: CGFloat) -> CGFloat {
        min(maximum, max(1, contentHeight))
    }
}
private struct PanelContentHeight: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

struct Panel: View {
    @ObservedObject var model: CameraModel
    let close: () -> Void
    var resize: () -> Void = {}
    @State private var presetName = ""
    @State private var expandedSection: PanelSection = .positions
    @State private var measuredContentHeight: CGFloat = 0
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        ScrollView(.vertical) {
            panelContent
                .background(GeometryReader { proxy in
                    Color.clear.preference(key: PanelContentHeight.self, value: proxy.size.height)
                })
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicators(.hidden)
        .frame(width: 340, height: PopoverLayout.constrainedHeight(
            contentHeight: measuredContentHeight > 0 ? measuredContentHeight : 530,
            maximum: model.panelMaxHeight))
        .fixedSize(horizontal: false, vertical: true)
        .onPreferenceChange(PanelContentHeight.self) { height in
            guard height > 0, abs(height - measuredContentHeight) >= 0.5 else { return }
            measuredContentHeight = height
            DispatchQueue.main.async { resize() }
        }
        .onChange(of: model.panelMaxHeight) { _, _ in DispatchQueue.main.async { resize() } }
        .onDisappear { model.endJog(); expandedSection = .positions }
    }

    private var panelContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center) {
                Image(nsImage: CameraStatusIcon(mode: model.mode, connected: model.connected, mic: model.mic, softwareTracking: model.softwareTrackingActive).image(dark: colorScheme == .dark))
                    .resizable().scaledToFit().frame(width: 40, height: 40)
                    .accessibilityLabel(CameraStatusIcon.label(mode: model.mode, connected: model.connected, mic: model.mic, softwareTracking: model.softwareTrackingActive))
                VStack(alignment: .leading, spacing: 3) {
                    Text("PixyConsole").font(.headline)
                    HStack(spacing: 5) {
                        Circle().fill(connectionColor).frame(width: 7, height: 7).accessibilityHidden(true)
                        Text(model.cameraConnectionLabel).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .help(model.cameraConnectionHelp)
                    .accessibilityLabel(model.cameraConnectionHelp)
                }
                Spacer()
                Toggle("Camera", isOn: Binding(
                    get: { model.cameraOn },
                    set: { model.setCameraPower($0) }
                ))
                .toggleStyle(.switch)
                .fixedSize()
                .disabled(!model.cameraPowerAvailable)
                .help(model.cameraOn ? "Turn camera OFF (Privacy mode)" : "Turn camera ON")
            }
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                Text("Position").font(.subheadline.weight(.semibold))
                HStack(spacing: 18) {
                    RadialPositionControl(model: model)
                    VStack(alignment: .leading, spacing: 8) {
                        positionReadout("Pan", String(format: "%+.0f°", model.pan))
                        positionReadout("Tilt", String(format: "%+.0f°", model.tilt))
                        Divider()
                        ZoomSlider(model: model)
                    }.frame(maxWidth: .infinity)
                }
            }.disabled(!model.connected || model.busy || model.mode == 2 || model.mode == 1 || model.softwareTrackingActive)
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                accordion(.positions, title: "Saved Positions", trailing: EmptyView()) {
                VStack(spacing: presetRowSpacing) {
                    HStack(spacing: 8) {
                        Button { model.recallDefault() } label: { presetLabel("Startup") }
                            .buttonStyle(.bordered)
                            .disabled(!model.manualControlsAvailable)
                        Button { model.editDefault() } label: {
                            presetActionLabel(model.defaultChanged ? "checkmark" : "pencil")
                        }
                        .buttonStyle(.bordered)
                        .tint(model.editingDefault ? .accentColor : nil)
                        .disabled(!model.manualControlsAvailable)
                        .help(model.defaultChanged ? "Save startup position" : model.editingDefault ? "Cancel editing" : "Edit startup position")
                        .accessibilityLabel(model.defaultChanged ? "Save startup position" : model.editingDefault ? "Cancel editing" : "Edit startup position")
                    }.frame(height: presetRowHeight)
                    if !model.presets.isEmpty {
                        ScrollView {
                            VStack(spacing: presetRowSpacing) {
                                ForEach(model.presets) { preset in
                                    HStack(spacing: 8) {
                                        Button { model.recall(preset) } label: { presetLabel(preset.name) }
                                            .buttonStyle(.bordered)
                                            .disabled(!model.manualControlsAvailable || model.editingDefault)
                                        Button { model.deletePreset(preset.id) } label: { presetActionLabel("trash") }
                                            .buttonStyle(.bordered)
                                            .help("Delete preset")
                                            .accessibilityLabel("Delete \(preset.name)")
                                    }.frame(height: presetRowHeight)
                                }
                            }
                        }.frame(height: min(CGFloat(model.presets.count) * (presetRowHeight + presetRowSpacing) - presetRowSpacing, 128))
                    }
                }
                HStack(spacing: 8) {
                    TextField("Position name", text: $presetName).textFieldStyle(.roundedBorder)
                    Button { model.savePreset(presetName); presetName = "" } label: { Label("Save", systemImage: "plus") }
                        .buttonStyle(.borderedProminent).disabled(presetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || CameraPreset.isReservedName(presetName))
                }.disabled(!model.manualControlsAvailable || model.editingDefault)
                }
                Divider()
                accordion(.tracking, title: "Software Tracking", trailing:
                    Toggle("Software Tracking", isOn: Binding(get: { model.softwareTrackingActive }, set: { model.setSoftwareTracking($0) }))
                        .labelsHidden().toggleStyle(.switch).disabled(!model.softwareTrackingAvailable)
                        .help(model.softwareTrackingStatus.isEmpty ? "Local face tracking" : model.softwareTrackingStatus)
                ) {
                    
                    HStack {
                        Text("Responsiveness").font(.caption)
                        Spacer()
                        Text("\(Int(model.trackingResponsiveness.rounded()))%").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    HStack(spacing:8) {
                        Image(systemName:"tortoise").foregroundStyle(.secondary).accessibilityHidden(true).help("Less responsive")
                        Slider(value:Binding(get:{model.trackingResponsiveness},set:{model.setTrackingResponsiveness($0)}),in:0...100)
                            .labelsHidden().accessibilityLabel("Responsiveness")
                            .accessibilityValue("\(Int(model.trackingResponsiveness.rounded())) percent")
                        Image(systemName:"hare").foregroundStyle(.secondary).accessibilityHidden(true).help("More responsive")
                    }.font(.system(size:14))
                    .disabled(!model.softwareTrackingActive)
                    .help(model.softwareTrackingActive ? "Adjust tracking sensitivity" : "Enable Software Tracking to adjust responsiveness")
                    Text(model.cameraPID == 0x0118 ? "Software Tracking awaits motor verification on PIXY 2K." : "Useful when AI Tracking struggles in low light. All processing runs locally on your Mac using Apple’s Vision framework.")
                        .font(.caption2).foregroundStyle(.secondary)
                    if model.mode == 1 {
                        Text("Disable the camera’s AI Tracking gesture first.").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Divider()
                accordion(.video, title: "Video", trailing: EmptyView()) {
                HStack(alignment: .center, spacing: 8) {
                    HStack(spacing: 8) {
                    Picker("Resolution", selection: Binding<VideoResolution?>(
                        get: { model.videoFormat.current?.resolution },
                        set: { if let value = $0 { model.selectResolution(value) } }
                    )) {
                        if model.videoFormat.current == nil { Text("Unavailable").tag(nil as VideoResolution?) }
                        ForEach(Array(Set(model.videoFormat.options.map(\.resolution))).sorted(), id: \.self) { value in
                            Text(value.label).tag(Optional(value))
                        }
                    }.labelsHidden().accessibilityLabel("Resolution")
                    Picker("Frame rate", selection: Binding<Int?>(
                        get: { model.videoFormat.current?.fps },
                        set: { if let value = $0 { model.selectFrameRate(value) } }
                    )) {
                        if model.videoFormat.current == nil { Text("—").tag(nil as Int?) }
                        ForEach(model.videoFormat.options.filter { $0.resolution == model.videoFormat.current?.resolution }, id: \.self) { option in
                            Text("\(option.fps) fps" + (option.supportsDigitalZoom ? "" : " (No zoom)")).tag(Optional(option.fps))
                        }
                    }.labelsHidden().accessibilityLabel("Frame rate")
                    }.pickerStyle(.menu).disabled(!model.videoFormatAvailable)
                    Spacer(minLength: 0)
                }
                Text(model.videoFormat.inUse ? "Camera is in use. Change format after closing the other app." : "Other apps may override the selected format.")
                    .font(.caption2).foregroundStyle(.secondary)
                HStack {
                    Text("Horizontal flip").font(.caption)
                    Spacer()
                    Toggle("Horizontal flip", isOn: Binding(get:{ model.horizontalFlip == 1 },set:{ model.selectVideoFlip(1,$0) }))
                        .labelsHidden().toggleStyle(.switch).controlSize(.small)
                        .accessibilityLabel("Horizontal flip")
                        .disabled(!model.videoFlipAvailable || model.horizontalFlip < 0)
                        .help("Mirror the physical camera image horizontally")
                }
                HStack {
                    Text("Vertical flip").font(.caption)
                    Spacer()
                    Toggle("Vertical flip", isOn: Binding(get:{ model.verticalFlip == 1 },set:{ model.selectVideoFlip(2,$0) }))
                        .labelsHidden().toggleStyle(.switch).controlSize(.small)
                        .accessibilityLabel("Vertical flip")
                        .disabled(!model.videoFlipAvailable || model.verticalFlip < 0)
                        .help("Mirror the physical camera image vertically")
                }
                }
                Divider()
                accordion(.audio, title: "Audio", trailing: microphoneButton) {
                    HStack {
                        Text("Noise cancellation").font(.caption)
                        Spacer()
                        Picker("Noise cancellation", selection: Binding(
                            get: { model.audioMode }, set: { model.selectAudioMode($0) }
                        )) {
                            if ![1,2,3].contains(model.audioMode) { Text("Unavailable").tag(model.audioMode) }
                            Text("Light").tag(3)
                            Text("General").tag(2)
                            Text("Strong").tag(1)
                        }.labelsHidden().accessibilityLabel("Noise cancellation")
                        .pickerStyle(.menu).disabled(!model.deviceSettingsAvailable || model.audioMode < 1)
                    }
                }
                Divider()
                accordion(.image, title: "Image", trailing: EmptyView()) {
                    ScrollView {
                    VStack(alignment: .leading, spacing: 9) {
                    let settings = model.imageSettings
                    if model.mode == 3 { Text("Open a video preview to change Brightness.").font(.caption2).foregroundStyle(.secondary) }
                    HStack {
                        Text("White Balance").font(.caption)
                        Spacer()
                        Picker("White Balance", selection: Binding(
                            get: { Int(settings.whiteBalanceAuto.value) },
                            set: { model.selectImageControl(11,$0) }
                        )) {
                            Text("Manual").tag(0)
                            Text("Auto").tag(1)
                        }.labelsHidden().accessibilityLabel("White Balance mode").pickerStyle(.segmented)
                        .frame(width: 132).disabled(!model.deviceSettingsAvailable || settings.whiteBalanceAuto.writable == 0)
                    }
                    ImageAdjustmentRow(title: "Temperature", control: settings.whiteBalance, suffix: " K",
                        enabled: model.deviceSettingsAvailable && settings.whiteBalanceAuto.available != 0 && settings.whiteBalanceAuto.value == 0) { model.selectImageControl(10,$0) }
                    ImageAdjustmentRow(title: "Brightness", control: settings.brightness, enabled: model.deviceSettingsAvailable && model.mode != 3) { model.selectImageControl(2,$0) }
                    ImageAdjustmentRow(title: "Contrast", control: settings.contrast, enabled: model.deviceSettingsAvailable) { model.selectImageControl(3,$0) }
                    ImageAdjustmentRow(title: "Color Tone", control: settings.hue, enabled: model.deviceSettingsAvailable) { model.selectImageControl(6,$0) }
                    ImageAdjustmentRow(title: "Saturation", control: settings.saturation, enabled: model.deviceSettingsAvailable) { model.selectImageControl(7,$0) }
                    ImageAdjustmentRow(title: "Clarity", control: settings.sharpness, enabled: model.deviceSettingsAvailable) { model.selectImageControl(8,$0) }
                    }
                    }.frame(height: min(200, max(110, model.panelMaxHeight - 554)))
                }
                Divider()
                accordion(.camera, title: "Camera settings", trailing: EmptyView()) {
                    let settings = model.imageSettings
                    if model.mode == 3 { Text("Open a video preview to change Anti-Flicker.").font(.caption2).foregroundStyle(.secondary) }
                    HStack {
                        Text("Anti-Flicker").font(.caption)
                        Spacer()
                        Picker("Anti-Flicker", selection: Binding(
                            get: { Int(settings.antiFlicker.value) },
                            set: { model.selectImageControl(5,$0) }
                        )) {
                            if settings.antiFlicker.available == 0 { Text("Unavailable").tag(Int(settings.antiFlicker.value)) }
                            Text("50 Hz").tag(1)
                            Text("60 Hz").tag(2)
                        }.labelsHidden().accessibilityLabel("Anti-Flicker").pickerStyle(.menu)
                        .disabled(!model.deviceSettingsAvailable || settings.antiFlicker.writable == 0 || model.mode == 3)
                        .help(model.mode == 3 ? "Start a video preview to change anti-flicker" : "Set lighting frequency")
                    }
                    HStack {
                        HStack(spacing: 5) {
                            Text("Auto Privacy").font(.caption)
                            InfoTooltip(message: "Auto Privacy may also mute the microphone when it activates. Use Never for audio-only calls.")
                        }
                        Spacer()
                        Picker("Auto Privacy", selection: Binding(get: { model.autoPrivacySeconds }, set: { model.selectAutoPrivacy($0) })) {
                            if ![0,10,60,900].contains(model.autoPrivacySeconds) { Text("Unavailable").tag(model.autoPrivacySeconds) }
                            Text("Never").tag(0)
                            Text("10 sec").tag(10)
                            Text("1 min").tag(60)
                            Text("15 min").tag(900)
                        }.labelsHidden().accessibilityLabel("Auto Privacy").pickerStyle(.menu)
                        .disabled(!model.deviceSettingsAvailable || model.autoPrivacySeconds < 0)
                    }
                }
            }
            if !model.softwareTrackingActive && !model.softwareTrackingStatus.isEmpty {
                Text(model.softwareTrackingStatus).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
            }
            if model.message != "Connected" && model.message != "Connecting…" && model.message != "Mode confirmed" && model.message != "Microphone state confirmed" {
                Text(model.message).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
            }
        }.padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 16).frame(width: 340).fixedSize(horizontal: false, vertical: true)

    }
    private var microphoneButton: some View {
        Button { model.toggleMic() } label: {
            Label(model.mic == 1 ? "Unmute" : "Mute", systemImage: model.mic == 1 ? "mic" : "mic.slash")
                .font(.caption).fixedSize()
        }
        .buttonStyle(.bordered)
        .disabled(!model.micControlAvailable)
        .help(model.mode == 2 ? "Microphone control unavailable in Privacy mode" : model.mic < 0 ? "Microphone control unavailable" : model.mic == 1 ? "Unmute microphone" : "Mute microphone")
    }
    private func accordion<Trailing: View, Content: View>(_ section: PanelSection, title: String, trailing: Trailing,
        @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Button {
                    if expandedSection == .positions { model.cancelDefaultEdit() }
                    expandedSection = expandedSection.toggled(section)
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: expandedSection == section ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold)).frame(width: 10)
                        Text(title).font(.subheadline.weight(.semibold))
                        Spacer()
                    }.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(title)
                .accessibilityValue(expandedSection == section ? "Expanded" : "Collapsed")
                trailing
            }
            if expandedSection == section {
                VStack(alignment: .leading, spacing: 9, content: content)
            }
        }
    }
    private let presetRowHeight: CGFloat = 24
    private let presetRowSpacing: CGFloat = 5
    private func presetLabel(_ name: String) -> some View {
        HStack {
            Image(systemName: "scope").frame(width: 16, height: 16)
            Text(name).lineLimit(1)
            Spacer()
            Image(systemName: "chevron.right")
        }.frame(maxWidth: .infinity).frame(height: 16)
    }
    private func presetActionLabel(_ symbol: String) -> some View {
        Image(systemName: symbol).frame(width: 20, height: 16)
    }
    private var connectionColor: Color {
        if colorScheme == .dark { return model.connected ? .green : .red }
        return model.connected ? Color(red: 0/255, green: 132/255, blue: 47/255)
            : Color(red: 225/255, green: 24/255, blue: 32/255)
    }
    private func positionReadout(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Text(value).monospacedDigit()
        }.font(.caption)
    }
}
private struct InfoTooltip: View {
    let message: String
    @State private var showing = false
    var body: some View {
        NativeInfoButton(message: message, action: { showing.toggle() })
            .frame(width: 14, height: 14)
            .popover(isPresented: $showing, arrowEdge: .bottom) {
                Text(message).font(.caption).fixedSize(horizontal: false, vertical: true)
                    .padding(12).frame(width: 224)
            }
    }
}

private struct NativeInfoButton: NSViewRepresentable {
    let message: String
    let action: () -> Void
    final class Coordinator: NSObject {
        var action: () -> Void
        init(action: @escaping () -> Void) { self.action = action }
        @objc func clicked(_ sender: Any?) { action() }
    }
    func makeCoordinator() -> Coordinator { Coordinator(action: action) }
    func makeNSView(context: Context) -> NSButton {
        let icon = NSImage(systemSymbolName: "info.circle", accessibilityDescription: "Auto Privacy information")!
            .withSymbolConfiguration(.init(pointSize: 12, weight: .regular))!
        let button = NSButton(image: icon, target: context.coordinator, action: #selector(Coordinator.clicked(_:)))
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.contentTintColor = .secondaryLabelColor
        button.toolTip = message
        button.setAccessibilityLabel("Auto Privacy information")
        button.setAccessibilityHelp(message)
        return button
    }
    func updateNSView(_ button: NSButton, context: Context) {
        context.coordinator.action = action
        button.toolTip = message
        button.setAccessibilityHelp(message)
    }
}

private struct ImageAdjustmentRow: View {
    let title: String
    let control: PCImageControl
    var suffix = ""
    let enabled: Bool
    let commit: (Int) -> Void
    @State private var draft: Double
    @State private var editing = false
    init(title: String, control: PCImageControl, suffix: String = "", enabled: Bool, commit: @escaping (Int) -> Void) {
        self.title = title; self.control = control; self.suffix = suffix; self.enabled = enabled; self.commit = commit
        _draft = State(initialValue: Double(control.value))
    }
    var body: some View {
        HStack(spacing: 8) {
            Text(title).font(.caption).frame(width: 89, alignment: .leading)
            if control.available != 0 && control.maximum > control.minimum {
                Slider(value: Binding(get: { min(max(draft,Double(control.minimum)),Double(control.maximum)) },
                    set: { next in
                        let lower = Double(control.minimum), upper = Double(control.maximum)
                        let step = Double(max(1, control.step))
                        let snapped = min(upper, max(lower, lower + ((next - lower) / step).rounded() * step))
                        draft = snapped
                        if !editing && Int(snapped.rounded()) != control.value { commit(Int(snapped.rounded())) }
                    }), in: Double(control.minimum)...Double(control.maximum),
                    onEditingChanged: { active in
                        editing = active
                        if !active && Int(draft.rounded()) != control.value { commit(Int(draft.rounded())) }
                    })
                .accessibilityLabel(title).disabled(!enabled || control.writable == 0)
                Text("\(Int(draft.rounded()))\(suffix)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .frame(width: 49, alignment: .trailing)
            } else {
                Spacer()
                Text("Unavailable").font(.caption).foregroundStyle(.secondary)
            }
        }.onChange(of: control.value) { _, value in if !editing { draft = Double(value) } }
         .onChange(of: enabled) { _, available in if available && !editing { draft = Double(control.value) } }
    }
}

// Four annular sectors map the visual compass directly to camera movement.
private enum PositionDialLayout {
    static let size: CGFloat = 100
    static let centerSize: CGFloat = 40
    static let arrowOffset: CGFloat = 35
}
private struct DialSector: Shape {
    let angle: Double
    func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = min(rect.width, rect.height) / 2
        let inner = PositionDialLayout.centerSize / 2
        let start = Angle.degrees(angle - 45)
        let end = Angle.degrees(angle + 45)
        var path = Path()
        path.addArc(center: center, radius: radius, startAngle: start, endAngle: end, clockwise: false)
        path.addLine(to: CGPoint(x: center.x + inner * cos(end.radians), y: center.y + inner * sin(end.radians)))
        path.addArc(center: center, radius: inner, startAngle: end, endAngle: start, clockwise: true)
        path.closeSubpath()
        return path
    }
}
private struct RadialPositionControl: View {
    @ObservedObject var model: CameraModel
    @Environment(\.isEnabled) private var isEnabled
    var body: some View {
        ZStack {
            DialDirection(model: model, icon: "chevron.up", label: "Tilt up", axis: 2, direction: 1, angle: -90)
            DialDirection(model: model, icon: "chevron.right", label: "Pan right", axis: 1, direction: 1, angle: 0)
            DialDirection(model: model, icon: "chevron.down", label: "Tilt down", axis: 2, direction: -1, angle: 90)
            DialDirection(model: model, icon: "chevron.left", label: "Pan left", axis: 1, direction: -1, angle: 180)
            Button { model.center() } label: {
                Group {
                    if NSImage(systemSymbolName: "dot.scope", accessibilityDescription: nil) != nil {
                        Image(systemName: "dot.scope")
                    } else {
                        Image(systemName: "scope").overlay(Circle().frame(width: 3, height: 3))
                    }
                }.font(.system(size: 17, weight: .semibold))
                    .frame(width: PositionDialLayout.centerSize, height: PositionDialLayout.centerSize)
                    .contentShape(Circle())
            }
            .buttonStyle(DialCenterStyle())
            .disabled(model.jogging)
            .help("Center").accessibilityLabel("Center")
        }
        .frame(width: PositionDialLayout.size, height: PositionDialLayout.size)
        .opacity(isEnabled ? 1 : 0.35)
    }
}
private struct DialCenterStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(Circle().fill(configuration.isPressed ? Color.accentColor.opacity(0.7) : Color.primary.opacity(0.045)))
            .overlay(Circle().strokeBorder(Color.primary.opacity(0.18), lineWidth: 1))
    }
}
private struct DialDirection: View {
    @ObservedObject var model: CameraModel
    let icon: String, label: String
    let axis: Int, direction: Int
    let angle: Double
    @GestureState private var pressed = false
    @State private var ownsJog = false
    var body: some View {
        let sector = DialSector(angle: angle)
        sector.fill(pressed ? Color.accentColor.opacity(0.7) : Color.primary.opacity(0.085))
            .overlay(sector.stroke(Color.primary.opacity(0.15), lineWidth: 0.75))
            .overlay {
                Image(systemName: icon).font(.system(size: 15, weight: .semibold))
                    .offset(x: PositionDialLayout.arrowOffset * cos(angle * .pi / 180),
                            y: PositionDialLayout.arrowOffset * sin(angle * .pi / 180))
                    .allowsHitTesting(false)
            }
            .contentShape(sector)
            .gesture(DragGesture(minimumDistance: 0)
                .updating($pressed) { _, value, _ in value = true }
                .onChanged { _ in
                    if !ownsJog && !model.jogging && !model.busy {
                        ownsJog = true; model.startJog(axis, direction)
                    }
                }
                .onEnded { _ in stop() })
            .onChange(of: pressed) { _, active in if !active { stop() } }
            .onDisappear { stop() }
            .help(label)
            .accessibilityLabel(label)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { model.move(axis == 1 ? direction : 0, axis == 2 ? direction : 0) }
    }
    private func stop() { if ownsJog { ownsJog = false; model.endJog() } }
}
private struct ZoomSlider: View {
    @ObservedObject var model: CameraModel
    @State private var draft: Double?
    @State private var editing = false
    private var usable: Bool { model.zoomUsable && model.manualControlsAvailable }
    private var range: ClosedRange<Double> {
        let lower = Double(model.zoomMin)
        return lower...max(lower + 1, Double(model.zoomMax))
    }
    private var shown: Double { model.zoomUsable ? min(max(draft ?? Double(model.zoom), range.lowerBound), range.upperBound) : range.lowerBound }
    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Text("Zoom").foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Text(model.zoomUsable ? "\(Int(shown.rounded()))%" : "100%").monospacedDigit()
            }.font(.caption)
            HStack(spacing: 6) {
                Image(systemName: "minus.magnifyingglass").accessibilityHidden(true)
                Slider(value: Binding(get: { shown }, set: { value in
                    draft = value.rounded()
                    if !editing { commit() }
                }), in: range, onEditingChanged: { active in
                    editing = active
                    if !active { commit() }
                })
                .accessibilityLabel("Zoom")
                .accessibilityValue(model.zoomUsable ? "\(Int(shown.rounded())) percent" : "100 percent, zoom unavailable")
                Image(systemName: "plus.magnifyingglass").accessibilityHidden(true)
            }.font(.system(size: 12, weight: .medium))
                .disabled(!usable).opacity(usable ? 1 : 0.45)
        }.help(model.zoomHelp)
            .onChange(of: model.zoom) { _, _ in if !editing { draft = nil } }
            .onChange(of: model.zoomUsable) { _, available in if !available { draft = nil; editing = false } }
            .onChange(of: model.busy) { _, busy in if !busy && !editing { draft = nil } }
    }
    private func commit() {
        guard let draft else { return }
        guard usable, Int(draft.rounded()) != model.zoom else { self.draft = nil; return }
        model.setZoom(Int(draft.rounded()))
        if !model.busy { self.draft = nil }
    }
}
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var item: NSStatusItem!
    private let popover = NSPopover()
    private let model = CameraModel()
    private var subscriptions = Set<AnyCancellable>()
    private var pollTimer: Timer?
    private var statusTimer: Timer?
    private var trackingIndicatorTimer: Timer?
    private var outsideGlobalMonitor: Any?
    private var outsideLocalMonitor: Any?

    private var appearanceObservation: NSKeyValueObservation?
    private func updateIcon(_ mode: Int, _ connected: Bool, _ mic: Int, _ softwareTracking: Bool) {
        guard let button = item?.button else { return }
        let status = CameraStatusIcon(mode: mode, connected: connected, mic: mic, softwareTracking: softwareTracking)
        let dark = button.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        button.image = status.image(dark: dark)
        let modeLabel = CameraStatusIcon.label(mode: mode, connected: connected, mic: mic, softwareTracking: softwareTracking)
        button.toolTip = "PixyConsole — " + modeLabel
        button.setAccessibilityLabel(button.toolTip)
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            updateIcon(model.mode, model.connected, model.mic, model.softwareTrackingActive)
            appearanceObservation = button.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
                guard let self else { return }
                self.updateIcon(self.model.mode, self.model.connected, self.model.mic, self.model.softwareTrackingActive)
            }
            button.target = self; button.action = #selector(toggle)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        popover.behavior = .transient
        popover.delegate = self
        popover.contentViewController = NSHostingController(rootView: Panel(model:model,close:{[weak self] in self?.popover.performClose(nil)},resize:{[weak self] in self?.resizePopover()}))
        model.$mode.combineLatest(model.$connected, model.$mic, model.$softwareTrackingActive).sink { [weak self] mode, connected, mic, tracking in
            self?.updateIcon(mode, connected, mic, tracking)
        }.store(in: &subscriptions)
        model.refresh()
        let timer = Timer(timeInterval: 3, repeats: true) { [weak self] _ in self?.model.pollState() }
        pollTimer = timer; RunLoop.main.add(timer, forMode: .common)
        let fastStatus = Timer(timeInterval:0.75,repeats:true) { [weak self] _ in self?.model.pollStatus() }
        fastStatus.tolerance=0.07
        statusTimer=fastStatus; RunLoop.main.add(fastStatus,forMode:.common)
        let indicatorTick = Timer(timeInterval:0.20,repeats:true) { [weak self] _ in self?.model.pollTrackingIndicator() }
        indicatorTick.tolerance=0.03
        trackingIndicatorTimer=indicatorTick; RunLoop.main.add(indicatorTick,forMode:.common)
    }
    @objc func quickCameraOff() { model.setCameraPower(false) }
    @objc func quickCameraOn() { model.setCameraPower(true) }
    @objc func quickMicrophone() { model.toggleMic() }
    @objc func quickSoftwareTracking() { model.setSoftwareTracking(!model.softwareTrackingActive) }
    @objc func showAbout() {
        let bundle = Bundle.main
        let version = bundle.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "Unknown"
        let build = bundle.object(forInfoDictionaryKey:"CFBundleVersion") as? String ?? ""
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let attributes: [NSAttributedString.Key:Any] = [
            .font: NSFont.systemFont(ofSize:NSFont.smallSystemFontSize),
            .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph
        ]
        let credits = NSMutableAttributedString(string:"Created by Krisztián Horváth\nMIT License\n",attributes:attributes)
        var link = attributes
        link[.link] = URL(string:"https://github.com/chris-horvath/PixyConsole")!
        credits.append(NSAttributedString(string:"View on GitHub",attributes:link))
        NSApp.activate(ignoringOtherApps:true)
        NSApp.orderFrontStandardAboutPanel(options:[
            .applicationName:"PixyConsole", .applicationIcon:NSApp.applicationIconImage as Any,
            .applicationVersion:version, .version:build, .credits:credits
        ])
    }
    // Read the system's actual registration status every time the menu opens.
    // Nothing is registered unless the owner explicitly selects the menu item.
    @objc func toggleStartAtLogin() {
        let service = SMAppService.mainApp
        do {
            switch service.status {
            case .enabled, .requiresApproval: try service.unregister()
            case .notRegistered, .notFound:
                try service.register()
                if service.status == .requiresApproval { showLoginApproval() }
            @unknown default:
                return
            }
        } catch {
            if service.status == .requiresApproval { showLoginApproval(); return }
            NSApp.activate(ignoringOtherApps:true)
            let alert=NSAlert()
            alert.messageText="Start at login could not be changed"
            alert.informativeText=error.localizedDescription
            alert.alertStyle = .warning
            alert.addButton(withTitle:"OK")
            alert.runModal()
        }
    }
    private func showLoginApproval() {
        NSApp.activate(ignoringOtherApps:true)
        let alert=NSAlert()
        alert.messageText="Login item approval required"
        alert.informativeText="Allow PixyConsole in System Settings → General → Login Items to start it automatically."
        alert.addButton(withTitle:"Open Login Items")
        alert.addButton(withTitle:"Later")
        if alert.runModal() == .alertFirstButtonReturn { SMAppService.openSystemSettingsLoginItems() }
    }
    @objc func openLoginItems() { SMAppService.openSystemSettingsLoginItems() }
    @objc func quitApp() { NSApplication.shared.terminate(nil) }
    private func showContextMenu(_ button: NSStatusBarButton) {
        if popover.isShown { popover.performClose(nil) }
        let menu = NSMenu()
        menu.autoenablesItems = false
        let power = NSMenuItem(title: model.cameraOn ? "Turn camera OFF" : "Turn camera ON",
                               action: model.cameraOn ? #selector(quickCameraOff) : #selector(quickCameraOn),
                               keyEquivalent: "")
        power.target = self
        power.isEnabled = model.cameraPowerAvailable
        menu.addItem(power)
        if model.cameraOn {
            let microphone = NSMenuItem(title: model.mic == 1 ? "Unmute microphone" : "Mute microphone",
                                        action: #selector(quickMicrophone), keyEquivalent: "")
            microphone.target = self
            microphone.isEnabled = model.micControlAvailable
            menu.addItem(microphone)
            let tracking = NSMenuItem(title: model.softwareTrackingActive ? "Stop Software Tracking" : "Start Software Tracking",action:#selector(quickSoftwareTracking),keyEquivalent:"")
            tracking.target = self; tracking.isEnabled = model.softwareTrackingAvailable; menu.addItem(tracking)
        }
        menu.addItem(.separator())
        let loginStatus=SMAppService.mainApp.status
        let login=NSMenuItem(title:"Start at login", action:#selector(toggleStartAtLogin), keyEquivalent:"")
        login.target=self
        login.isEnabled=true
        login.state=loginStatus == .enabled ? .on : loginStatus == .requiresApproval ? .mixed : .off
        menu.addItem(login)
        if loginStatus == .requiresApproval {
            let approval=NSMenuItem(title:"Open Login Items…",action:#selector(openLoginItems),keyEquivalent:"")
            approval.target=self; approval.isEnabled=true; menu.addItem(approval)
        }
        let about=NSMenuItem(title:"About PixyConsole",action:#selector(showAbout),keyEquivalent:"")
        about.target=self; about.isEnabled=true; menu.addItem(about)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit", action: #selector(quitApp), keyEquivalent: "q")
        quit.target = self
        quit.isEnabled = true
        menu.addItem(quit)
        // Let AppKit present and anchor the native status-item menu.
        item.menu = menu
        button.performClick(nil)
        item.menu = nil
    }
    // A transient popover can remain visible when an accessory application
    // is not active. Observe mouse-down events only while the panel is open.
    // No keyboard monitoring, logging, event interception or permission prompt.
    private func startOutsideClickMonitoring() {
        stopOutsideClickMonitoring()
        let mask: NSEvent.EventTypeMask = [.leftMouseDown,.rightMouseDown,.otherMouseDown]
        outsideGlobalMonitor=NSEvent.addGlobalMonitorForEvents(matching:mask) { [weak self] _ in
            self?.dismissIfOutsideClick()
        }
        outsideLocalMonitor=NSEvent.addLocalMonitorForEvents(matching:mask) { [weak self] event in
            guard let self, self.popover.isShown else { return event }
            if let window=event.window,
               window == self.popover.contentViewController?.view.window || window == self.item.button?.window {
                return event
            }
            self.dismissIfOutsideClick()
            return event
        }
    }
    private func dismissIfOutsideClick() {
        guard popover.isShown else { return }
        let point=NSEvent.mouseLocation
        if let frame=popover.contentViewController?.view.window?.frame, frame.contains(point) { return }
        // The status item's normal mouse-up action toggles the popover and
        // presents the context menu. Do not dismiss early and reopen it.
        if let button=item.button, let window=button.window,
           window.convertToScreen(button.convert(button.bounds,to:nil)).contains(point) { return }
        popover.performClose(nil)
    }
    private func stopOutsideClickMonitoring() {
        if let monitor=outsideGlobalMonitor { NSEvent.removeMonitor(monitor); outsideGlobalMonitor=nil }
        if let monitor=outsideLocalMonitor { NSEvent.removeMonitor(monitor); outsideLocalMonitor=nil }
    }
    func popoverWillClose(_ notification: Notification) { stopOutsideClickMonitoring(); model.endJog(); model.cancelDefaultEdit() }
    func applicationWillTerminate(_ notification: Notification) { stopOutsideClickMonitoring(); pollTimer?.invalidate(); statusTimer?.invalidate(); trackingIndicatorTimer?.invalidate(); model.stopForQuit() }
    private func resizePopover() {
        guard let view = popover.contentViewController?.view else { return }
        view.layoutSubtreeIfNeeded()
        let fitting = view.fittingSize
        guard fitting.width > 0, fitting.height > 0 else { return }
        let size = NSSize(width: 340, height: PopoverLayout.constrainedHeight(contentHeight: fitting.height, maximum: model.panelMaxHeight))
        // AppKit otherwise animates a size change and may reevaluate placement across a display boundary.
        guard abs(popover.contentSize.height - size.height) >= 0.5 || abs(popover.contentSize.width - size.width) >= 0.5 else { return }
        let animated = popover.animates
        popover.animates = false
        popover.contentSize = size
        popover.animates = animated
    }
    private func updateAnchorScreen(_ button: NSStatusBarButton) {
        let mouse = NSEvent.mouseLocation
        let clicked = NSScreen.screens.first { $0.frame.contains(mouse) }
        let screen = clicked ?? button.window?.screen ?? NSScreen.main
        model.panelMaxHeight = PopoverLayout.maxHeight(visibleHeight: screen?.visibleFrame.height ?? 736)
    }
    @objc func toggle() {
        if let button = item.button, NSApp.currentEvent?.type == .rightMouseUp { showContextMenu(button); return }
        if popover.isShown { popover.performClose(nil) }
        else if let button = item.button {
            updateAnchorScreen(button)
            model.refresh()
            resizePopover()
            let anchor = NSRect(x: button.bounds.midX - 1, y: button.bounds.minY, width: 2, height: button.bounds.height)
            popover.show(relativeTo: anchor, of: button, preferredEdge: .minY)
            startOutsideClickMonitoring()
        }
    }
}
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
