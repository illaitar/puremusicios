# Local engine reconnection implementation plan

**Goal** — Eliminate the AudioUnit format crash when playback starts on the new engine and verify the fix on Mac.

**Architecture** — Keep playback on the existing LocalEngine actor and retain its custom render unit. Reconfigure the stopped audio graph as a unit when the next track uses a different format. Keep the existing fast path for tracks with the same format.

**Tech stack** — Swift Testing, AVAudioEngine, AudioUnit, Xcode.

## Evidence and scope

Three iPhone crashes in build 31 report the same uncaught Core Audio exception. The original symbols place the exception at the first audio node connection in LocalEngine.configure(for:). Core Audio reports -10868 when initializing the app's plEQ unit. That unit requires the same sample rate and channel count on both buses.

Preserve YouTubeKit 0.4.12, the existing signing setup, the bundle identifier and the installed library. The fix is limited to the audio graph and its regression test.

Start work on source code and tests only after the user explicitly approves this plan. Verification in this phase is Mac-only. iPhone installation and device testing are deferred.

## Execution

- [x] Create the fork and development branch, install the four Swift skills, and keep the YouTubeKit update in a separate commit.
- [x] Receive explicit user approval before changing source code or tests. Approved on 2026-12-18 with Mac-only verification.
- [x] Add a Swift Testing regression in Packages/Player/Tests/PlayerTests/LocalEngineTests.swift. Start a stereo 48 kHz clip, pause, switch to a mono 44.1 kHz clip, and switch back. The unchanged engine terminated with Core Audio error -10868 during the test on Mac.
- [x] Change Packages/Player/Sources/Player/LocalEngine.swift so every format change stops the engine before making the first connection, including when playback is paused. An offline probe confirmed that a paused graph reinitialized the effect with 44.1 kHz input and 48 kHz output and that an explicit stop deferred initialization until both buses matched. The regression and all 222 Player tests passed on Mac.
- [x] Run Crapper and Dryer on changed code and Mutator on the edited audio graph code. Use GPT-6.3 Astra to review the audio graph change and its regression coverage. Record results and baseline findings.
- [x] On Mac, verify the new engine starts playback, advances after a format change, and resumes after a pause. Record the checks in a separate verification commit.

## Code review and checks

- GPT-6.3 Astra reviewed the graph change and the regression. The test observes the first rendered buffer from each track. The same-format path and speed-only changes retain their existing behavior.
- Crapper reported 90.9% line coverage and a CRAP score of 5.0 for the changed method. Unchanged methods elsewhere in the file still score above 10.
- Dryer reported no duplicate candidates in the changed file at the 0.8 threshold.
- Mutator ran two mutations of the format-change condition. The regression caught both. The pre-fix run also separately proved that keeping the old conditional stop reproduces the crash.

## Mac verification

`swift test --package-path Packages/Player --enable-code-coverage` passed 222 tests in 31 suites on 2026-12-18. The Player tests exercised the Mac audio output with the mixer muted.

- `changesTrackFormatAfterPause` rendered stereo 48 kHz, switched to mono 44.1 kHz after a pause, and switched back to stereo after another pause.
- `formatChangeReconnectsAtJoin` advanced to the next track at a different sample rate and played it to completion.
- `pauseSeekResumeKeepPosition` and `changingSpeedKeepsPosition` verified resume and speed changes with playback position preserved.

## Follow-up verification on iPhone

On 2026-12-18, after device verification was authorized, signed build 32 and installed it over build 31 on an iPhone 15 under the same bundle identifier. Confirmed the version with CoreDevice and opened the app through iPhone Mirroring. The library still showed 262 liked tracks.

The user performed two manual switches to another saved track after pausing and reported successful playback without a crash. A device snapshot confirmed the new engine was enabled and the listening journal recorded playback of saved tracks after it was enabled. The crash report list was unchanged from before the update.
