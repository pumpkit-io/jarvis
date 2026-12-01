import AVFoundation
import Foundation
import Testing
@testable import JarvisClient

/// Records session calls and the audio objects starting and stopping between them, in the order they happen, from any thread.
private final class SessionLog: @unchecked Sendable {
    enum Entry: Equatable {
        case activate(AudioSessionSetup), deactivate, microphoneStarted, microphoneStopped, speechStopped
        case defaultMode, engineStarted(voiceProcessing: Bool), engineStopped
    }
    private let lock = NSLock()
    private var recorded: [Entry] = []
    private var main: [Entry] = []
    private var activeTwice = false
    var entries: [Entry] { lock.withLock { recorded } }
    /// The Talk calls that ran on the main thread, where they would freeze the orb.
    var onMainThread: [Entry] { lock.withLock { main } }
    /// iOS ducks only on activation, so applying a setup to an already active session would leave the duck undefined.
    var activatedWhileActive: Bool { lock.withLock { activeTwice } }
    func append(_ entry: Entry) {
        let onMain = Thread.isMainThread
        lock.withLock {
            recorded.append(entry)
            if onMain { main.append(entry) }
        }
    }
    func flagActivatedWhileActive() { lock.withLock { activeTwice = true } }
}

private final class LoggingDriver: AudioSessionDriver, @unchecked Sendable {
    let log: SessionLog
    private let lock = NSLock()
    private var active = false
    /// When set, the next deactivation waits for it, standing in for the hardware being slow.
    var gate: DispatchSemaphore?
    /// Where iOS routes the session in mode `default`.
    var connected = AudioOutput.builtInSpeaker
    /// Setups iOS refuses to activate, as it might in the background.
    var refused: [AudioSessionSetup] = []
    /// iOS refuses to deactivate while other audio of the app still runs.
    var busy = false
    /// Set by an engine with voice processing on; its route has no A2DP output, so it always plays from the speaker.
    var voiceChat = false
    init(log: SessionLog) { self.log = log }
    func outputs() -> [AudioOutput] { lock.withLock { [voiceChat ? .builtInSpeaker : connected] } }
    func restoreDefaultMode() {
        lock.withLock { voiceChat = false }
        log.append(.defaultMode)
    }
    func describe() -> String { "" }
    func activate(_ setup: AudioSessionSetup) throws {
        if lock.withLock({ refused.contains(setup) }) { throw HubProtocolError.invalidFrame }
        if lock.withLock({ defer { active = true }; return active }) { log.flagActivatedWhileActive() }
        log.append(.activate(setup))
    }
    func deactivate() -> Bool {
        if let gate = lock.withLock({ defer { gate = nil }; return gate }) { gate.wait() }
        if lock.withLock({ busy }) { return false }
        lock.withLock { active = false }
        log.append(.deactivate)
        return true
    }
}

private final class LoggingCapture: TalkCaptureSource, @unchecked Sendable {
    let log: SessionLog
    init(log: SessionLog) { self.log = log }
    func start(buffer: TalkPCMBuffer, limitReached: @escaping @MainActor @Sendable () -> Void) throws { log.append(.microphoneStarted) }
    func stop() { log.append(.microphoneStopped) }
}

@MainActor private final class LoggingSpeech: SpeechOutput {
    let log: SessionLog
    var finished: [@MainActor @Sendable () -> Void] = []
    var level: Double { 0 }
    init(log: SessionLog) { self.log = log }
    func play(_ pcm: Data, finished: @escaping @MainActor @Sendable () -> Void) throws { self.finished.append(finished) }
    func stop() { log.append(.speechStopped) }
}

@MainActor private func playReply(_ player: SpeechPlayer, _ speech: LoggingSpeech, id: String) {
    player.begin(speechID: id, replyID: nil)
    player.append(speechID: id, replyID: nil, index: 0, text: "Done.", pcm: Data([1, 0]))
    player.end(speechID: id, replyID: nil, lastIndex: 0)
    speech.finished.last?()
}

