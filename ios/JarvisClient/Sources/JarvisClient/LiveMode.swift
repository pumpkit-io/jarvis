import AVFoundation
import Combine
import Foundation
import Observation

@MainActor public protocol LiveCaptureSource: AnyObject {
    /// `frames` runs on the audio thread with 16 kHz mono PCM16LE, each a whole number of 10 ms frames and at most 100 ms.
    func start(frames: @escaping @Sendable (Data) -> Void) throws
    func stop()
    /// Ducks other audio during an exchange and leaves it at full volume otherwise; while capture is stopped, the next start applies it.
    func duck(_ ducked: Bool)
    var onFailure: (@MainActor () -> Void)? { get set }
    /// Plays through the capture's engine, so voice processing, when on, cancels it as echo; nil while capture is stopped.
    var speechOutput: (any SpeechOutput)? { get }
    /// Called before `speechOutput` is read for a new chime, reply or closing sound, which ducks music until it stops.
    func speechStarting()
}

/// Starts each reply on the Live mode capture's output while capture runs, and on `standard` otherwise.
@MainActor public final class LiveSpeechRoute: SpeechOutput {
    private let standard: any SpeechOutput
    private let capture: any LiveCaptureSource
    private var current: (any SpeechOutput)?
    public init(standard: any SpeechOutput, capture: any LiveCaptureSource) {
        self.standard = standard; self.capture = capture
    }
    public var level: Double { current?.level ?? 0 }
    // A reply keeps the output it started on until stopped: moving it mid-reply would overlap two engines.
    public func play(_ pcm: Data, finished: @escaping @MainActor @Sendable () -> Void) throws {
        if current == nil { capture.speechStarting() }
        let output = current ?? capture.speechOutput ?? standard
        current = output
        try output.play(pcm, finished: finished)
    }
    public func stop() { (current ?? standard).stop(); current = nil }
}

private struct LiveFrame: Sendable {
    let pcm: Data
    let captured: ContinuousClock.Instant
}

/// Live mode on this iPhone: the Mac listens for the Wake word on the microphone audio streamed to it.
/// Off at every launch and never saved.
@MainActor @Observable public final class LiveModeController {
    /// The Hub's voice floor as this iPhone sees it; every other Live mode iPhone sees `idle`.
    public enum VoiceState: String, Sendable {
        case idle, listening, thinking, speaking, followUp = "follow_up", announce
        /// Music ducks from the Wake word to the end of the exchange, and plays at full volume while Jarvis waits for it.
        var ducksMusic: Bool { self != .idle }
    }
    /// The Hub sends `idle` just before the closing sound, so music stays ducked this long for it to start.
    static let closingSoundWait = 1.0
    public static let onMessage = "Live mode on. Say “Jarvis” to talk."
    public static let textModeMessage = "Live mode needs Jarvis in voice mode on the Mac."
    public static let offlineMessage = "Live mode on. Listening starts when the Mac is back."
    public static let inactivityMessage = "Live mode turned off after 30 minutes of inactivity."
    static let failedMessage = "Couldn't reach the Mac. Not changed."
    static let microphoneFailedMessage = "The microphone couldn't start. Try again."
    public private(set) var isOn = false
    public private(set) var message: String?
    public private(set) var voiceState = VoiceState.idle
    /// RMS of the last frame streamed, for the orb; read every frame, so it is not observed.
    @ObservationIgnored public private(set) var level = 0.0
    private var request: HubCommand?
    private var busy = false
    private var paired = false
    private var ready = false
    private var audioReadyAt: ContinuousClock.Instant?
    private var foreground = true
    private var interrupted = false
    private var generation: UInt64 = 0
    /// A Talk holds the microphone from its press until it is sent or discarded.
    private var talking = false
    private let capture: any LiveCaptureSource
    private let permission: @MainActor () async -> Bool
    private let sleep: @Sendable (Double) async throws -> Void
    private let now: @MainActor () -> ContinuousClock.Instant
    private let inactivitySleep: @Sendable (Duration) async throws -> Void
    private var send: @MainActor (HubCommand) async throws -> Void = { _ in throw HubProtocolError.notConnected }
    private var sendAudio: @Sendable (Data) async -> Void = { _ in }
    private var permissionAnswered: @MainActor (Bool) -> Void = { _ in }
    private var onCaptureFailure: @MainActor () -> Void = {}
    private var onTurnedOff: @MainActor () async -> Void = {}
    private var inactivityDeadline: ContinuousClock.Instant?
    private var inactivityTimer: Task<Void, Never>?
    private var frames: AsyncStream<LiveFrame>.Continuation?
    private var streaming: Task<Void, Never>?
    private var notice: Task<Void, Never>?
    private let closingSleep: @Sendable (Double) async throws -> Void
    private var unducking: Task<Void, Never>?

