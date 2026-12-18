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
- [ ] Change Packages/Player/Sources/Player/LocalEngine.swift so every format change stops the engine before making the first connection, including when playback is paused. An offline probe confirmed that a paused graph reinitialized the effect with 44.1 kHz input and 48 kHz output and that an explicit stop deferred initialization until both buses matched. Run the regression and the Player test suite, then write a detailed fix commit.
- [ ] Run Crapper and Dryer on changed code and Mutator on the edited audio graph code. Use GPT-6.3 Astra to review the audio graph change and its regression coverage. Record results and baseline findings.
- [ ] On Mac, verify the new engine starts playback, advances after a format change, and resumes after a pause. Record the checks in a separate verification commit.
