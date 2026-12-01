# Live mode ducks music only during an exchange

ADR 0032 kept music ducked for as long as Live mode was on, and ADR 0033 activated Live mode's audio session once and held it. With Live mode on for half an hour and music on AirPods, the User heard their music at the ducked level the whole time. On 2026-12-01 the User settled how it should sound instead. Music plays at full volume while Jarvis waits for the Wake word. It ducks as soon as the Wake word is heard, not when Jarvis starts thinking, because the User says the request while the music is still playing. It stays ducked through listening, thinking, speaking, the Follow-up window and an Announcement, and returns to full volume when the exchange ends: the Follow-up window passes in silence, the closing sound plays, and Jarvis goes idle. A false Wake word briefly dipping the music is accepted. Live mode's 30-minute auto-off and the Talk path stay as they are.

## Two session setups, switched by deactivating

iOS starts a duck only when a session activates and ends it only when the session deactivates (ADR 0033), so Live mode switches between two setups by deactivating and reactivating its session. Both are `playAndRecord` in mode `default` with `mixWithOthers`, `defaultToSpeaker` and `allowBluetoothA2DP`. While the Hub's voice state is idle the session uses `awaitingWakeWord`, without `duckOthers`. In every other state it uses `recording`, the ducked setup a Talk also uses. A session cannot deactivate while its microphone runs, so each switch stops the engine with voice processing off, deactivates with `notifyOthersOnDeactivation`, activates the other setup, reads the route in mode `default`, and starts a new engine with or without voice processing for that route (ADR 0032). The session calls run on the audio queue; the engine work runs on the main actor, as Live mode's start and route rebuilds already do. If iOS refuses to deactivate, the session keeps its setup untouched, since setting a category on an active session is what stopped music in ADR 0033. If iOS refuses the new setup, the old one is activated again so Live mode keeps listening at the old level. Either way the refused duck is not asked for again until the wanted duck changes, so one exchange does not restart the microphone at every voice state. If iOS refuses both setups, Live mode turns off and shows the microphone error instead of staying on deaf.

## The phone ducks on the Hub's first signal

The phone learns of the Wake word from the `voice_state` event. The Hub publishes `listening` inside the same step that hears the Wake word, before it queues the chime, so the switch has finished when the chime arrives and the chime plays on the ducked engine. `LiveModeController.receive(voiceState:)` asks for the duck in every state but `idle`. The Hub shows an Announcement to its exchange's Client as `speaking`; the phone also accepts `announce` as a ducked state. A phone that is not in the exchange sees `idle` throughout and does not duck for it.

Speech on Live mode's engine also ducks music, whatever the voice state. A reply to a Talk or a typed line plays on that engine while the Hub stays idle for the phone, and before ADR 0037 the constant duck covered it. So `LiveSpeechRoute` tells the capture before a new chime, reply or closing sound starts, the capture switches to the ducked setup before the first clip is scheduled, and music returns to the voice state's level once that speech stops.

The Hub publishes `idle` just before it queues the closing sound, so the return to full volume waits one second for the closing sound to start, and the Wake word within that second cancels it. A closing sound later than that ducks music again before it plays. A switch never cuts a chime, a reply or the closing sound: while one plays on the engine, the switch waits for it to stop, and only the latest requested duck applies then. An audio-session interruption, a lost connection or turning Live mode off sets the state to idle at once. Capture then resumes, or the next start activates, with the setup that matches the current state.

## The microphone gap

Each switch stops the microphone for as long as the hardware takes to deactivate, reactivate and start the engine. Audio in that gap is never recorded, so no buffer on the phone can recover it. The Hub already keeps 1.5 seconds of pre-roll, so what the User said before the switch is held there. The Hub stamps uplinked audio by sample count, so a gap left out would make every later frame look early to it; the new engine's tap therefore sends the gap as silence, in whole 10 ms frames, before its first audio. A gap longer than half a second gets no silence, because the Hub re-anchors its stamps after a pause that long.

## Considered Options

- Keep the constant duck of ADR 0032. Rejected by the User: music should be at full volume between exchanges.
- Change the options of the active session at the Wake word. Rejected: ADR 0033 tried it on the device, and music fell to near silence and then stopped for good.
- Duck when Jarvis starts thinking, after the request. Rejected by the User: they speak the request while the music would still be loud.
- Duck when the phone's own microphone hears speech after the Wake word. Rejected: it adds a speech detector to the phone (ADR 0031 kept speech logic on the Mac) and still ducks after the request began.
- Mix without ducking and rely on voice processing's advanced ducking. Not chosen: voice processing runs only on the iPhone's own speaker, so it does nothing on AirPods.

## Consequences

- Music on AirPods plays at full volume while Live mode waits, and ducks from the Wake word to the end of the exchange.
- A one-breath request loses the audio of the switch at the Wake word, from just after "Jarvis". Console's `TalkAudio` category logs how long the microphone was off at each switch; whether the request is still transcribed whole is a device check.
- Music gaps for a moment at each switch, twice per exchange, as it does at a Talk's press and release (ADR 0033).
- The orb waits on the main actor while the engine restarts at each switch.
- Whether iOS lets the microphone restart while the screen is locked is unknown. If it refuses, Live mode turns off after the first locked exchange instead of staying on. This is the first device check.
- On the iPhone's speaker, voice processing stays on while idle with advanced ducking at its minimum level, so it may still lower music a little while it hears voices, and music at full volume from the same speaker reaches the microphone the Wake word listens on. If the Wake word misses on the speaker, the fallback is to keep the ducked setup on the speaker route only.
- Package tests check the setup chosen for each voice state, the switch sequence through a fake session driver and engine, a switch waiting for speech with only the latest duck applied, speech on the engine ducking while the Hub is idle, a closing sound keeping music ducked until it ends, iOS refusing a deactivation or one or both setups, the route read again at each switch so AirPods stay without voice processing, and the silence that fills a gap.
