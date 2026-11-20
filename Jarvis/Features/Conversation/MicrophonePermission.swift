import AVFoundation

enum AVAudioApplicationBridge {
    static func requestRecordPermission(_ completion: @escaping @Sendable (Bool) -> Void) {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: completion(true)
        case .denied: completion(false)
        default: AVAudioApplication.requestRecordPermission(completionHandler: completion)
        }
    }
}
