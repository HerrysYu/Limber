import AVFoundation
import Foundation

protocol SpeechMonitor: AnyObject, Sendable {
    func start(
        sensitivity: Double,
        muted: Bool,
        speech: @escaping @Sendable (Bool) -> Void,
        loudness: @escaping @Sendable (Double) -> Void
    )
    func levels(_ local: Double, _ remote: Double)
    func adjust(sensitivity: Double, muted: Bool)
    func stop()
}

public enum Microphone {
    public static var isAllowed: Bool {
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    public static func ask() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .audio) { continuation.resume(returning: $0) }
            }
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }
}
