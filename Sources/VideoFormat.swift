import AVFoundation
import CoreMedia
import Foundation

struct VideoResolution: Hashable, Comparable {
    let width: Int32
    let height: Int32
    var label: String { "\(width) × \(height)" }
    static func < (lhs: Self, rhs: Self) -> Bool {
        (Int64(lhs.width) * Int64(lhs.height), lhs.width, lhs.height) <
        (Int64(rhs.width) * Int64(rhs.height), rhs.width, rhs.height)
    }
}

struct VideoFormatOption: Hashable, Comparable {
    let resolution: VideoResolution
    let fps: Int
    // Wired PIXY 4K: EMEET specifies no digital zoom at 4K or 1080p/60.
    // The UVC zoom range can still be advertised in these modes.
    var supportsDigitalZoom: Bool {
        !(resolution.width >= 3840 && resolution.height >= 2160) &&
        !(resolution.width == 1920 && resolution.height == 1080 && fps >= 60)
    }
    static let zoomRestriction = "Digital zoom is unavailable at 4K or 1080p / 60 fps. Choose another supported video format."
    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.resolution == rhs.resolution ? lhs.fps < rhs.fps : lhs.resolution < rhs.resolution
    }
}

struct VideoFormatState {
    var options: [VideoFormatOption] = []
    var current: VideoFormatOption?
    var inUse = false

    func fastestOption(for resolution: VideoResolution) -> VideoFormatOption? {
        options.filter { $0.resolution == resolution }.max { $0.fps < $1.fps }
    }
}

enum VideoFormatControl {
    private struct Candidate {
        let option: VideoFormatOption
        let format: AVCaptureDevice.Format
        let duration: CMTime
    }

    // AVFoundation's USB model ID includes the decimal VID/PID on the
    // tested 4K. Reject unknown identities instead of guessing by name.
    static func matchesUSBModel(_ modelID: String, productID: Int) -> Bool {
        guard productID == 0x00c0 || productID == 0x0118 else { return false }
        return modelID == "UVC Camera VendorID_12943 ProductID_\(productID)"
    }

    static func supportsResolution(_ resolution: VideoResolution, productID: Int) -> Bool {
        guard resolution.width > 0, resolution.height > 0 else { return false }
        switch productID {
        case 0x00c0: return true
        case 0x0118: return resolution.width <= 2560 && resolution.height <= 1440
        default: return false
        }
    }

    // Wireless USB identification is display-only until its exact PID and
    // supported commands are verified. Never match this name for control.
    static func isWirelessDisplayName(_ name: String, modelID: String) -> Bool {
        guard modelID.hasPrefix("UVC Camera VendorID_12943 ProductID_") else { return false }
        let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let names = ["emeet pixy wireless", "emeet pixy 4k wireless", "pixy wireless"]
        return names.contains { normalized == $0 || normalized.hasPrefix($0 + "-") }
    }

    static func wirelessDevicePresent() -> Bool {
        let devices = AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .video, position: .unspecified).devices
            .filter { $0.isConnected && isWirelessDisplayName($0.localizedName, modelID: $0.modelID) }
        return devices.count == 1
    }

    static func device() -> AVCaptureDevice? {
        let productID = Int(pc_selected_pid())
        let devices = AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .video, position: .unspecified).devices
            .filter { $0.isConnected && matchesUSBModel($0.modelID, productID: productID) }
        return devices.count == 1 ? devices.first : nil
    }

    private static func resolution(_ format: AVCaptureDevice.Format) -> VideoResolution {
        let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        return VideoResolution(width: dimensions.width, height: dimensions.height)
    }

    private static func rate(_ duration: CMTime) -> Int? {
        let seconds = CMTimeGetSeconds(duration)
        guard seconds.isFinite, seconds > 0 else { return nil }
        let fps = 1 / seconds
        guard fps.isFinite, fps >= 1, fps <= 240 else { return nil }
        return Int(fps.rounded())
    }

    private static func candidates(_ device: AVCaptureDevice) -> [Candidate] {
        let productID = Int(pc_selected_pid())
        return device.formats.flatMap { format -> [Candidate] in
            guard supportsResolution(resolution(format), productID: productID) else { return [] }
            return format.videoSupportedFrameRateRanges.flatMap { range in
                // The PIXY advertises discrete 30/60 fps rates. Use its actual
                // advertised CMTime durations rather than rounded UI labels.
                [range.minFrameDuration, range.maxFrameDuration].compactMap { duration in
                    guard let fps = rate(duration) else { return nil }
                    return Candidate(option: VideoFormatOption(resolution: resolution(format), fps: fps), format: format, duration: duration)
                }
            }
        }
    }

    private static func state(_ d: AVCaptureDevice) -> VideoFormatState {
        let options = Array(Set(candidates(d).map(\.option))).sorted()
        let current = supportsResolution(resolution(d.activeFormat), productID: Int(pc_selected_pid())) ? rate(d.activeVideoMinFrameDuration).map {
            VideoFormatOption(resolution: resolution(d.activeFormat), fps: $0)
        } : nil
        return VideoFormatState(options: options, current: current, inUse: d.isInUseByAnotherApplication)
    }

    static func read() -> VideoFormatState {
        guard let d = device() else { return VideoFormatState() }
        return state(d)
    }

    static func apply(_ option: VideoFormatOption) -> (VideoFormatState, String?) {
        guard let d = device() else { return (VideoFormatState(), "Video format unavailable") }
        guard !d.isInUseByAnotherApplication else { return (state(d), "Close the app using the camera before changing its video format") }
        let matching = candidates(d).filter { $0.option == option }
        let subtype = CMFormatDescriptionGetMediaSubType(d.activeFormat.formatDescription)
        guard let target = matching.first(where: { $0.format == d.activeFormat })
            ?? matching.first(where: { CMFormatDescriptionGetMediaSubType($0.format.formatDescription) == subtype })
            ?? matching.first else { return (state(d), "Unsupported video format") }
        do {
            try d.lockForConfiguration()
            // No capture session or camera permission is needed for this device setting.
            guard !d.isInUseByAnotherApplication else {
                d.unlockForConfiguration()
                return (state(d), "Camera is in use")
            }
            d.activeFormat = target.format
            d.activeVideoMinFrameDuration = target.duration
            d.activeVideoMaxFrameDuration = target.duration
            d.unlockForConfiguration()
            let actual = state(d)
            return (actual, actual.current == option ? nil : "Camera reported a different video format")
        } catch {
            return (state(d), "Video format change failed")
        }
    }
}
