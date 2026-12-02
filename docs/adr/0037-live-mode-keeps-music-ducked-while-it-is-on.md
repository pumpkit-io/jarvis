# Live mode keeps music ducked while it is on

ADR 0032 keeps music ducked for as long as Live mode is on, and ADR 0033 activates Live mode's session once and holds it. With Live mode on for half an hour and music on AirPods, the User heard their music at the ducked level the whole time and asked for full volume between exchanges. A first design, in PR #244, switched the session: full volume while Jarvis waits for the Wake word, ducked from the Wake word to the end of the exchange. On 2026-12-01 the User chose the constant duck instead, knowing why the switch cannot be made seamless.

## Decision

While Live mode is on, music stays at one ducked level the whole time, with no switching up and down. It returns to its own level only when Live mode turns off.

Live mode activates its `playAndRecord` session once, with `duckOthers` and the other `recordingOptions` (ADR 0032), and deactivates it with `notifyOthersOnDeactivation` once, when Live mode turns off. Nothing in between activates or deactivates it:

- The Hub's voice states (Wake word, thinking, speaking, the Follow-up window, the closing sound) change nothing on the session.
- A route change rebuilds the engine on the same session, so AirPods keep voice processing off and A2DP, and the speaker gets it back (ADR 0032).
- A reply to a Talk or a typed line plays on Live mode's engine in the same session.
- A Talk pauses Live mode's capture but keeps its session: the engine stops, the session keeps its mode, and the Talk records on it without a session call of its own. Before this ADR, pausing for a Talk released the session, so music came up and went down again at every Talk's press and release.
- If Live mode turns off while a reply plays on its engine or a Talk records, the session deactivates once that reply or Talk stops.

## The session activates in the mode its route needs

On the iPhone 15 Pro, with music on the iPhone's speaker, turning Live mode on stopped the music; started again by hand, it played at the ducked level. With AirPods it ducked as intended. Live mode used to activate in mode `default` and then build an engine with voice processing, which switches the session to `voiceChat` while it is already active and ducking other audio. That is the only step the AirPods route skips. The cause is inferred, not traced in a device log: ADR 0033 already saw music stop for good when the options of an active ducking session changed, an app the session interrupts resumes only when it deactivates with `notifyOthersOnDeactivation`, and music started by hand once the session was in `voiceChat` played alongside it.

So Live mode reads the route before activating, with the inactive session set to `playAndRecord` in mode `default`, where AirPods show. For the iPhone's own speaker or receiver it activates in mode `voiceChat` with the same options, so turning voice processing on finds the mode already set; for anything else it activates in mode `default`, as before. A Talk keeps whatever mode the session has. If iOS refuses `voiceChat` with `duckOthers`, which the SDK headers list as valid only in mode `default`, Live mode logs it and falls back to the old order. The reply's `playback` session already ducks music in mode `spokenAudio` on the device, so iOS does not hold `duckOthers` to mode `default` everywhere.

The one change left on an active session is a route change that calls for the other voice-processing setting: AirPods leaving rebuild the engine with voice processing, which moves the session to `voiceChat`, and AirPods arriving move it back to `default`. Music apps usually pause when AirPods leave anyway; AirPods arriving mid-Live-mode is a device check.

An audio-session interruption, such as a call or Siri, ends the session on iOS's side. Live mode releases it and activates it again, ducked, when the interruption ends. A Hub outage leaves capture and the session as they are.

## Why switching was dropped

iOS starts a duck only when a session activates and ends it only when the session deactivates (ADR 0033), so every change between full volume and ducked needs the microphone stopped, the session deactivated and activated again, and the engine started again. On the iPhone 15 Pro (iOS 26.7.3), each time a Talk did that, music dropped out for a fraction of a second; a reply's `playback` activation, which needs no microphone, never did (ADR 0033). Switching would put that dropout at every Wake word and every end of an exchange, plus two more around each reply while Live mode waits. It would also turn the microphone off for each switch, right after "Jarvis" in a one-breath request.

No other way gives a fade without a dropout on AirPods. Changing `duckOthers` on an active session made music fall to near silence and then stop for good on the device (ADR 0033). Voice processing's advanced ducking lowers music without a session change, but it runs only on the iPhone's speaker, because its `voiceChat` route has no A2DP output and would take the sound from the AirPods (ADR 0032).

## Considered Options

- Duck only from the Wake word to the end of the exchange by switching the session (PR #244's first design). Rejected: a music dropout and a microphone gap at each switch, as above.
- Change the options of the active session at the Wake word. Rejected: on the device it stopped music for good (ADR 0033).
- On the speaker, activate in mode `default` and only then turn voice processing on, so the duck starts in the mode the headers document. Rejected: that was the order that stopped music on the device.
- Activate without `duckOthers` on the speaker and let voice processing's ducking set the level. Not chosen: it is a second change at once, and the level the User already heard after restarting music came from the configuration this ADR keeps.
- Drop voice processing on the speaker and mute the microphone during replies. Kept as the fallback if music still stops: it costs echo cancellation, so a Barge-in over a reply from the speaker would not be heard.
- Mix without ducking and rely on voice processing's advanced ducking. Rejected: it does nothing on AirPods, and on the speaker full-volume music reaches the microphone the Wake word listens on.
- Switch only while the screen is on, or only on the speaker route. Not chosen: it keeps the dropouts in the cases it switches and adds a second behaviour to explain.

## Consequences

- Music plays at the ducked level for as long as Live mode is on, without dropouts from Live mode itself. Turning Live mode off returns it to its own level.
- A Talk during Live mode makes no session call and leaves the mode alone. On the speaker route the Talk records in `voiceChat` without voice processing, and stopping and restarting the voice-processing engine around it may still disturb music briefly; both are device checks.
- On the speaker, the route is read before activation. If iOS reports it wrongly there, the next route change corrects it.
- Apple asks for `duckOthers` to be used for a few seconds at a time; Live mode holds it for as long as it is on, as ADR 0032 decided.
- Package tests check that Live mode activates in `voiceChat` on the speaker and in `default` on AirPods, that voice processing never changes the active session's mode at activation or around a Talk, that a refused `voiceChat` falls back to the old order, that Live mode activates its ducking session once, that voice states never restart capture or release the session, that route changes, replies and Talks keep it, and that it deactivates once, when Live mode turns off, including when that happens during a reply or a Talk. The device checks are in `ios/README.md#live-mode-music-device-checks`.
