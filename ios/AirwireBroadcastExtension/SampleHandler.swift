import ReplayKit
import CoreMedia

final class SampleHandler: RPBroadcastSampleHandler {
    private var session: AirwireSenderSession?
    private let stopNotifier = AirwireDarwinNotifier()

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        let config = AirwireConfig.load()
        do {
            session = try AirwireSenderSession(config: config, sourceName: "System Audio")
            stopNotifier.observe(name: AirwireConstants.broadcastStopNotification) { [weak self] in
                guard let self = self else { return }
                let defaults = AirwireConstants.sharedDefaults
                let requestedAt = defaults.double(forKey: AirwireConstants.stopRequestedAtDefaultsKey)
                let age = Date().timeIntervalSince1970 - requestedAt
                guard requestedAt > 0, age >= 0, age <= 5.0 else {
                    return
                }
                defaults.removeObject(forKey: AirwireConstants.stopRequestedAtDefaultsKey)
                self.session?.stop()
                self.session = nil
                let err = NSError(
                    domain: AirwireConstants.broadcastExtensionBundleID,
                    code: 0,
                    userInfo: [NSLocalizedDescriptionKey: "Airwire broadcast stopped from app."]
                )
                self.finishBroadcastWithError(err)
            }
        } catch {
            AirwireSharedLogger.shared.log(.error, "Broadcast start failed: \(error.localizedDescription)")
            let err = NSError(
                domain: AirwireConstants.broadcastExtensionBundleID,
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Airwire failed to start: \(error.localizedDescription)"]
            )
            finishBroadcastWithError(err)
        }
    }

    override func broadcastPaused() {
        AirwireSharedLogger.shared.log(.info, "System Audio broadcast paused")
    }

    override func broadcastResumed() {
        session?.reloadLiveSettings()
        AirwireSharedLogger.shared.log(.info, "System Audio broadcast resumed")
    }

    override func broadcastFinished() {
        stopNotifier.removeAll()
        session?.stop()
        session = nil
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        switch sampleBufferType {
        case .video:
            // Audio-only sender: drop video frames immediately to keep RAM well under the 50 MB limit.
            return
        case .audioApp:
            session?.processAppAudioSampleBuffer(sampleBuffer)
        case .audioMic:
            session?.processMicAudioSampleBuffer(sampleBuffer)
        @unknown default:
            return
        }
    }
}