/// A Talk's session calls and microphone run on the audio queue, so a press, a release and a cancel never wait for the audio hardware on the main thread.
@MainActor private func talk(_ recorder: NativeTalkRecorder, _ audio: NativeTalkAudioSession) throws {
    try recorder.start(limitReached: {}, failed: {})
    audio.drain()
    _ = recorder.stop()
    audio.drain()
}

@MainActor @Test func aTalkDucksOnActivationAndUnducksByDeactivatingAfterTheMicrophoneStopsAllOffTheMainThread() throws {
    let log = SessionLog(), audio = NativeTalkAudioSession(driver: LoggingDriver(log: log))
    let recorder = NativeTalkRecorder(session: audio, source: LoggingCapture(log: log))
    try recorder.start(limitReached: {}, failed: {})
    audio.drain()
    #expect(log.entries == [.activate(.recording), .microphoneStarted])
    _ = recorder.stop()
    audio.drain()
    #expect(log.entries == [.activate(.recording), .microphoneStarted, .microphoneStopped, .deactivate])
    #expect(log.onMainThread.isEmpty)
}

@MainActor @Test func aCancelledTalkStopsTheMicrophoneBeforeDeactivatingAllOffTheMainThread() async throws {
    let log = SessionLog(), audio = NativeTalkAudioSession(driver: LoggingDriver(log: log))
    let talk = TalkController(recorder: NativeTalkRecorder(session: audio, source: LoggingCapture(log: log)), permission: { true })
    talk.configure(begin: { _ in true }, cancel: { _ in }, deliver: { _, _, _ in })
    await talk.press()
    audio.drain()
    #expect(log.entries == [.activate(.recording), .microphoneStarted])
    await talk.discard()
    audio.drain()
    #expect(talk.state == .cancelled)
    #expect(log.entries == [.activate(.recording), .microphoneStarted, .microphoneStopped, .deactivate])
    #expect(log.onMainThread.isEmpty)
    #expect(!log.activatedWhileActive)
}

@MainActor @Test func aPressAndAReleaseReturnWhileTheAudioHardwareIsStillBusy() throws {
    let log = SessionLog(), driver = LoggingDriver(log: log), audio = NativeTalkAudioSession(driver: driver)
    let recorder = NativeTalkRecorder(session: audio, source: LoggingCapture(log: log))
    try talk(recorder, audio)
    let hardware = DispatchSemaphore(value: 0)
    driver.gate = hardware
    try recorder.start(limitReached: {}, failed: {})
    audio.drain()
    _ = recorder.stop()
    // The deactivation is still waiting for the hardware, and the main actor has already moved on.
    try recorder.start(limitReached: {}, failed: {})
    #expect(log.entries.filter { $0 == .deactivate }.count == 1)
    hardware.signal()
    audio.drain()
    #expect(log.entries.suffix(4) == [.microphoneStopped, .deactivate, .activate(.recording), .microphoneStarted])
    #expect(!log.activatedWhileActive)
}

@MainActor @Test func aTalkReleasedBeforeTheAudioQueueReachesItNeverTurnsTheMicrophoneOn() throws {
    let log = SessionLog(), speech = LoggingSpeech(log: log), driver = LoggingDriver(log: log)
    let audio = NativeTalkAudioSession(driver: driver)
    let recorder = NativeTalkRecorder(session: audio, source: LoggingCapture(log: log))
    let player = SpeechPlayer(session: audio, output: speech)
    let hardware = DispatchSemaphore(value: 0)
    driver.gate = hardware
    // The reply's deactivation holds the queue while a quick tap starts and ends.
    playReply(player, speech, id: "s")
    try recorder.start(limitReached: {}, failed: {})
    #expect(recorder.stop().isEmpty)
    hardware.signal()
    audio.drain()
    #expect(log.entries == [.activate(.playback), .speechStopped, .deactivate])
}

