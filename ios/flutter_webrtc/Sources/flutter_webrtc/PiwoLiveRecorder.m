// Piwo (2026-12-30, audio live update 7): a small recorder that only LISTENS to the live's sound, for the live's video.
//
// Two taps are attached ONCE (FlutterWebRTCPlugin's init) as processors of the plugin's own audio processing adapters —
// the ones the peer connection factory already uses: the microphone after Apple's processing (capture post-processing)
// and what the phone plays, every guest mixed (render pre-processing). They read the buffer and never change it, and
// they are never added or removed afterwards. Nothing in the audio session, the live sound or the delay changes.
//
// On the audio thread a tap only copies the samples into a buffer prepared in advance (mono, 16-bit, lock-free
// counters): no allocation, no file, no lock of its own; when the buffer is full the samples are dropped and counted.
// A writer queue empties the buffers into two WAV files every 200 ms: silence while the microphone is muted (on iPhone
// the app's mute only disables the track, the tap could still hear the voice) and where no sound came, so both files
// keep the live's time; the header is brought up to date every second and the file forced to disk every 5 seconds.
#import "PiwoLiveRecorder.h"
#import <mach/mach_time.h>
#import <math.h>
#import <stdatomic.h>
#import <stdio.h>
#import <unistd.h>

#define PIWO_CAP (48000 * 20)  // 20 s of mono samples
#define PIWO_CHUNKS 4096
static const int kPiwoRecorderVersion = 2;  // v1.8.0-pv2.3: rotate + free space

typedef struct {
  int16_t buf[PIWO_CAP];
  uint64_t chunkT[PIWO_CHUNKS];
  int32_t chunkN[PIWO_CHUNKS];
  int32_t chunkRate[PIWO_CHUNKS];
  uint8_t chunkMute[PIWO_CHUNKS];
  _Atomic uint64_t w, cw;  // producer (audio thread): samples, chunks written
  _Atomic uint64_t r, cr;  // consumer (writer): samples, chunks read
  _Atomic uint32_t dropped;
} PiwoRing;

static uint64_t piwoNowNanos(void) {
  static mach_timebase_info_data_t tb;
  if (tb.denom == 0) mach_timebase_info(&tb);
  return mach_absolute_time() * tb.numer / tb.denom;
}

// ---- a mono 16-bit WAV written as it goes --------------------------------------------------------------------------
// v1.8.0-pv2.2 (Nic 2026-12-31, the guest missing from the video): ONE fixed rate for the file; a chunk at another rate
// (the playback side changes rate when a guest comes on stage) is converted, never thrown away.
#define PIWO_OUT_RATE 48000
typedef struct {
  FILE* f;
  uint64_t t0;
  int rate;
  int64_t frames;
  uint64_t lastHeader, lastSync;
  int64_t chunks, converted;
  int lastInRate;
  double carry;  // the fraction of an output sample carried to the next converted chunk
  int gapCount;  // v1.8.0-pv2.3: gaps filled with silence, first 30 noted [atMs, lenMs]
  int64_t gapAt[30], gapLen[30];
} PiwoWav;

static void piwoLe32(uint8_t* h, int o, uint32_t v) {
  h[o] = v & 0xff; h[o + 1] = (v >> 8) & 0xff; h[o + 2] = (v >> 16) & 0xff; h[o + 3] = (v >> 24) & 0xff;
}