    public init(capture: any LiveCaptureSource, permission: @escaping @MainActor () async -> Bool,
                sleep: @escaping @Sendable (Double) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
                now: @escaping @MainActor () -> ContinuousClock.Instant = { .now },
                inactivitySleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
                closingSleep: @escaping @Sendable (Double) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.capture = capture; self.permission = permission; self.sleep = sleep
        self.now = now; self.inactivitySleep = inactivitySleep; self.closingSleep = closingSleep
        capture.onFailure = { [weak self] in self?.captureFailed() }
    }

    /// `send` delivers a `set_live` command whose result comes back through `receive`; `sendAudio` drops audio it cannot send.
    public func configure(send: @escaping @MainActor (HubCommand) async throws -> Void,
                          sendAudio: @escaping @Sendable (Data) async -> Void,
                          permissionAnswered: @escaping @MainActor (Bool) -> Void = { _ in },
                          captureFailed: @escaping @MainActor () -> Void = {},
                          turnedOff: @escaping @MainActor () async -> Void = {}) {
        self.send = send; self.sendAudio = sendAudio; self.permissionAnswered = permissionAnswered
        self.onCaptureFailure = captureFailed
        self.onTurnedOff = turnedOff
        paired = true
    }

    public func toggle() async {
        guard paired, !busy, request == nil || isOn else { return }
        busy = true
        defer { busy = false }
        if isOn { await turnOff() } else { await turnOn() }
    }

    public func receive(_ result: CommandResult) {
        guard !expireIfInactive(), let request, result.id == request.id else { return }
        self.request = nil
        if result.ok, result.result?["on"] == .bool(true) {
            guard isOn || foreground else { return }
            audioReadyAt = .now
            let resuming = isOn
            isOn = true
            if !resuming { recordActivity() }
            if startCapture(), !resuming { show(Self.onMessage, for: 2.5) }
        } else if !result.ok {
            _ = stopLive(message: result.error?.code == "voice_unavailable" ? Self.textModeMessage : Self.failedMessage,
                         notifyHub: false)
        }
    }

    public func receive(voiceState event: HubEvent) {
        guard !expireIfInactive(), isOn, let payload = try? event.decodePayload(VoiceStatePayload.self) else { return }
        let next = VoiceState(rawValue: payload.state) ?? .idle
        guard next != voiceState else { return }
        setVoiceState(next, closingSoundFollows: true)
        if next == .listening || next == .thinking { recordActivity() }
    }

