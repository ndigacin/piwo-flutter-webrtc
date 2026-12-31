package com.cloudwebrtc.webrtc.record;

import android.os.StatFs;
import android.os.SystemClock;
import android.util.Log;

import org.webrtc.audio.JavaAudioDeviceModule;

import java.io.File;
import java.io.RandomAccessFile;
import java.util.HashMap;
import java.util.Map;

/**
 * Piwo (2026-12-30, audio live update 7): a small recorder that only LISTENS to the live's sound, for the live's video.
 *
 * <p>Two taps are attached ONCE, when the audio module is built (MethodCallHandlerImpl.initialize), to WebRTC's own
 * callbacks: the microphone samples (as recorded) and the samples the phone plays (every guest, mixed). They are never
 * added or removed afterwards, so the audio threads' lists never change while they are read (the reason the plugin's
 * MediaRecorder could crash the app), and nothing is replaced by reflection. Nothing here changes what is sent or played.
 *
 * <p>On the audio thread a tap only copies the samples into a buffer prepared in advance (mono, 16-bit) — no file, no
 * lock, no allocation; when the buffer is full the samples are dropped and counted, never waited for. A writer thread
 * empties the buffers into two WAV files every 200 ms: silence is written while the microphone is muted and where no
 * sound came (no guest yet, a call), so both files keep the live's time; the WAV header is brought up to date every
 * second and the file is forced to disk every 5 seconds, so an app crash loses at most a second or two.
 */
public final class PiwoLiveRecorder {
  private static final String TAG = "PiwoLiveRecorder";
  public static final int VERSION = 2; // v1.8.0-pv2.3: rotate + free space
  public static final PiwoLiveRecorder I = new PiwoLiveRecorder();

  private volatile Session session;

  public final JavaAudioDeviceModule.SamplesReadyCallback micTap = new JavaAudioDeviceModule.SamplesReadyCallback() {
    @Override
    public void onWebRtcAudioRecordSamplesReady(JavaAudioDeviceModule.AudioSamples s) {
      final Session x = session;
      if (x != null) x.mic.push(s.getData(), s.getSampleRate(), s.getChannelCount(), x.micMuted);
    }
  };

  public final JavaAudioDeviceModule.PlaybackSamplesReadyCallback playTap = new JavaAudioDeviceModule.PlaybackSamplesReadyCallback() {
    @Override
    public void onWebRtcAudioTrackSamplesReady(JavaAudioDeviceModule.AudioSamples s) {
      final Session x = session;
      if (x != null) x.play.push(s.getData(), s.getSampleRate(), s.getChannelCount(), false);
    }
  };

  private PiwoLiveRecorder() {}

  /** Starts writing [micPath] and [othersPath] (WAV). A recording already running is stopped first. */
  public synchronized Map<String, Object> start(String micPath, String othersPath, boolean muted) throws Exception {
    stop();
    final Session x = new Session(micPath, othersPath, muted);
    x.begin();
    session = x;
    return x.stats(true);
  }

  public synchronized Map<String, Object> stop() {
    final Session x = session;
    if (x == null) return idle();
    session = null; // no new samples go to it (one already being copied finishes into its own buffer)
    return x.end();
  }

  /** v1.8.0-pv2.3: the next piece — the current files are finished (header, disk) and [micPath] / [othersPath] begin,
   *  with no sample lost between them. Answers the finished piece's figures. */
  public synchronized Map<String, Object> rotate(String micPath, String othersPath) throws Exception {
    final Session x = session;
    if (x == null) throw new IllegalStateException("not recording");
    return x.rotate(micPath, othersPath);
  }

  /** v1.8.0-pv2.3: free bytes where [path] (a file or folder) is; -1 when it can't be read. */
  public static long freeBytes(String path) {
    try {
      File f = new File(path);
      while (f != null && !f.exists()) f = f.getParentFile();
      if (f == null) return -1;
      return new StatFs(f.getPath()).getAvailableBytes();
    } catch (Exception e) {
      return -1;
    }
  }