static void piwoHeader(PiwoWav* w, BOOL force) {
  if (!w->f) return;
  uint64_t now = piwoNowNanos();
  if (!force && now - w->lastHeader < 1000000000ULL) return;
  w->lastHeader = now;
  uint32_t rate = w->rate > 0 ? (uint32_t)w->rate : PIWO_OUT_RATE;
  uint32_t data = (uint32_t)(w->frames * 2);
  uint8_t h[44] = {0};
  memcpy(h, "RIFF", 4); piwoLe32(h, 4, 36 + data); memcpy(h + 8, "WAVE", 4); memcpy(h + 12, "fmt ", 4);
  piwoLe32(h, 16, 16); h[20] = 1; h[22] = 1; piwoLe32(h, 24, rate); piwoLe32(h, 28, rate * 2); h[32] = 2; h[34] = 16;
  memcpy(h + 36, "data", 4); piwoLe32(h, 40, data);
  long pos = ftell(w->f);
  fseek(w->f, 0, SEEK_SET);
  fwrite(h, 1, 44, w->f);
  fseek(w->f, pos, SEEK_SET);
  fflush(w->f);
  if (force || now - w->lastSync >= 5000000000ULL) {
    w->lastSync = now;
    fsync(fileno(w->f));
  }
}

static void piwoZeros(PiwoWav* w, int64_t count) {
  static const int16_t z[4800] = {0};
  while (count > 0) {
    int64_t k = count < 4800 ? count : 4800;
    fwrite(z, 2, (size_t)k, w->f);
    count -= k;
    w->frames += k;
  }
}

static void piwoDrain(PiwoRing* ring, PiwoWav* w) {
  if (!w->f) return;
  uint64_t end = atomic_load_explicit(&ring->cw, memory_order_acquire);
  uint64_t c = atomic_load_explicit(&ring->cr, memory_order_relaxed);
  uint64_t s = atomic_load_explicit(&ring->r, memory_order_relaxed);
  static int16_t tmp[48000 * 2];
  w->rate = PIWO_OUT_RATE;
  while (c < end) {
    int ci = (int)(c % PIWO_CHUNKS);
    int n = ring->chunkN[ci];
    int rate = ring->chunkRate[ci];
    if (n > 0 && n <= 48000 && rate >= 8000 && rate <= 192000) {
      int out;
      if (rate == w->rate) {
        out = n;
      } else {
        double exact = (double)n * w->rate / rate + w->carry;
        out = (int)floor(exact);
        w->carry = exact - out;
        w->converted++;
        w->lastInRate = rate;
      }
      w->chunks++;
      if (out > 0 && out <= 48000 * 2) {
        // where this chunk starts on the session's clock; more than 250 ms behind → the missing time as silence
        int64_t expected = (int64_t)((double)(ring->chunkT[ci] - w->t0) / 1e9 * w->rate) - out;
        if (expected - w->frames > w->rate / 4) {
          if (w->gapCount < 30) {
            w->gapAt[w->gapCount] = w->frames * 1000 / w->rate;
            w->gapLen[w->gapCount] = (expected - w->frames) * 1000 / w->rate;
            w->gapCount++;
          }
          piwoZeros(w, expected - w->frames);
        }
        BOOL silent = ring->chunkMute[ci] != 0;
        for (int k = 0; k < out; k++) {
          if (silent) { tmp[k] = 0; continue; }
          if (out == n) { tmp[k] = ring->buf[(s + k) % PIWO_CAP]; continue; }
          double pos = (double)k * n / out;
          int i0 = (int)pos;
          int i1 = i0 + 1 < n ? i0 + 1 : n - 1;
          double fr = pos - i0;
          int16_t a = ring->buf[(s + i0) % PIWO_CAP], b = ring->buf[(s + i1) % PIWO_CAP];
          tmp[k] = (int16_t)lrint(a + (b - a) * fr);
        }
        fwrite(tmp, 2, (size_t)out, w->f);
        w->frames += out;
      }
    }
    s += n;
    c++;
    atomic_store_explicit(&ring->r, s, memory_order_release);
    atomic_store_explicit(&ring->cr, c, memory_order_release);
  }
}

// ---- the session -----------------------------------------------------------------------------------------------------
@interface PiwoRecorderSession : NSObject {
 @public
  PiwoRing* mic;
  PiwoRing* play;
  PiwoWav micWav, playWav;
  _Atomic bool muted;
  NSString* micPath;  // v1.8.0-pv2.3: where the free space is read
}
@end
@implementation PiwoRecorderSession
@end

