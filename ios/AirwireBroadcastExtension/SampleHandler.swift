import ReplayKit
import CoreMedia

final class SampleHandler: RPBroadcastSampleHandler {
    private var session: AirwireSenderSession?
    private let stopNotifier = AirwireDarwinNotifier()
    private let ipcClient = AirwireExtensionIPCClient()
    private let teardownLock = NSLock()
    private var isTornDown = false

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        // Forward extension logs back to the main app over localhost UDP IPC (critical on
        // TrollStore system apps where App Group containers may not be shared).
        AirwireSharedLogger.shared.onLogEntry = { [weak self] entry in
            self?.ipcClient.sendLog(entry)
        }

        // Prefer live config fetched directly from the Main App over 127.0.0.1 UDP;
        // fall back to App Group JSON file / UserDefaults if the app is suspended.
        let config: AirwireConfig
        if let liveConfig = ipcClient.fetchConfigFromApp(timeoutMs: 350) {
            config = liveConfig
            AirwireSharedLogger.shared.log(.info, "Loaded config via localhost IPC (\(liveConfig.host):\(liveConfig.port))")
        } else {
            config = AirwireConfig.load()
            let containerNote = AirwireSharedContainer.containerURL != nil ? "App Group file" : "local defaults"
            AirwireSharedLogger.shared.log(.info, "Loaded config via \(containerNote) (\(config.host):\(config.port))")
        }

        do {
            let sender = try AirwireSenderSession(
                config: config,
                sourceName: "System Audio",
                onStatsPublished: { [weak self] stats in
                    self?.ipcClient.sendStats(stats)
                }
            )
            self.session = sender

            ipcClient.startListening(
                onConfig: { [weak self] updated in
                    self?.session?.updateLiveConfig(updated)
                },
                onStop: { [weak self] in
                    self?.handleAuthorizedStop()
                }
            )

            stopNotifier.observe(name: AirwireConstants.broadcastStopNotification) { [weak self] in
                guard let self = self else { return }
                let now = Date().timeIntervalSince1970
                let fileRequestedAt = AirwireSharedContainer.readJSON(TimeInterval.self, filename: "stop_request.json") ?? 0
                let defaultsRequestedAt = AirwireConstants.sharedDefaults.double(forKey: AirwireConstants.stopRequestedAtDefaultsKey)
                let requestedAt = max(fileRequestedAt, defaultsRequestedAt)
                let age = now - requestedAt
                guard requestedAt > 0, age >= 0, age <= 5.0 else {
                    return
                }
                AirwireSharedContainer.removeFile("stop_request.json")
                AirwireConstants.sharedDefaults.removeObject(forKey: AirwireConstants.stopRequestedAtDefaultsKey)
                self.handleAuthorizedStop()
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
        // Ask the Main App for a fresh config asynchronously over the active IPC listener
        // (avoids racing with DispatchSourceRead or overwriting live settings with defaults).
        ipcClient.requestConfigRefresh()
        if AirwireSharedContainer.containerURL != nil {
            session?.reloadLiveSettings()
        }
        AirwireSharedLogger.shared.log(.info, "System Audio broadcast resumed")
    }

    override func broadcastFinished() {
        _ = performTeardown()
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

    private func handleAuthorizedStop() {
        guard performTeardown() else { return }
        let err = NSError(
            domain: AirwireConstants.broadcastExtensionBundleID,
            code: 0,
            userInfo: [NSLocalizedDescriptionKey: "Airwire broadcast stopped from app."]
        )
        finishBroadcastWithError(err)
    }

    private func performTeardown() -> Bool {
        teardownLock.lock()
        if isTornDown {
            teardownLock.unlock()
            return false
        }
        isTornDown = true
        let activeSession = session
        session = nil
        teardownLock.unlock()

        stopNotifier.removeAll()
        activeSession?.stop()
        AirwireSharedLogger.shared.onLogEntry = nil
        ipcClient.stop()
        return true
    }
}
