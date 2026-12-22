# Keyboard microphone sessions

The keyboard records by itself (see the in-keyboard dictation notes). An app-owned
microphone session is opt-in: with Keep keyboard mic on, keyboard dictation records
through Muesli and can use models too large for the keyboard, such as Cohere. When
the setting is off (the default), Muesli's mic runs only for the dictation that needed
it, for example a handoff when in-keyboard capture is unavailable. The first
activation opens Muesli; the user returns to the host app manually. Subsequent
dictations use the running microphone without switching apps.

## Controls and preference

Settings > Keyboard has Keep keyboard mic on, off by default. Turning it on saves
the preference and starts the session; turning it off ends the session. Turn mic off
ends the current session without changing the preference, and is available from
the handoff screen, Settings, Lock Screen, and expanded Dynamic Island. Launching
the app alone never activates the microphone.

Notepad records its next part while the last one transcribes only when the setting
is on, because that uses the same standby microphone. Otherwise each part waits for
the previous one to finish.

The canonical preference remains `muesli.keyboardSession.enabled`. If an experimental
development build saved `muesli.keyboardSession.keepReadyBetweenDictations`, its
newer choice is migrated to the canonical key and the duplicate is removed.

## Lifecycle

The existing keyboard reducer owns microphone session identity and cancellation
generation. Dictations create individual audio segments within that session.
Finishing a segment preserves standby. Mic-off invalidates pending startup/retry
work, seals any active segment, releases the engine, and ends the session activity.
Captured speech can finish transcribing and be delivered after the mic stops.
A stale Island action cannot stop a newer microphone session or an unrelated meeting.

Idle audio callbacks refresh background-start readiness. The audio tap is created
in a nonisolated context so the audio thread does not inherit main-actor isolation.
Permission completion checks ownership before starting cancelled audio work.

## Shared handoff rules

Both processes apply `KeyboardHandoffState.accepts` inside a SQLite transaction.
Normal progress can skip ahead but cannot regress. Inserted/cancelled outcomes
cannot resume; copy-required can become inserted; pending cancellation only accepts
cancellation acknowledgements or cancel recovery. Failure during cancellation is
persisted as cancelled, so reconstruction cannot revive that request. Existing recovery paths
remain available. Keyboard taps, Action Button starts, and app adoption use the same
atomic `claimRequest` transaction to publish the pending request and its initial
handoff together. Preparing a keyboard launch URL remains local. Competing starts
cannot replace an unsettled owner during startup, recovery, or cancellation.
Result-ready releases capture ownership: the transcript remains in result storage
and history for insertion/copy, but cannot block the next dictation. Late errors
cannot turn a saved result back into active work. A completed, cancelled,
copy-required, or failed handoff also allows the next request; duplicate adoption
preserves progress, while delayed starts
for delivered/cancelled requests are rejected. Progress updates cannot transfer
ownership. Recovery uses an atomic claim of the existing owner and pins it as
transcribing before adopting local state. Retrying a failed start also reserves
ownership atomically. Pending-request cleanup matches the request being finished;
command acknowledgement matches the exact command, including action and timestamp.
New acquisition clears the previous command in its transaction, and stale command
writers cannot overwrite a new owner or undo pending cancellation.
Pending automatic delivery is stored separately from capture ownership in SQLite
(schema 6), referencing saved history rather than duplicating transcript text.
Publishing result-ready queues delivery atomically; a new capture cannot replace
that queue. A resumed keyboard inserts queued results in completion order while
continuing to display the current capture owner. Acknowledging an older result
cannot clear the newer request, command, or live transcript. Manual insertion also
acknowledges delivery. Cancellation, copy fallback, and deletion remove automatic
delivery; ordinary history and clipboard-only results are never replayed. Existing
result-ready handoffs are backfilled without replaying old history.

Insertion into another app and the SQLite acknowledgement cannot share a transaction.
A process termination between these operations can still leave delivery uncertain;
this change does not promise exactly-once insertion across that crash window.
 Copy fallback settles its UI, and stale readiness cannot select background