  public void setMicMuted(boolean muted) {
    final Session x = session;
    if (x != null) x.micMuted = muted;
  }

  public Map<String, Object> status() {
    final Session x = session;
    return x == null ? idle() : x.stats(true);
  }

  private static Map<String, Object> idle() {
    final Map<String, Object> m = new HashMap<>();
    m.put("version", VERSION);
    m.put("active", false);
    return m;
  }

  // ------------------------------------------------------------------------------------------------------------------

  /** One sound: a buffer filled by the audio thread (single producer) and emptied by the writer (single consumer). */
  static final class Ring {
    static final int CAP = 48000 * 20; // 20 s of mono samples
    static final int CHUNKS = 4096;
    final short[] buf = new short[CAP];
    final long[] chunkT = new long[CHUNKS];
    final int[] chunkN = new int[CHUNKS];
    final int[] chunkRate = new int[CHUNKS];
    final boolean[] chunkMute = new boolean[CHUNKS];
    volatile long w, cw; // producer: samples, chunks written
    volatile long r, cr; // consumer: samples, chunks read
    volatile int dropped;

    void push(byte[] data, int rate, int channels, boolean muted) {
      if (data == null || channels <= 0 || rate <= 0) return;
      final int frames = data.length / (2 * channels);
      if (frames <= 0) return;
      final long cwl = cw, wl = w;
      if (cwl - cr >= CHUNKS || wl + frames - r > CAP) {
        dropped++;
        return;
      }
      int at = (int) (wl % CAP);
      for (int f = 0; f < frames; f++) {
        int sum = 0;
        for (int c = 0; c < channels; c++) {
          final int i = (f * channels + c) * 2;
          sum += (short) ((data[i] & 0xff) | (data[i + 1] << 8));
        }
        buf[at] = (short) (sum / channels);
        if (++at == CAP) at = 0;
      }
      final int ci = (int) (cwl % CHUNKS);
      chunkT[ci] = SystemClock.elapsedRealtimeNanos();
      chunkN[ci] = frames;
      chunkRate[ci] = rate;
      chunkMute[ci] = muted;
      w = wl + frames;
      cw = cwl + 1; // published last
    }
  }

  /** A mono 16-bit WAV file written as it goes; [t0] = the session's start, so silence fills where no sound came. */
  static final class Wav {
    /** v1.8.0-pv2.2 (Nic 2026-12-31, the guest missing from the video): ONE fixed rate for the file. */
    static final int OUT_RATE = 48000;
    final RandomAccessFile f;
    final long t0;
    final int rate = OUT_RATE;
    long frames; // written
    long lastHeader, lastSync;
    byte[] tmp = new byte[48000 * 2];
    long chunks, converted; // chunks written; of them, converted from another rate
    int lastInRate;
    double carry; // the fraction of an output sample carried to the next converted chunk
    final java.util.ArrayList<long[]> gaps = new java.util.ArrayList<>(); // v1.8.0-pv2.3: [atMs, lenMs], first 30

    Wav(String path, long t0) throws Exception {
      final File file = new File(path);
      final File dir = file.getParentFile();
      if (dir != null) dir.mkdirs();
      f = new RandomAccessFile(file, "rw");
      f.setLength(0);
      f.write(new byte[44]);
      this.t0 = t0;
    }