    /// The duck follows the voice state at once, except that the return to idle waits for a closing sound that may follow it.
    private func setVoiceState(_ next: VoiceState, closingSoundFollows: Bool = false) {
        voiceState = next
        unducking?.cancel(); unducking = nil
        guard !next.ducksMusic, closingSoundFollows else { capture.duck(next.ducksMusic); return }
        unducking = Task { [weak self, closingSleep] in
            do { try await closingSleep(Self.closingSoundWait) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.unducking = nil
            self.capture.duck(false)
        }
    }

    public func dropped(commandID: String) {
        guard request?.id == commandID else { return }
        request = nil; enableOffline()
    }

    /// Pauses streaming while a Talk holds the microphone and resumes it once the Talk is sent or discarded.
    public func talkHoldsMicrophone(_ held: Bool) {
        guard talking != held else { return }
        talking = held
        recordActivity()
        if held { pauseCapture() } else { _ = startCapture() }
    }

    public func setForeground(_ value: Bool) {
        foreground = value
        _ = expireIfInactive()
    }

    public func audioInterrupted(_ began: Bool) {
        guard interrupted != began else { return }
        interrupted = began
        guard !expireIfInactive() else { return }
        if began { pauseCapture(); setVoiceState(.idle) } else { _ = startCapture() }
    }

    public func unpair() {
        generation &+= 1
        cancelInactivity()
        paired = false
        request = nil; isOn = false; ready = false; audioReadyAt = nil
        show(nil); pauseCapture(); setVoiceState(.idle)
    }

    public func connectionChanged(ready: Bool) async {
        _ = expireIfInactive()
        guard self.ready != ready else { return }
        self.ready = ready
        if !ready { setVoiceState(.idle); audioReadyAt = nil }
        else if isOn, request == nil { await requestLive() }
    }

    private func enableOffline() {
        guard !expireIfInactive(), isOn || foreground else { return }
        let resuming = isOn
        isOn = true
        if !resuming { recordActivity() }
        if startCapture() { show(Self.offlineMessage, for: 2.5) }
    }

    private func turnOn() async {
        guard foreground else { return }
        let owner = generation
        show(nil)
        let allowed = await permission()
        guard generation == owner else { return }
        permissionAnswered(allowed)
        guard allowed, foreground else { return }
        if !ready { enableOffline(); return }
        await requestLive()
    }

    private func requestLive() async {
        let command = HubCommand(type: "set_live", payload: ["on": .bool(true)])
        request = command
        do { try await send(command) }
        catch {
            guard request?.id == command.id else { return }
            request = nil; enableOffline()
        }
    }

    private func turnOff() async {
        await stopLive(message: nil).value
    }

    private func stopLive(message: String?, notifyHub: Bool = true) -> Task<Void, Never> {
        cancelInactivity()
        request = nil
        isOn = false; audioReadyAt = nil; show(message)
        pauseCapture(); setVoiceState(.idle)
        // The Hub closes the socket on audio after Live mode is off, so the last frame goes before this command.
        let pending = streaming, owner = generation
        return Task {
            guard generation == owner, !isOn, request == nil else { return }
            await onTurnedOff()
            guard notifyHub else { return }
            await pending?.value
            guard generation == owner, !isOn, request == nil else { return }
            try? await send(HubCommand(type: "set_live", payload: ["on": .bool(false)]))
        }
    }

    public func recordActivity() {
        guard !expireIfInactive(), isOn else { return }
        inactivityDeadline = now().advanced(by: .seconds(1800))
        armInactivityTimer()
    }

    private func armInactivityTimer() {
        inactivityTimer?.cancel()
        guard let deadline = inactivityDeadline else { return }
        let delay = max(.zero, now().duration(to: deadline))
        inactivityTimer = Task { [weak self, inactivitySleep] in
            do { try await inactivitySleep(delay) } catch { return }
            guard let self, !Task.isCancelled, self.inactivityDeadline == deadline else { return }
            if !self.expireIfInactive() { self.armInactivityTimer() }
        }
    }

    private func cancelInactivity() {
        inactivityTimer?.cancel(); inactivityTimer = nil; inactivityDeadline = nil
    }

    private func expireIfInactive() -> Bool {
        guard isOn, let deadline = inactivityDeadline, now() >= deadline else { return false }
        _ = stopLive(message: Self.inactivityMessage)
        return true
    }

    /// Answers false when the microphone wouldn't start, which turns Live mode off.
    private func startCapture() -> Bool {
        guard !expireIfInactive() else { return false }
        guard isOn, !talking, !interrupted, frames == nil else { return true }
        // Newest frames win if the socket falls behind: late audio would only distort the Mac's turn timing.
        let (stream, continuation) = AsyncStream<LiveFrame>.makeStream(bufferingPolicy: .bufferingNewest(10))
        do { try capture.start { continuation.yield(LiveFrame(pcm: $0, captured: .now)) } }
        catch {
            continuation.finish(); captureFailed()
            return false
        }
        frames = continuation
        let sendAudio = sendAudio, previous = streaming
        streaming = Task { [weak self] in
            // A paused stream may still be sending its last frame; this one goes after it.
            await previous?.value
            for await frame in stream {
                guard !Task.isCancelled else { return }
                // A blocked old write must not carry buffered outage audio onto a reconnected socket.
                guard let self, let readyAt = self.audioReadyAt, frame.captured >= readyAt,
                      frame.captured.duration(to: .now) <= .milliseconds(100) else { continue }
                self.level = pcm16Level(frame.pcm)
                await sendAudio(frame.pcm)
            }
        }
        return true
    }

    private func captureFailed() {
        guard isOn else { return }
        _ = stopLive(message: Self.microphoneFailedMessage)
        onCaptureFailure()
    }

    /// Frames captured but not yet sent are dropped: the Talk or the end of Live mode replaces them.
    private func pauseCapture() {
        capture.stop(); frames?.finish(); frames = nil
        streaming?.cancel(); level = 0
    }

    private func show(_ text: String?, for seconds: Double? = nil) {
        notice?.cancel(); notice = nil
        message = text
        guard let seconds else { return }
        notice = Task { [weak self, sleep] in
            do { try await sleep(seconds) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.message = nil; self.notice = nil
        }
    }
}

/// Voice processing cancels the reply's echo, but its `voiceChat` route has no A2DP output, so AirPods fall back to the iPhone's speaker.
enum LiveEchoCancellation {
    /// Only the iPhone's own outputs reach its microphone loudly enough to need it.
    static func wanted(outputs: [AudioOutput]) -> Bool {
        !outputs.isEmpty && outputs.allSatisfy { $0 != .external }
    }
    /// A new device may be AirPods that voice processing's route hides, so with it on, only a rebuild without it shows the route.
    static func needsRebuild(voiceProcessing: Bool, outputs: [AudioOutput], newDevice: Bool) -> Bool {
        voiceProcessing ? newDevice || !wanted(outputs: outputs) : wanted(outputs: outputs)
    }
}

@MainActor protocol LiveSpeechOutput: SpeechOutput {
    /// True from the first clip until `stop()`.
    var playing: Bool { get }
    /// Runs once at the next `stop()`.
    var whenStopped: (() -> Void)? { get set }
}

extension NativeSpeechOutput: LiveSpeechOutput {}

/// One Live mode engine: the microphone tap, and the reply player on the same output.
@MainActor protocol LiveAudioEngine: AnyObject {
    var voiceProcessing: Bool { get }
    var speech: any LiveSpeechOutput { get }
    var isRunning: Bool { get }
    /// Replaces any tap with `tap` and starts the engine if it is not running.
    func capture(_ tap: @escaping AVAudioNodeTapBlock) throws
    func removeTap()
    /// Stops the engine with voice processing off, so the session can leave `voiceChat`.
    func stop()
    /// `changed` runs on the main actor each time iOS reconfigures the engine, which can stop it.
    func observeConfigurationChanges(_ changed: @escaping @MainActor @Sendable () -> Void)
}

@MainActor final class NativeLiveEngine: LiveAudioEngine {
    private let engine = AVAudioEngine()
    private var configurationObserver: AnyCancellable?
    let voiceProcessing: Bool
    let speech: any LiveSpeechOutput
    var isRunning: Bool { engine.isRunning }

    init(voiceProcessing: Bool) throws {
        self.voiceProcessing = voiceProcessing
        if voiceProcessing { try engine.inputNode.setVoiceProcessingEnabled(true) }
        speech = NativeSpeechOutput(sharing: engine)
    }

    func capture(_ tap: @escaping AVAudioNodeTapBlock) throws {
        engine.inputNode.removeTap(onBus: 0)
        engine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil, block: tap)
        guard !engine.isRunning else { return }
        if voiceProcessing {
            // Voice processing ducks other audio hard by default; the session's own duck is the level the User chose.
            engine.inputNode.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: true, duckingLevel: .min)
        }
        engine.prepare()
        do { try engine.start() } catch { engine.inputNode.removeTap(onBus: 0); throw error }
    }