start indefinitely. Recovery URLs retain the original request and Stop/Cancel action across refresh
and recreation; preparing another launch URL cannot replace a recovery URL. A Stop
received after app relaunch resolves persisted audio through the existing recovery
pipeline before adopting the request. If no recoverable recording exists, it marks
the request failed and releases it instead of waiting for a nonexistent recorder.

## Delivery destination

Keyboard-originated dictation inserts into the currently focused field, including
when the user switches screens before delivery. This is intentional product behavior.
Action Button dictation always returns text for the shortcut's Copy to Clipboard
action. When the keyboard is visible with Full Access and a fresh heartbeat at
completion, it also queues automatic insertion. Hidden, absent, stale, or restricted
keyboards use clipboard-only delivery and do not insert when opened later. Insertion
acknowledgement leaves the shortcut result pickup intact. The Open to copy fallback
remains available when foreground clipboard access is needed. Explicit Insert latest
still allows the user to insert any saved transcript.

The visible keyboard displays Action Button recording levels from the same pipeline.
No new recording states are needed: resultReady authorizes insertion; copyRequired
or copied completion does not. A resultChanged notification alone cannot insert text.

## Recorder startup recovery

Checkpointed dictation retries the observed Core Audio `2003329396` engine-start
failure at most twice, after 250 ms and 500 ms. Each attempt creates a fresh recorder
under the same request. Permission, storage, Live Activity, unrelated audio errors,
and failures after microphone buffers arrive are not retried. Ownership loss,
Cancel/Stop, task cancellation, and mic-off invalidate startup before another attempt.
All recorder paths validate the same request and mic-session generation before
audio startup, after audio startup, and after asynchronous Live Activity creation.
Lost ownership runs the selected recorder cleanup before startup can publish success.
The wrapper requires this validation; the file recorder cannot bypass it.
After engine start, microphone buffers (including silence) must arrive within one
second before Listening is published. Input readiness failure ends startup without
restarting captured audio. Route/interruption events and startup route characteristics
are logged without transcript or audio content. This is bounded recovery, not a
claim that the underlying intermittent iOS failure has been eliminated.

## Waveforms and activities

Keyboard and Action Button activities reuse the status row, microphone tint, and
waveform renderer across Lock Screen and expanded Dynamic Island. They retain
separate ActivityAttributes because persistent standby and a single recording have
different lifetimes and controls. Action Button samples always update its recording
activity; keyboard-originated samples update the persistent mic activity.
A mic session has its own ActivityAttributes rather than a synthetic recording or
history row. It shows Listening, Mic ready, or Mic paused. Recording uses the same
five-bar amplitude envelope, sampler, renderer, and tint as Action Button activities.
Updates are coalesced to at most two per second with one meter update in flight.
Ready/paused states clear waveform data. Successful dictation briefly shows a
completion checkmark for five seconds, then clears it while retaining mic-off
controls. Initial standby never shows a completion checkmark. Starting another
recording or ending the mic session cancels the old completion timeout. Older
activities decode without samples or a completion deadline.

The keyboard's listening waveform uses native bars driven by metered input rather
than an animation timeline and Canvas. Meter publication is capped at 12.5 Hz
(approximately 10 Hz with the 20 Hz sampler), with 1% level precision and native
120 ms interpolation between updates. Reduce Motion disables interpolation. This
avoids depending on animation resumption
after screen timeout. Waiting animation and electric-spectrum rendering retain
their existing behavior.

## Validation and device checks

Regression tests cover session cancellation during permission startup, real-audio
standby readiness, duplicate insertion, late handoff updates, keyboard recreation,
terminal outcomes, recovery, preference migration, and waveform sampling/decoding.
Pico testing confirmed persistence across dictations, recovery to idle after text
insertion, waveform visibility after timeout, and the shared Island waveform.

