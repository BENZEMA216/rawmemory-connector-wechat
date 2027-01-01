import CoreGraphics
import Foundation
@testable import WeChatConnectorHelper

// Exercise the production routing and acknowledgement steps on synthetic inputs only.
extension NativeWeChatOCRSensor {
    /// Parse macOS WeChat Moments (`朋友圈`) feed into structured post blocks (strictly `local_only` by default).
    func buildMomentEvents(
        observations: [ObsItem],
        policy: ChatAmbientPolicy
    ) -> (String, [[String: Any]])? {
        switch prepareMomentEvents(observations: observations, policy: policy) {
        case .produced(let label, let events, let commit):
            stateLock.withLock { commit() }
            return (label, events)
        case .alreadyCaptured, .noCandidates, .noBody, .noHeader, .held:
            return nil
        }
    }

    /// Parse WeChat Built-In Browser (`WeChatAppEx`) Official Account / web articles with incremental scroll stitching.
    func buildArticleEvents(
        observations: [ObsItem],
        windowTitle: String,
        policy: ChatAmbientPolicy,
        window: UInt32 = 0
    ) -> (String, [[String: Any]])? {
        switch prepareArticleEvents(observations: observations, windowTitle: windowTitle, paneLeft: 0.01, policy: policy, window: window) {
        case .produced(let label, let events, let commit):
            stateLock.withLock { commit() }
            return (label, events)
        case .alreadyCaptured, .noCandidates, .noBody, .noHeader, .held:
            return nil
        }
    }

    func buildSurfaceSnapshotEvents(
        observations: [ObsItem],
        surface: CapturedWindowSurface,
        windowTitle: String,
        paneLeft: Double,
        policy: ChatAmbientPolicy,
        window: UInt32 = 0
    ) -> (String, [[String: Any]])? {
        let outcome: SurfaceCaptureOutcome
        if surface == .favorites {
            outcome = prepareFavoriteEvents(
                observations: observations,
                windowTitle: windowTitle,
                paneLeft: paneLeft,
                policy: policy,
                window: window
            )
        } else {
            outcome = prepareGenericSurfaceEvents(
                observations: observations,
                surface: surface,
                windowTitle: windowTitle,
                paneLeft: paneLeft,
                policy: policy
            )
        }
        switch outcome {
        case .produced(let label, let events, let commit):
            stateLock.withLock { commit() }
            return (label, events)
        case .alreadyCaptured, .noCandidates, .noBody, .noHeader, .held:
            return nil
        }
    }

    func processCapturedImage(
        _ image: CGImage,
        bundleIdentifier: String,
        windowTitle rawTitle: String,
        windowWidth: Double,
        window: UInt32,
        policy: ChatAmbientPolicy,
        force: Bool = false
    ) throws -> SurfaceCaptureOutcome {
        let surface = classifyWindowSurface(bundleIdentifier: bundleIdentifier, title: rawTitle)
        return try evaluateFrame(image, surface: surface, title: rawTitle, width: windowWidth, window: window,
                                 policy: policy, force: force).1
    }

    func runSyntheticCapturePass(
        image: CGImage,
        bundleIdentifier: String,
        windowTitle rawTitle: String,
        windowWidth: Double,
        window: UInt32,
        policy: ChatAmbientPolicy,
        force: Bool = false
    ) async throws -> Int? {
        let generation = stateLock.withLock { epoch }
        let stillPermitted = { [self] in !isPaused() && stateLock.withLock { epoch == generation } }
        var accepted = false
        defer { if !accepted { interrupt(onlyIfCurrent: generation) } }
        guard stillPermitted() else { return nil }
        let surface = classifyWindowSurface(bundleIdentifier: bundleIdentifier, title: rawTitle)
        let evaluation = try evaluateFrame(image, surface: surface, title: rawTitle, width: windowWidth,
                                           window: window, policy: policy, force: force)
        let result = await acknowledge(evaluation, window: window, generation: generation, permitted: stillPermitted)
        accepted = result != nil
        return result
    }
}