    func removeTap() { engine.inputNode.removeTap(onBus: 0) }

    func stop() {
        configurationObserver?.cancel(); configurationObserver = nil
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        if voiceProcessing { try? engine.inputNode.setVoiceProcessingEnabled(false) }
    }

    func observeConfigurationChanges(_ changed: @escaping @MainActor @Sendable () -> Void) {
        configurationObserver = NativeLiveCaptureSource.observeConfigurationChanges(of: engine, changed: changed)
    }
}

/// Captures and plays replies through one engine, with voice processing only while the iPhone's own outputs play (ADR 0032),
/// and switches its session between ducking other audio and leaving it alone as Live mode asks (ADR 0037).
@MainActor public final class NativeLiveCaptureSource: LiveCaptureSource {
    private let session: NativeTalkAudioSession
    private let makeEngine: @MainActor (_ voiceProcessing: Bool) throws -> any LiveAudioEngine
    private var engine: (any LiveAudioEngine)?
    private var capturing = false
    /// The route wants the other voice-processing setting once no reply plays on the engine.
    private var rebuildPending = false
    /// The duck Live mode asks for, and the one the active session was activated with.
    private var ducked = false
    private var sessionDucked = false
    /// Speech on the engine ducks music in any voice state: a reply to a Talk plays while the Hub stays idle.
    private var speaking = false
    /// The duck iOS last refused, not asked for again until the wanted duck changes, so one exchange is not restarted at every state.
    private var refusedDuck: Bool?
    private var wantsDuck: Bool { ducked || speaking }
    private var switchWanted: Bool { wantsDuck != sessionDucked && wantsDuck != refusedDuck }
    private var uplink: LiveUplink?
    private var routeObserver: AnyCancellable?
    private var generation = UUID()
    public var onFailure: (@MainActor () -> Void)?
    public convenience init(session: NativeTalkAudioSession) {
        self.init(session: session, makeEngine: { try NativeLiveEngine(voiceProcessing: $0) })
    }
    init(session: NativeTalkAudioSession, makeEngine: @escaping @MainActor (_ voiceProcessing: Bool) throws -> any LiveAudioEngine) {
        self.session = session; self.makeEngine = makeEngine
    }
    public var speechOutput: (any SpeechOutput)? { capturing ? engine?.speech : nil }