Before release, repeat permission denial, microphone shutdown during recording and
processing, lock/unlock, audio-route changes, and switching to meeting capture.
Confirm mic-off releases microphone access while captured text can finish delivery.
Test with Live Activities disabled and with AirPods. Simulator tests do not establish
all hardware interruption or ActivityKit scheduling behavior.

Startup ownership remains valid when the same request receives Stop. The pending Stop is consumed after capture starts, preserving audio for transcription; cancellation still invalidates startup. Regression coverage injects Stop before audio, after audio, and during Live Activity publication.

### Background audio startup diagnostics

The existing capture path tags startup logs with a task-local capture request ID and, for Action Button, an intent invocation ID. These are diagnostic context, not lifecycle ownership. Notification handlers separately snapshot the coordinator's active request, startup flag, app state, and protected-data availability. Audio-session deactivation logs include the caller even when cleanup runs outside the startup task. Engine preparation and start have separate success markers without changing retry classification. The bounded diagnostic buffer retains 600 entries; transcript text and audio are never logged.

For the recurring background CoreAudio failure, compare Action Button → foreground Quick Note → Action Button on Pico. Correlate configure/activate/input-route events, recorder preparation/start markers, intent capture entry/exit, scene/interruptions, and deactivation callers. A successful simulator test does not validate background recording authorization. This instrumentation does not claim to fix the OS failure or introduce a fallback flow.

### Startup recovery cleanup

The temporary development delay and fault-injection controls have been removed.
Startup uses the normal recorder path; saved experimental preferences are no longer read.

Failed recorder startup discards only that attempt's audio files. The session
checkpoint manifest must survive retries so Stop can finalize the successful
attempt. Full recording cancellation still removes the checkpoint directory.

## In-keyboard dictation

The keyboard records and transcribes itself, without opening Muesli, whenever
it has Full Access, Muesli has microphone permission, its hidden capture page
is ready, and it can transcribe: either a usable keyboard model or on-device
Apple Speech (Speech Recognition allowed, locale supported). Otherwise Record
opens Muesli. There is no setting to
turn it off. The keyboard cannot prompt for permissions, so the app asks for
Speech Recognition once, when it is in the foreground and not recording. Apple
Speech gives live words and the fallback.