@interface PiwoRecorderTap () {
 @public
  BOOL isMic;
}
@end

@implementation PiwoLiveRecorder {
  dispatch_queue_t _queue;
  dispatch_source_t _timer;
}

static _Atomic(void*) gSession = NULL;  // the running session (read by the taps on the audio threads)

+ (instancetype)shared {
  static PiwoLiveRecorder* s;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ s = [[PiwoLiveRecorder alloc] init]; });
  return s;
}

- (instancetype)init {
  if (self = [super init]) {
    _micTap = [PiwoRecorderTap new];
    _micTap->isMic = YES;
    _playTap = [PiwoRecorderTap new];
    _playTap->isMic = NO;
    _queue = dispatch_queue_create("piwo.live.recorder", DISPATCH_QUEUE_SERIAL);
  }
  return self;
}

static BOOL piwoOpen(PiwoWav* w, NSString* path, uint64_t t0) {
  [[NSFileManager defaultManager] createDirectoryAtPath:[path stringByDeletingLastPathComponent]
                            withIntermediateDirectories:YES attributes:nil error:nil];
  memset(w, 0, sizeof(PiwoWav));
  w->f = fopen(path.fileSystemRepresentation, "wb+");
  if (!w->f) return NO;
  uint8_t blank[44] = {0};
  fwrite(blank, 1, 44, w->f);
  w->t0 = t0;
  return YES;
}

static NSArray* piwoGapList(PiwoWav* w) {
  NSMutableArray* a = [NSMutableArray array];
  for (int i = 0; i < w->gapCount && i < 30; i++) [a addObject:@[ @(w->gapAt[i]), @(w->gapLen[i]) ]];
  return a;
}

- (NSDictionary*)statsOf:(PiwoRecorderSession*)x active:(BOOL)active {
  NSMutableDictionary* m = [@{@"version" : @(kPiwoRecorderVersion), @"active" : @(active)} mutableCopy];
  if (!x) return m;
  m[@"micFrames"] = @(x->micWav.frames);
  m[@"othersFrames"] = @(x->playWav.frames);
  m[@"micRate"] = @(x->micWav.rate);
  m[@"othersRate"] = @(x->playWav.rate);
  // v1.8.0-pv2.2: what came at another rate (converted, never dropped)
  m[@"micConverted"] = @(x->micWav.converted);
  m[@"othersConverted"] = @(x->playWav.converted);
  m[@"othersChunks"] = @(x->playWav.chunks);
  m[@"othersInRate"] = @(x->playWav.lastInRate);
  m[@"micGaps"] = piwoGapList(&x->micWav);
  m[@"othersGaps"] = piwoGapList(&x->playWav);
  m[@"micSamplesIn"] = @(atomic_load(&x->mic->w));
  m[@"othersSamplesIn"] = @(atomic_load(&x->play->w));
  m[@"dropped"] = @(atomic_load(&x->mic->dropped) + atomic_load(&x->play->dropped));
  m[@"muted"] = @(atomic_load(&x->muted));
  if (x->micPath) m[@"freeBytes"] = @([PiwoLiveRecorder freeBytesAt:x->micPath]);
  return m;
}

+ (long long)freeBytesAt:(NSString*)path {
  NSString* p = path;
  NSFileManager* fm = [NSFileManager defaultManager];
  while (p.length > 1 && ![fm fileExistsAtPath:p]) p = [p stringByDeletingLastPathComponent];
  NSURL* url = [NSURL fileURLWithPath:p.length ? p : NSHomeDirectory()];
  if (@available(iOS 11.0, macOS 10.13, *)) {
    NSDictionary* v = [url resourceValuesForKeys:@[ NSURLVolumeAvailableCapacityForImportantUsageKey ] error:nil];
    NSNumber* n = v[NSURLVolumeAvailableCapacityForImportantUsageKey];
    if (n && n.longLongValue > 0) return n.longLongValue;
  }
  NSDictionary* a = [fm attributesOfFileSystemForPath:p error:nil];
  NSNumber* f = a[NSFileSystemFreeSize];
  return f ? f.longLongValue : -1;
}