    void chunk(short[] buf, long from, int n, int chunkRate, long tNanos, boolean silent) throws Exception {
      if (n <= 0 || chunkRate < 8000 || chunkRate > 192000) return;
      // a chunk at another rate (iPhone: the playback side changes rate when a guest comes on stage) is converted to
      // 48 kHz — before: thrown away, so the guests were missing from the video
      final int out;
      if (chunkRate == rate) {
        out = n;
      } else {
        final double exact = (double) n * rate / chunkRate + carry;
        out = (int) Math.floor(exact);
        carry = exact - out;
        converted++;
        lastInRate = chunkRate;
      }
      chunks++;
      if (out <= 0) return;
      // where this chunk starts on the session's clock; more than 250 ms behind (no guest yet, a call, the phone busy) →
      // the missing time as silence. (A short delay of the audio thread is not a gap: nothing is added for it.)
      final long expected = (long) ((tNanos - t0) / 1e9 * rate) - out;
      if (expected - frames > rate / 4) {
        if (gaps.size() < 30) gaps.add(new long[] {frames * 1000 / rate, (expected - frames) * 1000 / rate});
        zeros(expected - frames);
      }
      ensure(out * 2);
      for (int k = 0; k < out; k++) {
        short v = 0;
        if (!silent) {
          if (out == n) {
            v = buf[(int) ((from + k) % Ring.CAP)];
          } else {
            final double pos = (double) k * n / out;
            final int i0 = (int) pos;
            final int i1 = Math.min(i0 + 1, n - 1);
            final double fr = pos - i0;
            final short a = buf[(int) ((from + i0) % Ring.CAP)], b = buf[(int) ((from + i1) % Ring.CAP)];
            v = (short) Math.round(a + (b - a) * fr);
          }
        }
        tmp[k * 2] = (byte) v;
        tmp[k * 2 + 1] = (byte) (v >> 8);
      }
      f.write(tmp, 0, out * 2);
      frames += out;
    }

    void zeros(long count) throws Exception {
      final byte[] z = new byte[9600];
      long left = count * 2;
      while (left > 0) {
        final int k = (int) Math.min(z.length, left);
        f.write(z, 0, k);
        left -= k;
      }
      frames += count;
    }

    void ensure(int bytes) {
      if (tmp.length < bytes) tmp = new byte[bytes];
    }

    void header(boolean force) throws Exception {
      final long now = SystemClock.elapsedRealtime();
      if (!force && now - lastHeader < 1000) return;
      lastHeader = now;
      final long pos = f.getFilePointer();
      final int r = rate;
      final long data = frames * 2;
      final byte[] h = new byte[44];
      put(h, 0, "RIFF");
      le32(h, 4, 36 + data);
      put(h, 8, "WAVE");
      put(h, 12, "fmt ");
      le32(h, 16, 16);
      h[20] = 1; // PCM
      h[22] = 1; // mono
      le32(h, 24, r);
      le32(h, 28, r * 2L);
      h[32] = 2;
      h[34] = 16;
      put(h, 36, "data");
      le32(h, 40, data);
      f.seek(0);
      f.write(h);
      f.seek(pos);
      if (force || now - lastSync >= 5000) {
        lastSync = now;
        f.getFD().sync();
      }
    }

    void close() {
      try {
        header(true);
      } catch (Exception e) {
        Log.w(TAG, "header", e);
      }
      try {
        f.close();
      } catch (Exception ignored) {
      }
    }

    private static void put(byte[] h, int o, String s) {
      for (int i = 0; i < 4; i++) h[o + i] = (byte) s.charAt(i);
    }

    private static void le32(byte[] h, int o, long v) {
      h[o] = (byte) v;
      h[o + 1] = (byte) (v >> 8);
      h[o + 2] = (byte) (v >> 16);
      h[o + 3] = (byte) (v >> 24);
    }
  }

  final class Session {
    final Ring mic = new Ring(), play = new Ring();
    String micPath, othersPath;
    volatile boolean micMuted;
    volatile boolean running;
    Wav micWav, playWav;
    Thread writer;
    volatile String error;
    final long t0 = SystemClock.elapsedRealtimeNanos();

    Session(String micPath, String othersPath, boolean muted) {
      this.micPath = micPath;
      this.othersPath = othersPath;
      this.micMuted = muted;
    }