@MainActor @Test func aMicrophoneThatFailsOnTheQueueDeactivatesAndFreesTheSessionForTheNextTalk() async throws {
    final class FailingCapture: TalkCaptureSource, @unchecked Sendable {
        let log: SessionLog
        var fail = true
        init(log: SessionLog) { self.log = log }
        func start(buffer: TalkPCMBuffer, limitReached: @escaping @MainActor @Sendable () -> Void) throws {
            if fail { fail = false; throw HubProtocolError.invalidFrame }
            log.append(.microphoneStarted)
        }
        func stop() { log.append(.microphoneStopped) }
    }
    let log = SessionLog(), audio = NativeTalkAudioSession(driver: LoggingDriver(log: log))
    let recorder = NativeTalkRecorder(session: audio, source: FailingCapture(log: log))
    var failures = 0
    try recorder.start(limitReached: {}, failed: { failures += 1 })
    audio.drain()
    try await eventuallySession { failures == 1 }
    #expect(log.entries == [.activate(.recording), .microphoneStopped, .deactivate])
    #expect(recorder.stop().isEmpty)
    try talk(recorder, audio)
    #expect(log.entries.suffix(4) == [.activate(.recording), .microphoneStarted, .microphoneStopped, .deactivate])
}

@MainActor @Test func aReplyDucksOnActivationAndUnducksByDeactivatingAfterSpeechStops() {
    let log = SessionLog(), speech = LoggingSpeech(log: log), audio = NativeTalkAudioSession(driver: LoggingDriver(log: log))
    let player = SpeechPlayer(session: audio, output: speech)
    playReply(player, speech, id: "s")
    audio.drain()
    #expect(log.entries == [.activate(.playback), .speechStopped, .deactivate])
}

@MainActor @Test func everyTalkAndReplyGetsItsOwnActivationAndNeverReconfiguresAnActiveSession() throws {
    let log = SessionLog(), speech = LoggingSpeech(log: log)
    let audio = NativeTalkAudioSession(driver: LoggingDriver(log: log))
    let recorder = NativeTalkRecorder(session: audio, source: LoggingCapture(log: log))
    let player = SpeechPlayer(session: audio, output: speech)
    for round in 0..<2 {
        try recorder.start(limitReached: {}, failed: {})
        audio.drain()
        // No drain before the reply: its activation waits on the queue for the Talk's deactivation.
        _ = recorder.stop()
        playReply(player, speech, id: "s\(round)")
    }
    audio.drain()
    let deactivations = log.entries.filter { $0 == .deactivate }.count
    let activations = log.entries.filter { if case .activate = $0 { true } else { false } }.count
    #expect(activations == 4 && deactivations == 4)
    #expect(log.entries.last == .deactivate)
    #expect(!log.activatedWhileActive)
}

@MainActor @Test func liveModeHoldsOneActivationForItsRepliesAndDeactivatesWhenItEnds() throws {
    let log = SessionLog(), audio = NativeTalkAudioSession(driver: LoggingDriver(log: log))
    try audio.activateLive(ducked: true)
    try audio.activatePlayback()
    audio.releasePlayback()
    try audio.activatePlayback()
    audio.drain()
    #expect(log.entries == [.activate(.recording)])
    // A reply still playing on Live mode's engine keeps the session until it stops.
    audio.releaseLive()
    audio.drain()
    #expect(log.entries == [.activate(.recording)])
    audio.releasePlayback()
    audio.drain()
    #expect(log.entries == [.activate(.recording), .deactivate])
    try audio.activateLive(ducked: true)
    audio.releaseLive()
    audio.drain()
    #expect(log.entries == [.activate(.recording), .deactivate, .activate(.recording), .deactivate])
    #expect(!log.activatedWhileActive)
}

