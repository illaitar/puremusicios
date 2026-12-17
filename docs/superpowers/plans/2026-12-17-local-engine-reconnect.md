# Local engine reconnection implementation plan

**Goal** — Eliminate the AudioUnit format crash when playback starts on the new engine and verify the installed result on the iPhone.

**Architecture** — Keep playback on the existing LocalEngine actor and retain its custom render unit. Reconfigure the stopped audio graph as a unit when the next track uses a different format. Keep the existing fast path for tracks with the same format.

**Tech stack** — Swift Testing, AVAudioEngine, AudioUnit, Xcode, CoreDevice.

## Evidence and scope

Three iPhone crashes in build 31 report the same uncaught Core Audio exception. The original symbols place the exception at the first audio node connection in LocalEngine.configure(for:). Core Audio reports -10868 when initializing the app's plEQ unit. That unit requires the same sample rate and channel count on both buses.

Preserve YouTubeKit 0.4.12, the existing signing setup, the bundle identifier and the installed library. The fix is limited to the audio graph and its regression test.

## Execution

- [ ] Record the fork, development branch and installed Swift skills. Preserve the existing YouTubeKit update as a separate commit.
- [ ] Add a Swift Testing regression in Packages/Player/Tests/PlayerTests/LocalEngineTests.swift. Start a stereo 48 kHz clip, pause, switch to a mono 44.1 kHz clip, and switch back. Verify the new track starts at each step. Run the new test against build 31 sources before changing production code.
- [ ] Change Packages/Player/Sources/Player/LocalEngine.swift so every format change stops the engine before making the first connection, including when playback is paused. An offline probe confirmed that a paused graph reinitialized the effect with 44.1 kHz input and 48 kHz output and that an explicit stop deferred initialization until both buses matched. Run the regression and the Player test suite, then write a detailed fix commit.
- [ ] Run Crapper and Dryer on changed code and Mutator on the edited audio graph code. Record results and baseline findings.
- [ ] Increment the build number, sign and install over build 31 on iPhone. Verify the app launches and playback advances through saved tracks with the new engine. Check for fresh crash reports. Record device results in a separate commit and push the branch to the fork.
