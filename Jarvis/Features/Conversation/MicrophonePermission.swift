import AVFoundation

enum AVAudioApplicationBridge {
    static var isGranted: Bool { AVAudioApplication.shared.recordPermission == .granted }

    static func requestRecordPermission(_ completion: @escaping @Sendable (Bool) -> Void) {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: completion(true)
        case .denied: completion(false)
        default: AVAudioApplication.requestRecordPermission(completionHandler: completion)
        }
    }
}