@MainActor @Test func aTalkDuringLiveModeUsesItsSessionWithoutActivatingOrDeactivating() throws {
    let log = SessionLog(), audio = NativeTalkAudioSession(driver: LoggingDriver(log: log))
    let recorder = NativeTalkRecorder(session: audio, source: LoggingCapture(log: log))
    try audio.activateLive(ducked: true)
    try talk(recorder, audio)
    #expect(log.entries == [.activate(.recording), .microphoneStarted, .microphoneStopped])
    audio.releaseLive()
    audio.drain()
    #expect(log.entries.last == .deactivate)
}

@MainActor @Test func aFailedActivationLeavesNothingToDeactivateAndTheNextReplyActivatesAgain() throws {
    final class FailingOnce: AudioSessionDriver, @unchecked Sendable {
        var calls: [String] = []
        var fail = true
        func activate(_ setup: AudioSessionSetup) throws {
            calls.append("activate")
            if fail { fail = false; throw HubProtocolError.invalidFrame }
        }
        func deactivate() -> Bool { calls.append("deactivate"); return true }
        func outputs() -> [AudioOutput] { [] }
        func restoreDefaultMode() {}
        func describe() -> String { "" }
    }
    let driver = FailingOnce(), audio = NativeTalkAudioSession(driver: driver)
    #expect(throws: HubProtocolError.invalidFrame) { try audio.activatePlayback() }
    audio.releasePlayback()
    try audio.activatePlayback()
    audio.releasePlayback()
    audio.drain()
    #expect(driver.calls == ["activate", "activate", "deactivate"])
}

@MainActor @Test func foregroundTouchesNoSessionAndBackgroundEndsATalkWithADeactivation() async throws {
    let log = SessionLog(), socket = FakeSocket(), store = MemoryPairingStore()
    store.record = try testPairingCredentials()
    let audio = NativeTalkAudioSession(driver: LoggingDriver(log: log))
    let talk = TalkController(recorder: NativeTalkRecorder(session: audio, source: LoggingCapture(log: log)), permission: { true })
    let session = AppSession(store: store, makeClient: { _ in HubClient(transport: HubTransport(connect: { _ in socket })) },
                             makePaths: { nil }, talk: talk,
                             playback: SpeechPlayer(session: audio, output: LoggingSpeech(log: log)))
    await session.launch(); await socket.ready()
    try await eventuallySession { session.connection.canSend }
    await session.setForeground(true)
    audio.drain()
    #expect(log.entries.isEmpty)
    await talk.press()
    #expect(talk.state == .recording)
    audio.drain()
    #expect(log.entries == [.activate(.recording), .microphoneStarted])
    await session.setForeground(false)
    audio.drain()
    #expect(log.entries == [.activate(.recording), .microphoneStarted, .microphoneStopped, .deactivate])
    await session.setForeground(true)
    audio.drain()
    #expect(log.entries.count == 4)
    #expect(log.onMainThread.isEmpty)
    await session.unpair()
}

@MainActor private final class LoggingLiveSpeech: LiveSpeechOutput {
    let log: SessionLog
    var playing = false
    var whenStopped: (() -> Void)?
    var level: Double { 0 }
    init(log: SessionLog) { self.log = log }
    func play(_ pcm: Data, finished: @escaping @MainActor @Sendable () -> Void) throws { playing = true }
    func stop() {
        playing = false; log.append(.speechStopped)
        let stopped = whenStopped; whenStopped = nil
        stopped?()
    }
}

@MainActor private final class LoggingEngine: LiveAudioEngine {
    let log: SessionLog
    let voiceProcessing: Bool
    let speech: any LiveSpeechOutput
    var isRunning = false
    var configurationChanged: (@MainActor @Sendable () -> Void)?
    init(log: SessionLog, voiceProcessing: Bool) {
        self.log = log; self.voiceProcessing = voiceProcessing; speech = LoggingLiveSpeech(log: log)
    }
    func capture(_ tap: @escaping AVAudioNodeTapBlock) throws {
        guard !isRunning else { return }
        isRunning = true; log.append(.engineStarted(voiceProcessing: voiceProcessing))
    }
    func removeTap() {}
    func stop() { isRunning = false; log.append(.engineStopped) }
    func observeConfigurationChanges(_ changed: @escaping @MainActor @Sendable () -> Void) { configurationChanged = changed }
}