    public func start(frames: @escaping @Sendable (Data) -> Void) throws {
        guard !capturing else { throw HubProtocolError.invalidFrame }
        let uplink = LiveUplink(deliver: frames)
        let handler = try Self.makeTapHandler(uplink: uplink)
        if let engine {
            // The last capture's engine is still playing a reply, so capture resumes on it.
            try engine.capture(handler)
            self.uplink = uplink; capturing = true
            return
        }
        try session.activateLive(ducked: wantsDuck)
        sessionDucked = wantsDuck
        do { try build(uplink: uplink, tap: handler) } catch { shutDown(); throw error }
        #if os(iOS)
        routeObserver = Self.observeRouteChanges { [weak self] newDevice in self?.routeChanged(newDevice: newDevice) }
        #endif
    }

    /// Reads the route in mode `default`, where voice processing cannot hide AirPods, and starts an engine that suits it.
    private func build(uplink: LiveUplink, tap: @escaping AVAudioNodeTapBlock) throws {
        let voiceProcessing = LiveEchoCancellation.wanted(outputs: session.liveOutputsInDefaultMode())
        let engine = try makeEngine(voiceProcessing), owner = UUID()
        self.engine = engine; generation = owner
        engine.observeConfigurationChanges { [weak self] in self?.configurationChanged(owner: owner) }
        try engine.capture(tap)
        self.uplink = uplink; capturing = true
        log("Live engine started")
    }

    func routeChanged(newDevice: Bool) {
        // Capture stopped mid-reply can resume on this engine, so the route still counts while the reply plays.
        guard let engine, capturing || engine.speech.playing else { return }
        let outputs = session.liveOutputs()
        log("route changed\(newDevice ? ", new device" : "")")
        guard LiveEchoCancellation.needsRebuild(voiceProcessing: engine.voiceProcessing, outputs: outputs, newDevice: newDevice) else { return }
        rebuildPending = true
        restartWhenQuiet()
    }