- (nullable NSDictionary*)rotateMic:(NSString*)micPath
                             others:(NSString*)othersPath
                              error:(NSString* _Nullable* _Nullable)error {
  void* raw = atomic_load_explicit(&gSession, memory_order_acquire);
  if (!raw) {
    if (error) *error = @"not recording";
    return nil;
  }
  PiwoRecorderSession* x = (__bridge PiwoRecorderSession*)raw;
  __block NSDictionary* closed = nil;
  __block NSString* fail = nil;
  dispatch_sync(_queue, ^{
    piwoDrain(x->mic, &x->micWav);
    piwoDrain(x->play, &x->playWav);
    PiwoWav nextMic, nextPlay;
    uint64_t t = piwoNowNanos();
    if (!piwoOpen(&nextMic, micPath, t) || !piwoOpen(&nextPlay, othersPath, t)) {
      if (nextMic.f) fclose(nextMic.f);
      fail = @"cannot open the next files";
      return;
    }
    closed = @{@"version" : @(kPiwoRecorderVersion), @"micFrames" : @(x->micWav.frames), @"othersFrames" : @(x->playWav.frames),
               @"micRate" : @(x->micWav.rate > 0 ? x->micWav.rate : PIWO_OUT_RATE), @"othersRate" : @(x->playWav.rate > 0 ? x->playWav.rate : PIWO_OUT_RATE)};
    piwoHeader(&x->micWav, YES);
    piwoHeader(&x->playWav, YES);
    fclose(x->micWav.f);
    fclose(x->playWav.f);
    x->micWav = nextMic;
    x->playWav = nextPlay;
    x->micPath = micPath;
  });
  if (!closed && error) *error = fail ?: @"failed";
  return closed;
}

- (nullable NSDictionary*)startMic:(NSString*)micPath
                            others:(NSString*)othersPath
                             muted:(BOOL)muted
                             error:(NSString* _Nullable* _Nullable)error {
  [self stop];
  PiwoRecorderSession* x = [PiwoRecorderSession new];
  x->mic = calloc(1, sizeof(PiwoRing));
  x->play = calloc(1, sizeof(PiwoRing));
  atomic_store(&x->muted, muted);
  uint64_t t0 = piwoNowNanos();
  if (!x->mic || !x->play || !piwoOpen(&x->micWav, micPath, t0) || !piwoOpen(&x->playWav, othersPath, t0)) {
    if (error) *error = @"cannot open the recording files";
    if (x->micWav.f) fclose(x->micWav.f);
    if (x->playWav.f) fclose(x->playWav.f);
    free(x->mic);
    free(x->play);
    return nil;
  }
  x->micPath = micPath;
  atomic_store_explicit(&gSession, (__bridge_retained void*)x, memory_order_release);
  _timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _queue);
  dispatch_source_set_timer(_timer, dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC), 200 * NSEC_PER_MSEC, 20 * NSEC_PER_MSEC);
  __weak PiwoRecorderSession* weakX = x;
  dispatch_source_set_event_handler(_timer, ^{
    PiwoRecorderSession* s = weakX;
    if (!s) return;
    piwoDrain(s->mic, &s->micWav);
    piwoDrain(s->play, &s->playWav);
    piwoHeader(&s->micWav, NO);
    piwoHeader(&s->playWav, NO);
  });
  dispatch_resume(_timer);
  return [self statsOf:x active:YES];
}