    void begin() throws Exception {
      micWav = new Wav(micPath, t0);
      playWav = new Wav(othersPath, t0);
      running = true;
      writer = new Thread(new Runnable() {
        @Override
        public void run() {
          while (running) {
            try {
              Thread.sleep(200);
            } catch (InterruptedException ignored) {
            }
            drainAll(false);
          }
        }
      }, "PiwoLiveRecorder");
      writer.setPriority(Thread.NORM_PRIORITY - 1);
      writer.start();
    }

    synchronized void drainAll(boolean force) {
      try {
        drain(mic, micWav);
        drain(play, playWav);
        micWav.header(force);
        playWav.header(force);
      } catch (Exception e) {
        error = String.valueOf(e);
        Log.w(TAG, "write", e);
      }
    }

    private void drain(Ring ring, Wav wav) throws Exception {
      final long end = ring.cw;
      long c = ring.cr, s = ring.r;
      while (c < end) {
        final int ci = (int) (c % Ring.CHUNKS);
        final int n = ring.chunkN[ci];
        wav.chunk(ring.buf, s, n, ring.chunkRate[ci], ring.chunkT[ci], ring.chunkMute[ci]);
        s += n;
        c++;
        ring.r = s;
        ring.cr = c;
      }
    }

    /** The next piece (see PiwoLiveRecorder.rotate). Runs under the writer's own lock: never in the middle of a write. */
    synchronized Map<String, Object> rotate(String newMic, String newOthers) throws Exception {
      drain(mic, micWav);
      drain(play, playWav);
      final Map<String, Object> m = new HashMap<>();
      m.put("version", VERSION);
      m.put("micFrames", micWav.frames);
      m.put("othersFrames", playWav.frames);
      m.put("micRate", micWav.rate);
      m.put("othersRate", playWav.rate);
      final Wav oldMic = micWav, oldPlay = playWav;
      final long t = SystemClock.elapsedRealtimeNanos();
      final Wav nextMic = new Wav(newMic, t), nextPlay = new Wav(newOthers, t);
      micWav = nextMic;
      playWav = nextPlay;
      oldMic.close();
      oldPlay.close();
      return m;
    }

    Map<String, Object> end() {
      running = false;
      try {
        Thread.sleep(30); // a copy already started on an audio thread finishes into its buffer
      } catch (InterruptedException ignored) {
      }
      try {
        if (writer != null) writer.join(1500);
      } catch (InterruptedException ignored) {
      }
      drainAll(true);
      final Map<String, Object> m = stats(false);
      micWav.close();
      playWav.close();
      return m;
    }

    private java.util.List<java.util.List<Long>> gapList(java.util.List<long[]> g) {
      final java.util.List<java.util.List<Long>> out = new java.util.ArrayList<>();
      for (long[] x : g) out.add(java.util.Arrays.asList(x[0], x[1]));
      return out;
    }

    Map<String, Object> stats(boolean active) {
      final Map<String, Object> m = new HashMap<>();
      m.put("version", VERSION);
      m.put("active", active);
      m.put("micFrames", micWav == null ? 0 : micWav.frames);
      m.put("othersFrames", playWav == null ? 0 : playWav.frames);
      m.put("micRate", micWav == null ? 0 : micWav.rate);
      m.put("othersRate", playWav == null ? 0 : playWav.rate);
      // v1.8.0-pv2.2: what came at another rate (converted, never dropped)
      m.put("micConverted", micWav == null ? 0 : micWav.converted);
      m.put("othersConverted", playWav == null ? 0 : playWav.converted);
      m.put("othersChunks", playWav == null ? 0 : playWav.chunks);
      m.put("othersInRate", playWav == null ? 0 : playWav.lastInRate);
      if (micWav != null) m.put("micGaps", gapList(micWav.gaps));
      if (playWav != null) m.put("othersGaps", gapList(playWav.gaps));
      m.put("micSamplesIn", mic.w);
      m.put("othersSamplesIn", play.w);
      m.put("dropped", mic.dropped + play.dropped);
      m.put("muted", micMuted);
      m.put("freeBytes", freeBytes(micPath));
      if (error != null) m.put("error", error);
      return m;
    }
  }
}