/// A Live mode capture whose engines log into `log`; one with voice processing puts the fake session in `voiceChat`, as iOS does.
@MainActor private func liveCapture(_ log: SessionLog, _ driver: LoggingDriver,
                                     on audio: NativeTalkAudioSession? = nil) -> NativeLiveCaptureSource {
    NativeLiveCaptureSource(session: audio ?? NativeTalkAudioSession(driver: driver)) { voiceProcessing in
        if voiceProcessing { driver.voiceChat = true }
        return LoggingEngine(log: log, voiceProcessing: voiceProcessing)
    }
}

@MainActor @Test func liveModeOnAirPodsCapturesWithoutVoiceProcessingAndOnTheSpeakerWithIt() throws {
    let log = SessionLog(), driver = LoggingDriver(log: log), capture = liveCapture(log, driver)
    driver.connected = .external
    try capture.start { _ in }
    #expect(log.entries == [.activate(.awaitingWakeWord), .defaultMode, .engineStarted(voiceProcessing: false)])
    capture.stop()
    driver.connected = .builtInSpeaker
    try capture.start { _ in }
    #expect(log.entries.suffix(4) == [.deactivate, .activate(.awaitingWakeWord), .defaultMode, .engineStarted(voiceProcessing: true)])
}

@MainActor @Test func airPodsConnectedDuringLiveModeOnTheSpeakerTakeOverWithVoiceProcessingOff() throws {
    let log = SessionLog(), driver = LoggingDriver(log: log), capture = liveCapture(log, driver)
    try capture.start { _ in }
    let speaker = try #require(capture.speechOutput as? LoggingLiveSpeech)
    driver.connected = .external
    // The voice-processing route still shows the speaker, so only a new device can tell AirPods arrived.
    capture.routeChanged(newDevice: false)
    #expect(log.entries.last == .engineStarted(voiceProcessing: true))
    capture.routeChanged(newDevice: true)
    #expect(log.entries.suffix(3) == [.engineStopped, .defaultMode, .engineStarted(voiceProcessing: false)])
    #expect(capture.speechOutput !== speaker)
    #expect(!log.entries.contains(.deactivate))
}

@MainActor @Test func airPodsRemovedDuringLiveModeTurnVoiceProcessingBackOnForTheSpeaker() throws {
    let log = SessionLog(), driver = LoggingDriver(log: log), capture = liveCapture(log, driver)
    driver.connected = .external
    try capture.start { _ in }
    capture.routeChanged(newDevice: false)
    #expect(log.entries.last == .engineStarted(voiceProcessing: false))
    driver.connected = .builtInSpeaker
    capture.routeChanged(newDevice: false)
    #expect(log.entries.suffix(3) == [.engineStopped, .defaultMode, .engineStarted(voiceProcessing: true)])
}

@MainActor @Test func aRouteChangeDuringAReplyRebuildsOnlyOnceTheReplyStops() throws {
    let log = SessionLog(), driver = LoggingDriver(log: log), capture = liveCapture(log, driver)
    try capture.start { _ in }
    let reply = try #require(capture.speechOutput)
    try reply.play(Data([1, 0])) {}
    driver.connected = .external
    capture.routeChanged(newDevice: true)
    #expect(log.entries.last == .engineStarted(voiceProcessing: true))
    reply.stop()
    #expect(log.entries.suffix(4) == [.speechStopped, .engineStopped, .defaultMode, .engineStarted(voiceProcessing: false)])
}

