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

- `v1.8.0-pv2.3` (2026-12-31, recorder step 2): `piwoRecorderRotate {mic, others}` switches to new files with no
  sample lost (5-minute pieces compressed during the live), `piwoFreeBytes {path}` and `freeBytes` in the status
  (Android StatFs, iPhone "available for important usage"). Recorder VERSION 2. `micGaps` / `othersGaps` in the
  status: the first 30 places filled with silence, `[atMs, lenMs]`.
  Also (Nic, the guest's volume on stage): `piwoCallVolume {match}` (Android only) — `match: true` sets the CALL volume
  (STREAM_VOICE_CALL, used in call mode on stage) to the media volume's level and keeps the old one; `match: false`
  gives the old one back. `piwoAudioState` (Android + iPhone, diagnostics only): volumes, mode, speaker / Bluetooth,
  output devices (iPhone: outputVolume, category, mode, options, route ports).

- `v1.8.0-pv2.4` (2027-01-01, Nic's test of build 180: the iPhone on stage played through the EARPIECE — measured
  outputs [Receiver], PlayAndRecord, VoiceChat, options 0): iPhone only, `AudioUtils.m` —
  `setAppleAudioConfiguration` and `setSpeakerphoneOnButPreferBluetooth` now also make the configuration WebRTC's own
  (`[RTCAudioSessionConfiguration setWebRTCConfiguration:]`), so WebRTC does not put its default back when its audio
  engine starts (the microphone opening). Probable cause, not measured. Android: nothing.

## What it never does
The RECORDER does not change the audio session, the audio module's settings, what is sent, what is played, or the
delay. Two things outside the recorder do, both asked by Nic: `piwoCallVolume` changes the phone's call VOLUME on
stage (Android, 2026-12-31), and since pv2.4 the iPhone's audio configuration asked for by the app is also kept as
WebRTC's own (2027-01-01: the loudspeaker on stage instead of the earpiece).

## The way back
In the app's dependencies: `flutter_webrtc: 1.8.0` instead of this repository. Piwo's app then hides Record by itself.
