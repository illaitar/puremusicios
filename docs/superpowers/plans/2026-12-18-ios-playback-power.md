# iPhone playback power investigation

The reported case is ordinary playback with the screen locked, present since build 30. The acceptance target is at least 20% lower median CPU time in the reproduced scenario, with comparable device power traces and no playback or download regressions.

## Initial evidence

- The iPhone 15 killed build 31 after 48 CPU seconds in 57.1 elapsed seconds. The two samples were taken with the app outside the foreground. Thermal pressure was recorded as zero in the report.
- The original build 31 binary is unavailable. The matching offsets in the nearby build 32 binary point to the download worker, audio packing, and the loudness meter. This is a lead for the CPU exception. The original symptom during playback with downloads stopped requires its own measurement.
- The device snapshot taken around the build 32 installation contained three active and 429 queued downloads. Starting the app can resume outstanding downloads automatically.
- A local release-optimized benchmark on Mac fed the same 1,000 stereo PCM buffers into the loudness meter three times. Median process CPU time was 0.4279 seconds before the change and 0.1136 seconds for the prototype. Integrated loudness and sample peak matched to nine decimal places on that input.
- Instruments can record a Time Profiler trace of the device. Initial attempts to attach directly to the suspended app failed. The short probe does not establish CPU use during playback.

## Short device trace

The user switched verification to Mac while a 29.17-second iPhone trace was running. The recording was stopped and analyzed locally. Time Profiler attributed 26.009 weighted CPU seconds to the app process, including 23.331 seconds with JavaScriptCore at the top of the stack. The most frequent stack accounted for 17.337 sampled CPU seconds and symbolicated through `BackgroundHandoff.handOffOnce`, the full save resolver, and YouTubeKit 0.4.12's signature solver. The trace used installed debug build 32 and did not verify an empty download queue. It identifies a background hot path without establishing matched device power or idle playback cost.

The handoff, its warm-up, and background URL refresh now use the validated cache or fast resolver. Jobs requiring the JavaScript fallback stay in the normal queue. An already rejected URL is held out of the handoff until the normal save attempt finishes. Stream analysis runs only for eligible upcoming transitions and is cancelled when those transitions are removed. Live cover analysis is scoped to an active cover. Under serious or critical thermal pressure, packing still measures loudness and peak and leaves optional beat and key analysis for later.

## Mac results

| Optimized Mac workload | Before | After |
|---|---:|---:|
| Full remux and loudness scan of a synthetic 180-second stereo Opus file, median of three runs | 0.68578 s CPU | 0.51139 s CPU |
| Peak resident memory of the packing probe, three consecutive runs | 35.69 MiB | 35.56 MiB |

Full packing used 25.4% less CPU. The output CAF matched byte for byte, and duration, integrated loudness, peak, and gain matched. The comparison used the same generated WebM input and Swift release configuration from base commit `e3eb15a` and the optimized implementation.

The standalone optimized Player probe played the packed file through the normal local audio engine on Mac with the mixer muted and no UI, EQ processor, or transfers. Playback advanced in all three consecutive 12-second intervals. Median process CPU was 1.22% of one core, and peak RSS was 26.4 MiB. This is a measurement of the playback engine in isolation.

Package checks on Mac passed 131 Packer tests, 228 Player tests, 47 Analysis and AnalysisStore tests, 427 Sourcing tests, 135 Downloader tests, and 503 Presentation tests. Player included the format switch after pause. Two existing timing tests failed while other builds and audio probes were running. Both passed in isolation, and the complete Player suite passed on the next isolated run.

Scoped Crapper scores were 8.2 for the loudness scan and 7.0 for the transition selector. The resolver and the stream-analysis worker still score 12.0 and 10.1 respectively. Dryer flagged the pre-existing parallel title and identifier accessors in `QueueEntry`. Mutator killed both loudness mutations and both mutations of the background fallback condition.

## iPhone 15 results

The comparison used signed Release builds from `e3eb15a` (32) and `5634866` (33). Identical temporary profiling hooks repeated the same saved Opus track and suspended download activity. Playback snapshots showed that the track advanced while the screen was locked.

| Saved playback while locked | Build 32 | Build 33 |
|---|---:|---:|
| App CPU time in a 60-second Time Profiler window | 0.335 s | 0.324 s |
| Median app CPU time across the three 20-second segments of that window | 0.071 s | 0.088 s |
| iOS thermal state | Nominal | Nominal |

Build 33 had 3.3% lower total sampled CPU time and a higher segment median. The segments came from one recording per build. The 20% target and reduced heating during ordinary locked playback remain unconfirmed. The screen brightness export confirmed 0% for the build 33 window. The build 32 recording had to be recovered from raw trace data after transfer and relied on the observed lock interval.

Power Profiler estimated 9.22 battery percentage points per hour for the entire phone in the build 33 window. The recovered build 32 trace retained CPU and thermal samples, with no system power rows. Separate 65-second checks used battery current and voltage with USB disconnected and Instruments stopped. The mean estimates were 1.23 W for build 32 and 1.04 W and 1.64 W for two build 33 checks. The battery gauge repeated readings between updates, and the measurements include the entire phone. The observed energy measurements give no consistent direction.

Only saved playback with downloads stopped was compared on-device. Streaming, simultaneous downloads, the planned independent repeats, and format changes after pause on build 33 were outside this device run. The optimization of download-related CPU work remains supported by the short build 32 trace and the matched Mac packing benchmark above.