- (NSDictionary*)stop {
  void* raw = atomic_exchange_explicit(&gSession, NULL, memory_order_acq_rel);
  if (!raw) return [self statsOf:nil active:NO];
  PiwoRecorderSession* x = (__bridge_transfer PiwoRecorderSession*)raw;
  if (_timer) {
    dispatch_source_cancel(_timer);
    _timer = nil;
  }
  usleep(30000);  // a copy already started on an audio thread finishes into its buffer
  __block NSDictionary* stats;
  dispatch_sync(_queue, ^{
    piwoDrain(x->mic, &x->micWav);
    piwoDrain(x->play, &x->playWav);
    piwoHeader(&x->micWav, YES);
    piwoHeader(&x->playWav, YES);
    stats = [self statsOf:x active:NO];
    fclose(x->micWav.f);
    fclose(x->playWav.f);
    x->micWav.f = NULL;
    x->playWav.f = NULL;
  });
  // the session and its buffers are let go a second later (an audio callback that read the session just before it
  // ended is long done by then; the taps never retain it)
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), _queue, ^{
    free(x->mic);
    free(x->play);
    x->mic = NULL;
    x->play = NULL;
  });
  return stats;
}

- (NSDictionary*)status {
  void* raw = atomic_load_explicit(&gSession, memory_order_acquire);
  if (!raw) return [self statsOf:nil active:NO];
  return [self statsOf:(__bridge PiwoRecorderSession*)raw active:YES];
}

- (void)setMicMuted:(BOOL)muted {
  void* raw = atomic_load_explicit(&gSession, memory_order_acquire);
  if (raw) atomic_store(&((__bridge PiwoRecorderSession*)raw)->muted, muted);
}

@end

// ---- the taps (audio threads) ---------------------------------------------------------------------------------------
@implementation PiwoRecorderTap

- (void)audioProcessingInitializeWithSampleRate:(size_t)sampleRateHz channels:(size_t)channels {
}

- (void)audioProcessingRelease {
}

- (void)audioProcessingProcess:(RTC_OBJC_TYPE(RTCAudioBuffer) *)audioBuffer {
  void* raw = atomic_load_explicit(&gSession, memory_order_acquire);
  if (!raw) return;
  // (not retained here: the session is kept alive for a second after it ends, far longer than one 10 ms callback)
  __unsafe_unretained PiwoRecorderSession* x = (__bridge PiwoRecorderSession*)raw;
  PiwoRing* ring = isMic ? x->mic : x->play;
  if (!ring) return;
  const int frames = (int)audioBuffer.frames;
  const int channels = (int)audioBuffer.channels;
  if (frames <= 0 || channels <= 0) return;
  const float* ch0 = [audioBuffer rawBufferForChannel:0];
  const float* ch1 = channels > 1 ? [audioBuffer rawBufferForChannel:1] : NULL;
  if (!ch0) return;
  uint64_t cw = atomic_load_explicit(&ring->cw, memory_order_relaxed);
  uint64_t w = atomic_load_explicit(&ring->w, memory_order_relaxed);
  if (cw - atomic_load_explicit(&ring->cr, memory_order_acquire) >= PIWO_CHUNKS ||
      w + frames - atomic_load_explicit(&ring->r, memory_order_acquire) > PIWO_CAP) {
    atomic_fetch_add(&ring->dropped, 1);
    return;
  }
  uint64_t at = w % PIWO_CAP;
  for (int f = 0; f < frames; f++) {
    float v = ch1 ? (ch0[f] + ch1[f]) * 0.5f : ch0[f];  // (the buffer holds 16-bit-scale values; 2 channels at most mixed)
    if (v > 32767.f) v = 32767.f;
    if (v < -32768.f) v = -32768.f;
    ring->buf[at] = (int16_t)v;
    if (++at == PIWO_CAP) at = 0;
  }
  int ci = (int)(cw % PIWO_CHUNKS);
  ring->chunkT[ci] = piwoNowNanos();
  ring->chunkN[ci] = frames;
  ring->chunkRate[ci] = frames * 100;  // 10 ms buffers
  ring->chunkMute[ci] = (isMic && atomic_load(&x->muted)) ? 1 : 0;
  atomic_store_explicit(&ring->w, w + frames, memory_order_release);
  atomic_store_explicit(&ring->cw, cw + 1, memory_order_release);  // published last
}

@end