    public func duck(_ ducked: Bool) {
        self.ducked = ducked
        wantedDuckChanged()
    }

    /// Switches before the first clip is scheduled, so the new speech plays on the ducked engine and nothing is cut.
    public func speechStarting() {
        guard capturing, engine != nil else { return }
        speaking = true
        wantedDuckChanged()
        if let engine { whenSpeechStops(engine) }
    }

    private func wantedDuckChanged() {
        if wantsDuck == sessionDucked { refusedDuck = nil }
        restartWhenQuiet()
    }

    /// A chime, reply or closing sound keeps the engine it started on, so a rebuild or a switch waits for it rather than cutting it off.
    private func restartWhenQuiet() {
        guard let engine, rebuildPending || switchWanted else { return }
        if engine.speech.playing { whenSpeechStops(engine); log("restart waits for speech") } else { restart() }
    }

    private func restart() {
        guard capturing, let uplink, let engine else { return }
        rebuildPending = false
        let stopped = ContinuousClock.now
        engine.stop(); self.engine = nil
        uplink.restarted()
        do {
            if switchWanted {
                let wanted = wantsDuck
                sessionDucked = try session.switchLive(ducked: wanted)
                refusedDuck = sessionDucked == wanted ? nil : wanted
                if refusedDuck != nil { log("iOS refused the switch; the session kept its duck") }
            }
            try build(uplink: uplink, tap: Self.makeTapHandler(uplink: uplink))
            log("microphone off for \(stopped.duration(to: .now).formatted(.units(allowed: [.milliseconds])))")
        } catch {
            shutDown()
            // A restart can run inside a chime or reply starting or stopping, so turning Live mode off waits for that call to return.
            let failed = generation
            Task { @MainActor [weak self] in
                guard let self, self.generation == failed else { return }
                self.onFailure?()
            }
        }
    }

    private func whenSpeechStops(_ engine: any LiveAudioEngine) {
        let owner = generation
        engine.speech.whenStopped = { [weak self] in
            guard let self, self.generation == owner else { return }
            self.speaking = false
            if !self.capturing { self.shutDown() } else { self.wantedDuckChanged() }
        }
    }

    // The notification's sink must not inherit the main actor: the engine calls it on its own queue.
    nonisolated static func observeConfigurationChanges(of engine: AVAudioEngine,
                                                       changed: @escaping @MainActor @Sendable () -> Void) -> AnyCancellable {
        NotificationCenter.default.publisher(for: .AVAudioEngineConfigurationChange, object: engine)
            .sink { _ in
                Task { @MainActor in changed() }
            }
    }

    #if os(iOS)
    nonisolated static func observeRouteChanges(_ changed: @escaping @MainActor @Sendable (_ newDevice: Bool) -> Void) -> AnyCancellable {
        NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
            .sink { note in
                let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                let newDevice = reason == AVAudioSession.RouteChangeReason.newDeviceAvailable.rawValue
                Task { @MainActor in changed(newDevice) }
            }
    }
    #endif

    private func configurationChanged(owner: UUID) {
        guard generation == owner, capturing, let engine, !engine.isRunning, let uplink else { return }
        // iOS stops the engine on a hardware format change; a fresh tap also resets the PCM converter's format.
        uplink.restarted()
        do {
            try engine.capture(Self.makeTapHandler(uplink: uplink))
            log("Live engine restarted after a configuration change")
        } catch {
            shutDown(); onFailure?()
        }
    }

    // Core Audio invokes this closure on its render thread, outside the main actor.
    nonisolated static func makeTapHandler(uplink: LiveUplink) throws -> AVAudioNodeTapBlock {
        let sink = try NativePCMConverter { uplink.append($0) }, engine = uplink.engine
        return { pcm, _ in
            // A zero rate would make the duration NaN, which traps; the converter drops such a buffer anyway.
            let seconds = pcm.format.sampleRate > 0 ? Double(pcm.frameLength) / pcm.format.sampleRate : 0
            uplink.bufferArrived(at: .now, lasting: seconds, engine: engine)
            sink.receive(pcm)
        }
    }