Capture technique adapted from
[stephancill/ios-keyboard-dictation](https://github.com/stephancill/ios-keyboard-dictation)
([MIT license](../MuesliKeyboard/ios-keyboard-dictation-LICENSE.txt)). `AVAudioEngine` input inside a keyboard process tends to be invalidated
by the host app, so `WebAudioCapture` runs `getUserMedia` in a hidden 1 pt
`WKWebView` that stays in the keyboard's window. WebKit captures in its own
processes and posts 16 kHz mono Int16 PCM back via a script message handler. A
1 s native heartbeat runs during startup and recording. If the keyboard stops
pinging for 3 s, the page releases the microphone. If startup takes more than
5 s, the keyboard ends the attempt and offers the Muesli handoff on the next
tap. The keyboard ignores messages from previous capture attempts.

### Transcription

The keyboard transcribes with the user's selected Parakeet model when it can,
and otherwise with Apple Speech (`SFSpeechRecognizer`,
`requiresOnDeviceRecognition`). Audio never leaves the iPhone either way.

- **Sharing models.** The keyboard cannot read the app's private model
  folder. `KeyboardSpeechModelSync` clones every downloaded model the keyboard
  can run (Parakeet TDT-CTC 110M, V3, Redux, Phonon 2.5, Parakeet Unified,
  Nemotron 3.5, Parakeet Realtime, Whisper) into the App Group under `KeyboardModels/`.
  Whisper models are shared too (WhisperKit), with their tokenizer copied
  into the same folder, so the keyboard never downloads anything. It lists them
  in `keyboard-models.json`. APFS clones use no extra disk. A model is listed
  only after its copy is complete. The sync runs at launch, in the foreground
  and when downloads change.
- **Only runnable models are offered.** A model whose load fails or ends the
  keyboard is recorded as unsupported for that download. The keyboard's model
  menu then lists only models it can run itself, plus Apple Speech. If the
  app's selection can't run in the keyboard, the chip reads "Apple Speech".
  Without Full Access the keyboard hands off to Muesli, and every model is
  offered. So it is while Muesli runs dictation ("Keep keyboard mic on", or a
  request it is handling): the menu offers app-only models such as Cohere,
  and the chip names the app's model.
- **Choosing the model.** The keyboard loads the model selected in the
  keyboard model catalog. A pick in the keyboard's model menu switches at once
  and loads the new model. The app adopts it the next time it runs, waiting
  if it is busy recording.
- **Memory.** On each appearance the keyboard records its memory limit
  (`phys_footprint + os_proc_available_memory`). `KeyboardParakeetEngine` loads
  the model only if that limit is at least 131 MB and 60 MB are free. It runs on
  the CPU and Neural Engine, never the GPU, and Redux's encoder on the CPU only,
  as in the app. A memory warning unloads it. A load that never finished
  (iOS ended the keyboard) is not retried for that download, so the keyboard
  cannot crash on every open.
- **Compile and load.** Core ML caches compiled models per process, so the app
  cannot compile for the keyboard. The keyboard starts loading when it appears.
  Recording never waits. On Stop, the transcript waits for a load still in
  progress (60 s limit) and the keyboard shows "Preparing <model>…". That wait
  is the one-time compile after install or an app update; later loads come
  from the cache. The wait has a real deadline (`TaskDeadline`), so a stuck
  load falls back to Apple Speech. Past 180 s the keyboard model stops
  buffering, to keep the sample buffer small. If Apple Speech is running, its
  transcript is used. Otherwise the recording stops at 180 s and the model
  transcribes it, as if Stop were tapped. A deliberate unload (memory warning,
  model switch) clears the loading marker, so the crash guard only blocks loads
  cut short by the keyboard being ended. Markers are kept per model, so loading
  another model never erases one. If Apple Speech ends during a model
  recording, it stops counting as a fallback. If the model fails or hears
  nothing, the keyboard waits for Apple Speech's final result. Dismissing the
  keyboard while the model holds the only audio stops the mic but lets the
  model finish, and saves the text to history.
- **Apple Speech.** It streams partials while recording. Its final text is used
  when Parakeet is unavailable, fails or hears nothing. On-device Speech ends
  an utterance after a pause and starts the next result from empty, so
  `InKeyboardTranscriptAccumulator` joins the utterances into one transcript.

The keyboard shows the waveform while recording. Settings → Keyboard → **Show live
transcript** (`muesli.keyboard.inKeyboardDictation.liveTranscript`, off by
default) shows the partial transcript instead. Only the final text is inserted,
after the mirrored filler-word and custom-dictionary settings are applied.
History records the engine that wrote it (for example `parakeet-redux-keyboard`
or `apple-speech-keyboard`). In-keyboard results are never queued for automatic
delivery. The app refreshes that history when a new result arrives and when it
returns to the foreground. Which engine wrote a dictation is an implementation
detail and is not shown in Settings.

Routing on Record:

- Muesli's own mic session is running → existing runtime handoff (no app switch,
  Muesli's local models).
- Otherwise, in-keyboard dictation when available: Full Access, microphone
  permission, the capture page ready, and either the keyboard model or Apple
  Speech (permission and on-device support for the current locale).
- Anything else → existing open-Muesli handoff. Fallback reasons are logged as
  `inline.fallback` in the keyboard diagnostics log.

During in-keyboard capture the keyboard ignores the app's shared dictation
status, so a stale app request cannot be adopted. Dismissing the keyboard
mid-capture releases the microphone and keeps the partial transcript in history
instead of inserting it into a field that is gone.

Device checks before release: first capture after enabling, AirPods route,
phone call interruption, dismissal mid-capture (mic indicator must clear within
~3 s), a locale without on-device support (must fall back), and coexistence with
an active Muesli mic session.
