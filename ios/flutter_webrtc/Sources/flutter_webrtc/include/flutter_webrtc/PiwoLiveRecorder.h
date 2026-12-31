// Piwo (2026-12-30, audio live update 7): a small recorder that only LISTENS to the live's sound (see PiwoLiveRecorder.m).
#import <Foundation/Foundation.h>
#import "AudioProcessingAdapter.h"

NS_ASSUME_NONNULL_BEGIN

/// One listen-only tap (a processor of the plugin's audio processing adapters): it never changes the audio buffer.
@interface PiwoRecorderTap : NSObject <ExternalAudioProcessingDelegate>
@end

@interface PiwoLiveRecorder : NSObject

+ (instancetype)shared;

/// Attached ONCE to the capture post-processing adapter (the microphone, after Apple's echo removal).
@property(nonatomic, readonly) PiwoRecorderTap* micTap;
/// Attached ONCE to the render pre-processing adapter (what the phone plays: every guest, mixed).
@property(nonatomic, readonly) PiwoRecorderTap* playTap;

- (nullable NSDictionary*)startMic:(NSString*)micPath
                            others:(NSString*)othersPath
                             muted:(BOOL)muted
                             error:(NSString* _Nullable* _Nullable)error;
- (NSDictionary*)stop;
/// v1.8.0-pv2.3: the next piece — the current files are finished and these begin, with no sample lost.
- (nullable NSDictionary*)rotateMic:(NSString*)micPath
                             others:(NSString*)othersPath
                              error:(NSString* _Nullable* _Nullable)error;
/// v1.8.0-pv2.3: free bytes where [path] is (what the phone can give an app), -1 when it can't be read.
+ (long long)freeBytesAt:(NSString*)path;
- (NSDictionary*)status;
- (void)setMicMuted:(BOOL)muted;

@end

NS_ASSUME_NONNULL_END