    nonisolated static func makeTapHandler(frames: @escaping @Sendable (Data) -> Void) throws -> AVAudioNodeTapBlock {
        try makeTapHandler(uplink: LiveUplink(deliver: frames))
    }

    public func stop() {
        guard capturing, let engine else { return }
        capturing = false; uplink = nil
        engine.removeTap()
        // A reply playing on this engine keeps it running until the reply stops, so turning Live mode off does not cut it.
        if engine.speech.playing { whenSpeechStops(engine) } else { shutDown() }
    }

    private func shutDown() {
        capturing = false; uplink = nil; rebuildPending = false; speaking = false; refusedDuck = nil; generation = UUID()
        routeObserver?.cancel(); routeObserver = nil
        engine?.stop(); engine = nil
        session.releaseLive()
    }

    private func log(_ event: String) {
        let voiceProcessing = engine?.voiceProcessing == true ? "on" : "off", session = session.describeLive()
        TalkAudioLog.log.notice("\(event, privacy: .public); voice processing \(voiceProcessing, privacy: .public); \(session, privacy: .public)")
    }
}

/// One capture's audio on its way to the Hub, across engine restarts.
/// The Hub stamps it by sample count, so the audio a restart misses goes as silence of the same length and later frames stay on time.
final class LiveUplink: @unchecked Sendable {
    /// The Hub re-anchors its stamps after a pause longer than this (`UPLINK_GAP_S`), so a longer gap gets no silence.
    static let longestFill = Duration.milliseconds(500)
    // The old engine's render thread and the new one's both reach the carry and the last buffer's end.
    private let lock = NSLock()
    private let chunker: LiveFrameChunker
    private var lastEnd: ContinuousClock.Instant?
    private var gapPending = false
    private var restarts = 0
    init(deliver: @escaping @Sendable (Data) -> Void) { chunker = LiveFrameChunker(deliver: deliver) }

    /// Counts restarts; a tap made now passes it with each buffer.
    var engine: Int { lock.withLock { restarts } }

    /// Called once the old engine has stopped; the new engine's first buffer closes the gap.
    func restarted() { lock.withLock { restarts += 1; gapPending = true } }

    /// Called with each microphone buffer as it arrives, before its converted audio.
    /// A buffer the old engine delivers late belongs before the gap, so it cannot close it.
    func bufferArrived(at end: ContinuousClock.Instant, lasting seconds: Double, engine: Int) {
        lock.withLock {
            if engine == restarts, gapPending {
                gapPending = false
                if let lastEnd, let silence = Self.silence(for: lastEnd.duration(to: end.advanced(by: .seconds(-seconds)))) {
                    chunker.append(silence)
                }
            }
            lastEnd = max(lastEnd ?? end, end)
        }
    }

    func append(_ bytes: Data) { lock.withLock { chunker.append(bytes) } }

    /// 16 kHz PCM16 zeros lasting `gap`, to the sample.
    static func silence(for gap: Duration) -> Data? {
        guard gap > .zero, gap <= longestFill else { return nil }
        let samples = Int(gap / .seconds(1) * 16_000)
        return samples > 0 ? Data(count: samples * 2) : nil
    }
}

/// Cuts converted PCM into the uplink's messages: whole 10 ms frames, at most 100 ms each, carrying the remainder.
final class LiveFrameChunker: @unchecked Sendable {
    static let frameBytes = 320
    static let maximumBytes = 3_200
    private var pending = Data()
    private let deliver: @Sendable (Data) -> Void
    init(deliver: @escaping @Sendable (Data) -> Void) { self.deliver = deliver }

    // `LiveUplink` serializes appends, so the carry needs no lock of its own.
    func append(_ bytes: Data) {
        pending.append(bytes)
        while pending.count >= Self.frameBytes {
            let size = min(Self.maximumBytes, pending.count - pending.count % Self.frameBytes)
            deliver(Data(pending.prefix(size)))
            pending = Data(pending.dropFirst(size))
        }
    }
}