@MainActor @Test func liveModeTurnedOffWhileARebuildWaitsForTheReplyEndsAfterItWithoutRebuilding() throws {
    let log = SessionLog(), driver = LoggingDriver(log: log), audio = NativeTalkAudioSession(driver: driver)
    let capture = liveCapture(log, driver, on: audio)
    try capture.start { _ in }
    let reply = try #require(capture.speechOutput)
    try reply.play(Data([1, 0])) {}
    driver.connected = .external
    capture.routeChanged(newDevice: true)
    capture.stop()
    #expect(log.entries.last == .engineStarted(voiceProcessing: true))
    reply.stop()
    audio.drain()
    #expect(log.entries.suffix(3) == [.speechStopped, .engineStopped, .deactivate])
    #expect(!log.entries.contains(.engineStarted(voiceProcessing: false)))
}

@MainActor @Test func airPodsConnectedWhileCaptureIsStoppedMidReplyRebuildWhenItResumesAndTheReplyStops() throws {
    let log = SessionLog(), driver = LoggingDriver(log: log), capture = liveCapture(log, driver)
    try capture.start { _ in }
    let reply = try #require(capture.speechOutput)
    try reply.play(Data([1, 0])) {}
    capture.stop()
    driver.connected = .external
    capture.routeChanged(newDevice: true)
    try capture.start { _ in }
    #expect(log.entries.last == .engineStarted(voiceProcessing: true))
    reply.stop()
    #expect(log.entries.suffix(4) == [.speechStopped, .engineStopped, .defaultMode, .engineStarted(voiceProcessing: false)])
    #expect(!log.entries.contains(.deactivate))
}

@MainActor @Test func aConfigurationChangeRestartsTheSameEngine() throws {
    let log = SessionLog(), driver = LoggingDriver(log: log)
    var engines: [LoggingEngine] = []
    let capture = NativeLiveCaptureSource(session: NativeTalkAudioSession(driver: driver)) { voiceProcessing in
        let engine = LoggingEngine(log: log, voiceProcessing: voiceProcessing)
        engines.append(engine)
        return engine
    }
    try capture.start { _ in }
    let engine = try #require(engines.first)
    engine.isRunning = false
    engine.configurationChanged?()
    #expect(engines.count == 1)
    #expect(log.entries.suffix(2) == [.engineStarted(voiceProcessing: true), .engineStarted(voiceProcessing: true)])
}

@MainActor @Test func liveModeWaitsWithMusicAtFullVolumeAndDucksOnlyBySwitchingItsSession() throws {
    let log = SessionLog(), driver = LoggingDriver(log: log), capture = liveCapture(log, driver)
    try capture.start { _ in }
    #expect(log.entries == [.activate(.awaitingWakeWord), .defaultMode, .engineStarted(voiceProcessing: true)])
    capture.duck(true)
    #expect(log.entries.suffix(5) == [.engineStopped, .deactivate, .activate(.recording), .defaultMode, .engineStarted(voiceProcessing: true)])
    let switched = log.entries.count
    capture.duck(true)
    #expect(log.entries.count == switched)
    capture.duck(false)
    #expect(log.entries.suffix(5) == [.engineStopped, .deactivate, .activate(.awaitingWakeWord), .defaultMode, .engineStarted(voiceProcessing: true)])
    #expect(!log.activatedWhileActive)
}

@MainActor @Test(arguments: [AudioOutput.external, .builtInSpeaker])
func aSwitchReadsTheRouteAgainSoAirPodsStayOffVoiceProcessing(connected: AudioOutput) throws {
    let log = SessionLog(), driver = LoggingDriver(log: log), capture = liveCapture(log, driver)
    driver.connected = connected
    try capture.start { _ in }
    capture.duck(true)
    capture.duck(false)
    let speaker = connected == .builtInSpeaker
    #expect(log.entries.filter { if case .engineStarted = $0 { true } else { false } }
        == Array(repeating: .engineStarted(voiceProcessing: speaker), count: 3))
    // AirPods connecting during an exchange on the speaker are found by the switch's route check.
    driver.connected = .external
    capture.duck(true)
    #expect(log.entries.last == .engineStarted(voiceProcessing: false))
}

