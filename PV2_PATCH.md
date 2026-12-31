# Piwo patch of flutter_webrtc 1.8.0

This repository is flutter_webrtc **1.8.0** (MIT, unchanged: tag `v1.8.0-orig`) plus one small addition for Piwo's
audio lives: a **listen-only recorder** (tag `v1.8.0-pv2.1`). Nothing else differs from the published package.

## What it adds
- **Android** `record/PiwoLiveRecorder.java`: two taps attached ONCE in `MethodCallHandlerImpl.initialize`, to WebRTC's
  own microphone and playback sample callbacks (`RecordSamplesReadyCallbackAdapter`, `PlaybackSamplesReadyCallbackAdapter`).
  Never added or removed later; no reflection.
- **iOS** `PiwoLiveRecorder.m/.h`: two processors attached ONCE in `FlutterWebRTCPlugin`'s init to the plugin's capture
  post-processing and render pre-processing adapters (the ones the peer connection factory already uses). They read the
  audio buffer and never change it.
- On the audio threads a tap only copies samples into a buffer prepared in advance (mono, 16-bit); a writer thread /
  queue writes two WAV files (microphone, what the phone plays) every 200 ms, fills silence for gaps and while the app
  says the microphone is muted, updates the WAV header every second and forces it to disk every 5 seconds.
- Method channel calls (on `FlutterWebRTC.Method`): `piwoRecorderStart {mic, others, muted}`, `piwoRecorderStop`,
  `piwoRecorderStatus`, `piwoRecorderMute {muted}`. The original package answers "not implemented" to them, so an app
  can tell whether the recorder is there.

## Versions
- `v1.8.0-pv2.1` (2026-12-30): the recorder.
- `v1.8.0-pv2.2` (2026-12-31): the guest's voice was missing from the video on iPhone. Both recorders kept the rate of
  the FIRST sound they got and threw away (uncounted) every later chunk with another rate. Now both files are a fixed
  48 kHz; a chunk at another rate is converted (linear, the fraction carried between chunks: no drift) and counted
  (`micConverted`, `othersConverted`, `othersChunks`, `othersInRate` in the status).

## What it never does
It does not change the audio session, the audio module's settings, what is sent, what is played, or the delay.

## The way back
In the app's dependencies: `flutter_webrtc: 1.8.0` instead of this repository. Piwo's app then hides Record by itself.
