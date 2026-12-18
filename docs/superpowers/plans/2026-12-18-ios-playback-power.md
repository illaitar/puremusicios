# iPhone playback power investigation

The reported case is ordinary playback with the screen locked, present since build 30. The acceptance target is at least 20% lower median CPU time in the reproduced scenario, with comparable device power traces and no playback or download regressions.

## Initial evidence

- The iPhone 15 killed build 31 after 48 CPU seconds in 57.1 elapsed seconds. The two samples were taken with the app outside the foreground. Thermal pressure was recorded as zero in the report.
- The original build 31 binary is unavailable. The matching offsets in the nearby build 32 binary point to the download worker, audio packing, and the loudness meter. This is a lead for the CPU exception. The original symptom during playback with downloads stopped requires its own measurement.
- The device snapshot taken around the build 32 installation contained three active and 429 queued downloads. Starting the app can resume outstanding downloads automatically.
- A local release-optimized benchmark on Mac fed the same 1,000 stereo PCM buffers into the loudness meter three times. Median process CPU time was 0.4279 seconds before the change and 0.1136 seconds for the prototype. Integrated loudness and sample peak matched to nine decimal places on that input.
- Instruments can record a Time Profiler trace of the device. Initial attempts to attach directly to the suspended app failed. The short probe does not establish CPU use during playback.

## Verification still required

Record three paired runs on the same iPhone in each scenario with the same playback route and charging state. Begin with a saved track, a locked screen, and downloads stopped. Then test a stream and saved playback during active downloads. Use equivalent optimized builds and verify the power trace, playback continuity, the pause/format-switch regression, and crash reports before installing build 33 as the update.