@MainActor @Test func aSwitchWaitsForSpeechToStopAndAppliesOnlyTheLatestDuck() throws {
    let log = SessionLog(), driver = LoggingDriver(log: log), capture = liveCapture(log, driver)
    try capture.start { _ in }
    capture.duck(true)
    let chime = try #require(capture.speechOutput)
    try chime.play(Data([1, 0])) {}
    let before = log.entries.count
    capture.duck(false); capture.duck(true); capture.duck(false)
    #expect(log.entries.count == before)
    chime.stop()
    #expect(log.entries.suffix(6) == [.speechStopped, .engineStopped, .deactivate, .activate(.awaitingWakeWord), .defaultMode,
                                      .engineStarted(voiceProcessing: true)])
    let reply = try #require(capture.speechOutput)
    try reply.play(Data([1, 0])) {}
    capture.duck(true); capture.duck(false)
    reply.stop()
    #expect(log.entries.last == .speechStopped)
}

@MainActor @Test func aDuckAskedWhileCaptureIsStoppedAppliesAtTheNextStartWithoutASwitch() throws {
    let log = SessionLog(), driver = LoggingDriver(log: log), audio = NativeTalkAudioSession(driver: driver)
    let capture = liveCapture(log, driver, on: audio)
    capture.duck(true)
    #expect(log.entries.isEmpty)
    try capture.start { _ in }
    capture.stop()
    capture.duck(false)
    audio.drain()
    try capture.start { _ in }
    #expect(log.entries == [.activate(.recording), .defaultMode, .engineStarted(voiceProcessing: true), .engineStopped, .deactivate,
                            .activate(.awaitingWakeWord), .defaultMode, .engineStarted(voiceProcessing: true)])
}

@MainActor @Test func whenIOSRefusesTheSwitchTheSessionKeepsItsDuckAndCaptureGoesOn() throws {
    let log = SessionLog(), driver = LoggingDriver(log: log), capture = liveCapture(log, driver)
    var failures = 0
    capture.onFailure = { failures += 1 }
    try capture.start { _ in }
    driver.refused = [.recording]
    capture.duck(true)
    #expect(log.entries.suffix(5) == [.engineStopped, .deactivate, .activate(.awaitingWakeWord), .defaultMode, .engineStarted(voiceProcessing: true)])
    #expect(failures == 0 && capture.speechOutput != nil)
    // The rest of the exchange keeps the refused duck instead of restarting the microphone at every voice state.
    let refused = log.entries.count
    capture.duck(true); capture.duck(true)
    #expect(log.entries.count == refused)
    // The next exchange tries again.
    driver.refused = []
    capture.duck(false); capture.duck(true)
    #expect(log.entries.suffix(5) == [.engineStopped, .deactivate, .activate(.recording), .defaultMode, .engineStarted(voiceProcessing: true)])
}

@MainActor @Test func whenIOSRefusesBothSetupsLiveModeFailsVisiblyInsteadOfGoingDeaf() async throws {
    let log = SessionLog(), driver = LoggingDriver(log: log), audio = NativeTalkAudioSession(driver: driver)
    let capture = liveCapture(log, driver, on: audio)
    var failures = 0
    capture.onFailure = { failures += 1 }
    try capture.start { _ in }
    driver.refused = [.recording, .awaitingWakeWord]
    capture.duck(true)
    audio.drain()
    #expect(capture.speechOutput == nil)
    #expect(log.entries.suffix(2) == [.engineStopped, .deactivate])
    try await eventuallySession { failures == 1 }
}

