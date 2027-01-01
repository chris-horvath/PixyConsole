import Foundation
import CoreGraphics
import CoreVideo
import ImageIO
import Vision

// Raw, unmirrored, local face geometry only. No images or audio are persisted.
struct TrackingFace: Codable {
    let rect: CGRect
    let confidence: Float
}
struct TrackingFaceFrame: Codable {
    let token: UUID
    let time: Double
    let aspect: Double
    let inferenceMS: Double
    let succeeded: Bool
    let faces: [TrackingFace]
    func isFresh(token expected: UUID, now: Double) -> Bool {
        token == expected && time.isFinite && now >= time && now-time < 0.30 &&
        aspect.isFinite && aspect > 0 && inferenceMS.isFinite
    }
}
final class TrackingFaceDetector {
    private let request = VNDetectFaceRectanglesRequest()
    func detect(_ image: CVPixelBuffer, token: UUID) -> TrackingFaceFrame {
        let start = ProcessInfo.processInfo.systemUptime
        let handler = VNImageRequestHandler(cvPixelBuffer: image, orientation: .up, options: [:])
        var faces: [TrackingFace] = []
        var succeeded = false
        do {
            try handler.perform([request])
            faces = (request.results ?? []).map { TrackingFace(rect: $0.boundingBox, confidence: $0.confidence) }
            succeeded = true
        } catch { }
        let completed = ProcessInfo.processInfo.systemUptime
        return TrackingFaceFrame(token: token, time: completed,
            aspect: Double(CVPixelBufferGetWidth(image))/Double(max(1,CVPixelBufferGetHeight(image))),
            inferenceMS: (completed-start)*1000, succeeded: succeeded, faces: faces)
    }
}