@MainActor @Test func aSwitchFailingAsSpeechStartsLetsThePlayCallReturnBeforeLiveModeTurnsOff() async throws {
    let log = SessionLog(), driver = LoggingDriver(log: log), capture = liveCapture(log, driver)
    let standard = LoggingSpeech(log: log), route = LiveSpeechRoute(standard: standard, capture: capture)
    var failures = 0
    capture.onFailure = { failures += 1 }
    try capture.start { _ in }
    driver.refused = [.recording, .awaitingWakeWord]
    try route.play(Data([1, 0])) {}
    // The failure runs `SpeechPlayer.stop` in the app, which must not land in the middle of `SpeechPlayer.append`.
    #expect(failures == 0 && standard.finished.count == 1)
    try await eventuallySession { failures == 1 }
}

@MainActor @Test func speechOnTheLiveEngineDucksMusicWhileTheHubIsIdleAndReturnsAfterIt() throws {
    // A reply to a Talk plays while the Hub stays idle for this iPhone.
    let log = SessionLog(), driver = LoggingDriver(log: log), capture = liveCapture(log, driver)
    let route = LiveSpeechRoute(standard: LoggingSpeech(log: log), capture: capture)
    try capture.start { _ in }
    try route.play(Data([1, 0])) {}
    #expect(log.entries.suffix(5) == [.engineStopped, .deactivate, .activate(.recording), .defaultMode, .engineStarted(voiceProcessing: true)])
    let reply = try #require(capture.speechOutput as? LoggingLiveSpeech)
    #expect(reply.playing)
    let switched = log.entries.count
    try route.play(Data([1, 0])) {}
    #expect(log.entries.count == switched)
    route.stop()
    #expect(log.entries.suffix(6) == [.speechStopped, .engineStopped, .deactivate, .activate(.awaitingWakeWord), .defaultMode,
                                      .engineStarted(voiceProcessing: true)])
}

@MainActor @Test func aClosingSoundAfterTheExchangeKeepsMusicDuckedUntilItEnds() throws {
    let log = SessionLog(), driver = LoggingDriver(log: log), capture = liveCapture(log, driver)
    let route = LiveSpeechRoute(standard: LoggingSpeech(log: log), capture: capture)
    try capture.start { _ in }
    capture.duck(true)
    let ducked = log.entries.count
    try route.play(Data([1, 0])) {}
    capture.duck(false)
    #expect(log.entries.count == ducked)
    route.stop()
    #expect(log.entries.suffix(5) == [.engineStopped, .deactivate, .activate(.awaitingWakeWord), .defaultMode, .engineStarted(voiceProcessing: true)])
}

@MainActor @Test func aSessionIOSKeepsActiveIsNotGivenTheOtherSetup() throws {
    let log = SessionLog(), driver = LoggingDriver(log: log), capture = liveCapture(log, driver)
    var failures = 0
    capture.onFailure = { failures += 1 }
    try capture.start { _ in }
    driver.busy = true
    capture.duck(true)
    #expect(log.entries.suffix(3) == [.engineStopped, .defaultMode, .engineStarted(voiceProcessing: true)])
    #expect(!log.entries.contains(.activate(.recording)) && failures == 0)
    driver.busy = false
    capture.duck(false); capture.duck(true)
    #expect(log.entries.suffix(5) == [.engineStopped, .deactivate, .activate(.recording), .defaultMode, .engineStarted(voiceProcessing: true)])
}

@MainActor @Test func aFailedSwitchCannotTurnOffACaptureThatStartedAgainBeforeItsReportRan() async throws {
    let log = SessionLog(), driver = LoggingDriver(log: log), capture = liveCapture(log, driver)
    var failures = 0
    capture.onFailure = { failures += 1 }
    try capture.start { _ in }
    driver.refused = [.recording, .awaitingWakeWord]
    capture.duck(true)
    // An audio-session interruption ending runs a fresh start before the deferred report.
    driver.refused = []
    try capture.start { _ in }
    for _ in 0..<20 { await Task.yield() }
    #expect(failures == 0 && capture.speechOutput != nil)
}
