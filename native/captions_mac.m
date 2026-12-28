#include "captions_mac.h"
#include "shell_mac.h"

#import <AppKit/AppKit.h>
#import <AVFoundation/AVFoundation.h>
#import <Speech/Speech.h>
#include <stdatomic.h>
#include <sys/stdio.h>

static NSMutableArray<NSData *> *cap_results; // Oldest first; used on the main thread only

// Work runs off the main thread, so results hop back before the app reads them.
static void cap_finish(NSDictionary *result) {
    NSData *json = [NSJSONSerialization dataWithJSONObject:result options:0 error:nil];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!cap_results) cap_results = [NSMutableArray array];
        [cap_results addObject:json];
        cbw_shell_send_event(CBW_EV_CAPTIONS);
    });
}

uint64_t cbw_captions_result_len(void) { return cap_results.firstObject.length; }

uint64_t cbw_captions_take_result(uint8_t *out, uint64_t cap) {
    NSData *first = cap_results.firstObject;
    if (!first || first.length > cap) return 0;
    [first getBytes:out length:first.length];
    [cap_results removeObjectAtIndex:0];
    return first.length;
}

static NSString *cap_text(const uint8_t *bytes, uint64_t len) {
    return [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding] ?: @"";
}

@interface CapJob : NSObject {
@public
    atomic_bool cancel;
}
@property NSString *folder, *language;
@property BOOL system;
@end
@implementation CapJob
@end

static CapJob *cap_job; // Main thread

static void cap_answer(CapJob *job, NSDictionary *result) {
    NSMutableDictionary *all = [result mutableCopy];
    all[@"folder"] = job.folder;
    cap_finish(all);
}

static void cap_fail(CapJob *job, NSString *problem, NSString *why) {
    cap_answer(job, @{@"kind": @"failed", @"problem": problem, @"why": why});
}

static NSString *cap_language_name(NSString *identifier) {
    return [[NSLocale localeWithLocaleIdentifier:@"en_US"] localizedStringForLocaleIdentifier:identifier] ?: identifier;
}

static NSString *cap_no_language(NSString *identifier) {
    return [NSString stringWithFormat:@"This Mac cannot turn speech in %@ into text without the internet yet. Add the language "
            @"under System Settings > Keyboard > Dictation, then try again.", cap_language_name(identifier)];
}

#pragma mark - The recognizer

// Words as @{@"from", @"to", @"text"}, in seconds. A newer hearing of a stretch of speech replaces the older one; speech
// that comes after it is added. The recognizer starts its text over after a long pause, so no one result holds it all.
static void cap_merge(NSMutableArray<NSDictionary *> *words, NSArray<NSDictionary *> *fresh) {
    if (!fresh.count) return;
    double start = [fresh[0][@"from"] doubleValue];
    while (words.count && [words.lastObject[@"from"] doubleValue] >= start - 0.05) [words removeLastObject];
    [words addObjectsFromArray:fresh];
}

// Each word of a transcription with the punctuation that follows it.
static NSArray<NSDictionary *> *cap_words(NSString *whole, NSArray<NSValue *> *ranges, NSArray<NSNumber *> *starts,
                                          NSArray<NSNumber *> *lengths) {
    NSMutableArray *words = [NSMutableArray array];
    for (NSUInteger i = 0; i < ranges.count; i++) {
        NSUInteger from = ranges[i].rangeValue.location, to = i + 1 < ranges.count ? ranges[i + 1].rangeValue.location : whole.length;
        if (from >= to || to > whole.length) continue;
        NSString *text = [[whole substringWithRange:NSMakeRange(from, to - from)]
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (text.length) [words addObject:@{@"from": starts[i], @"to": @(starts[i].doubleValue + lengths[i].doubleValue), @"text": text}];
    }
    return words;
}

// What an error of the recognizer means: nil when the piece just had no speech in it.
static NSString *cap_why(NSError *error, NSString *language) {
    NSString *domain = error.domain;
    NSInteger code = error.code;
    if ([domain isEqual:@"kAFAssistantErrorDomain"] && (code == 1110 || code == 203)) return nil;
    if ([domain isEqual:@"kLSRErrorDomain"] && code == 201)
        return @"Dictation is switched off. Turn it on under System Settings > Keyboard > Dictation, then try again.";
    if ([domain isEqual:@"kLSRErrorDomain"] && (code == 102 || code == 300)) return cap_no_language(language);
    return [@"The speech could not be turned into text. " stringByAppendingString:error.localizedDescription ?: @""];
}

static NSArray<NSDictionary *> *cap_heard(SFTranscription *t) {
    NSMutableArray *ranges = [NSMutableArray array], *starts = [NSMutableArray array], *lengths = [NSMutableArray array];
    for (SFTranscriptionSegment *s in t.segments) {
        [ranges addObject:[NSValue valueWithRange:s.substringRange]];
        [starts addObject:@(s.timestamp)];
        [lengths addObject:@(s.duration)];
    }
    return cap_words(t.formattedString, ranges, starts, lengths);
}

// The words of one piece of sound (16 kHz, one channel), in seconds from its start. Nil with `why` set when it failed.
static NSArray<NSDictionary *> *cap_recognize(const float *samples, size_t count, NSString *language, CapJob *job, NSString **why) {
    SFSpeechRecognizer *recognizer = [[SFSpeechRecognizer alloc] initWithLocale:[NSLocale localeWithLocaleIdentifier:language]];
    if (!recognizer.supportsOnDeviceRecognition) {
        *why = cap_no_language(language);
        return nil;
    }
    recognizer.queue = [NSOperationQueue new];
    recognizer.queue.maxConcurrentOperationCount = 1;
    SFSpeechAudioBufferRecognitionRequest *request = [SFSpeechAudioBufferRecognitionRequest new];
    request.requiresOnDeviceRecognition = YES; // Never a server
    request.shouldReportPartialResults = YES;
    request.addsPunctuation = YES;
    request.taskHint = SFSpeechRecognitionTaskHintDictation;
    AVAudioFormat *format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:16000 channels:1];
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:(AVAudioFrameCount)count];
    if (!buffer) {
        *why = @"There is not enough memory to hear this recording.";
        return nil;
    }
    memcpy(buffer.floatChannelData[0], samples, count * sizeof(float));
    buffer.frameLength = (AVAudioFrameCount)count;

    NSMutableArray *words = [NSMutableArray array];
    dispatch_semaphore_t done = dispatch_semaphore_create(0), heard = dispatch_semaphore_create(0);
    __block NSError *failure = nil;
    SFSpeechRecognitionTask *task = [recognizer recognitionTaskWithRequest:request
                                                             resultHandler:^(SFSpeechRecognitionResult *result, NSError *error) {
        @synchronized (words) {
            // Results with metadata close a stretch of speech; the others are still guesses.
            if (result && (result.speechRecognitionMetadata || result.isFinal)) cap_merge(words, cap_heard(result.bestTranscription));
            if (error) failure = error;
        }
        dispatch_semaphore_signal(heard);
        if (error || result.isFinal) dispatch_semaphore_signal(done);
    }];
    [request appendAudioPCMBuffer:buffer];
    [request endAudio];
    int quiet = 0;
    while (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 10))) {
        quiet = dispatch_semaphore_wait(heard, DISPATCH_TIME_NOW) ? quiet + 1 : 0;
        if (atomic_load(&job->cancel) || quiet > 900) {
            [task cancel];
            if (quiet > 900) *why = @"Speech recognition stopped answering. Try again.";
            return nil;
        }
    }
    @synchronized (words) {
        if (failure && !words.count) {
            *why = cap_why(failure, language);
            return *why ? nil : @[];
        }
        return [words copy];
    }
}

static NSArray<NSString *> *cap_on_device(void) {
    NSMutableArray *found = [NSMutableArray array];
    for (NSLocale *locale in SFSpeechRecognizer.supportedLocales) @autoreleasepool {
        if ([[SFSpeechRecognizer alloc] initWithLocale:locale].supportsOnDeviceRecognition) [found addObject:locale.localeIdentifier];
    }
    return found;
}

static SFSpeechRecognizerAuthorizationStatus cap_status(void) { return SFSpeechRecognizer.authorizationStatus; }

static void cap_request(void (^then)(SFSpeechRecognizerAuthorizationStatus)) {
    [SFSpeechRecognizer requestAuthorization:then];
}

// The tests put their own in place of these, so that they never ask for the permission.
static SFSpeechRecognizerAuthorizationStatus (*cap_status_of)(void) = cap_status;
static void (*cap_ask)(void (^)(SFSpeechRecognizerAuthorizationStatus)) = cap_request;
static NSArray<NSDictionary *> *(*cap_hear)(const float *, size_t, NSString *, CapJob *, NSString **) = cap_recognize;
static NSArray<NSString *> *(*cap_offered)(void) = cap_on_device;

#pragma mark - Languages

// The system's own language first (or the nearest to it), then by name.
static NSArray<NSDictionary *> *cap_sorted(NSArray<NSString *> *ids, NSString *preferred) {
    NSString *want = [preferred stringByReplacingOccurrencesOfString:@"_" withString:@"-"];
    NSString *language = [want componentsSeparatedByString:@"-"].firstObject;
    NSArray *named = [ids sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        return [cap_language_name(a) localizedCompare:cap_language_name(b)];
    }];
    NSString *first = nil;
    for (NSString *one in named) {
        NSString *dashed = [one stringByReplacingOccurrencesOfString:@"_" withString:@"-"];
        if ([dashed isEqual:want]) {
            first = one;
            break;
        }
        // Without its own country, the American form of a language is the likeliest to be installed.
        if ([[dashed componentsSeparatedByString:@"-"].firstObject isEqual:language] && (!first || [dashed hasSuffix:@"-US"])) first = one;
    }
    NSMutableArray *out = [NSMutableArray array];
    if (first) [out addObject:@{@"id": first, @"name": cap_language_name(first)}];
    for (NSString *one in named) if (![one isEqual:first]) [out addObject:@{@"id": one, @"name": cap_language_name(one)}];
    return out;
}

void cbw_captions_languages(void) {
    NSString *preferred = NSLocale.preferredLanguages.firstObject ?: @"en-US";
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            cap_finish(@{@"kind": @"languages", @"languages": cap_sorted(cap_offered(), preferred)});
        }
    });
}

#pragma mark - Cutting into pieces

// A recognition has a length it can manage, so the sound is heard in pieces cut where it is quiet.
static const size_t CAP_RATE = 16000, CAP_FRAME = 320; // 20 ms
static const size_t CAP_LEAST = 5 * 16000, CAP_PREFERRED = 20 * 16000, CAP_MOST = 45 * 16000;
static const float CAP_SILENT = 0.005f;

static float cap_peak(const float *s, size_t n) {
    float peak = 0;
    for (size_t i = 0; i < n; i++) peak = MAX(peak, fabsf(s[i]));
    return peak;
}

static int cap_by_size(const void *a, const void *b) {
    float x = *(const float *)a, y = *(const float *)b;
    return x < y ? -1 : x > y;
}

// How many samples the next piece has: up to the middle of the first pause of a second, else at the longest quiet
// between 20 and 45 seconds, else at the quietest moment there. Every sample lands in exactly one piece.
static size_t cap_cut(const float *s, size_t count) {
    size_t n = MIN(count, CAP_MOST) / CAP_FRAME;
    if (n * CAP_FRAME <= CAP_LEAST) return count;
    float *level = malloc(2 * n * sizeof(float)), *sorted = level + n;
    if (!level) return MIN(count, CAP_MOST);
    for (size_t i = 0; i < n; i++) {
        double sum = 0;
        for (size_t j = i * CAP_FRAME; j < (i + 1) * CAP_FRAME; j++) sum += (double)s[j] * s[j];
        level[i] = sorted[i] = (float)sqrt(sum / CAP_FRAME);
    }
    qsort(sorted, n, sizeof(float), cap_by_size);
    float low = sorted[n / 10], high = sorted[n * 95 / 100];
    float quiet = MAX(0.003f, low + 0.08f * (high - low));

    size_t cut = 0;
    for (size_t i = 0, start = 0; i <= n && !cut; i++) { // A long pause
        if (i < n && level[i] < quiet) continue;
        size_t middle = (start + i) / 2 * CAP_FRAME;
        // Not the quiet at the very end of what there is, where nothing follows.
        if (i - start >= 50 && middle >= CAP_LEAST && !(i == n && count <= CAP_MOST)) cut = middle;
        start = i + 1;
    }
    if (!cut && count > CAP_MOST) {
        size_t from = CAP_PREFERRED / CAP_FRAME, longest = 0;
        for (size_t i = from, start = from; i <= n; i++) {
            if (i < n && level[i] < quiet) continue;
            if (i - start >= 8 && i - start > longest) {
                longest = i - start;
                cut = (start + i) / 2 * CAP_FRAME;
            }
            start = i + 1;
        }
        if (!cut) { // Talk without a break: the quietest 60 ms
            float least = INFINITY;
            for (size_t i = from; i + 3 <= n; i++) {
                float sum = level[i] + level[i + 1] + level[i + 2];
                if (sum < least) least = sum, cut = i * CAP_FRAME + CAP_FRAME * 3 / 2;
            }
        }
    }
    free(level);
    return cut ? cut : count;
}

#pragma mark - A job

static AVAssetTrack *cap_track(AVAsset *asset) {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block AVAssetTrack *track = nil;
    [asset loadTracksWithMediaType:AVMediaTypeAudio completionHandler:^(NSArray<AVAssetTrack *> *tracks, __unused NSError *error) {
        track = tracks.firstObject;
        dispatch_semaphore_signal(done);
    }];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    return track;
}

static void cap_run(CapJob *job) {
    NSString *what = job.system ? @"Mac sound" : @"microphone sound";
    if (![cap_offered() containsObject:job.language]) return cap_fail(job, @"", cap_no_language(job.language));
    NSString *path = [job.folder stringByAppendingPathComponent:job.system ? @"system.mov" : @"mic.mov"];
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @YES}];
    AVAssetTrack *track = [NSFileManager.defaultManager fileExistsAtPath:path] ? cap_track(asset) : nil;
    if (!track) return cap_fail(job, @"", [NSString stringWithFormat:@"This recording has no %@.", what]);
    double total = CMTimeGetSeconds(CMTimeRangeGetEnd(track.timeRange));
    AVAssetReader *reader = [AVAssetReader assetReaderWithAsset:asset error:nil];
    AVAssetReaderTrackOutput *out = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:track outputSettings:@{
        AVFormatIDKey: @(kAudioFormatLinearPCM), AVLinearPCMBitDepthKey: @32, AVLinearPCMIsFloatKey: @YES,
        AVLinearPCMIsBigEndianKey: @NO, AVLinearPCMIsNonInterleaved: @NO, AVNumberOfChannelsKey: @1, AVSampleRateKey: @(CAP_RATE)}];
    NSString *unread = [NSString stringWithFormat:@"The %@ of this recording cannot be read.", what];
    if (!reader || ![reader canAddOutput:out]) return cap_fail(job, @"", unread);
    [reader addOutput:out];
    if (![reader startReading]) return cap_fail(job, @"", unread);

    NSMutableData *held = [NSMutableData data]; // Sound not heard yet; it starts at sample `heard` of the recording
    NSMutableArray *words = [NSMutableArray array];
    size_t heard = 0;
    BOOL more = YES, any_sound = NO;
    cap_answer(job, @{@"kind": @"progress", @"done": @0});
    while (more || held.length) @autoreleasepool {
        if (atomic_load(&job->cancel)) break;
        // One second past the longest piece, so that a pause at its end is seen whole.
        while (more && held.length / sizeof(float) < CAP_MOST + CAP_RATE) @autoreleasepool {
            CMSampleBufferRef sample = [out copyNextSampleBuffer];
            if (!sample) {
                more = NO;
                break;
            }
            CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sample);
            size_t bytes = block ? CMBlockBufferGetDataLength(block) : 0;
            double t = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample));
            if (bytes >= sizeof(float) && t > -1 && t < 1e6) {
                NSMutableData *data = [NSMutableData dataWithLength:bytes];
                size_t at = (size_t)llround(MAX(0, t) * CAP_RATE), end = heard + held.length / sizeof(float);
                // A gap in the file is silence, so that later words keep their times.
                if (at > end + CAP_RATE / 100 && at - end < 3600 * CAP_RATE) [held increaseLengthBy:(at - end) * sizeof(float)];
                if (CMBlockBufferCopyDataBytes(block, 0, bytes, data.mutableBytes) == noErr) [held appendData:data];
            }
            CFRelease(sample);
        }
        size_t count = held.length / sizeof(float);
        if (!count) break;
        size_t piece = cap_cut(held.bytes, count);
        if (cap_peak(held.bytes, piece) >= CAP_SILENT) {
            any_sound = YES;
            NSString *why = nil;
            NSArray<NSDictionary *> *found = cap_hear(held.bytes, piece, job.language, job, &why);
            if (atomic_load(&job->cancel)) break;
            if (!found) return cap_fail(job, @"", why ?: @"The speech could not be turned into text.");
            double start = (double)heard / CAP_RATE, long_as = (double)piece / CAP_RATE;
            for (NSDictionary *word in found) {
                double from = MIN(MAX(0, [word[@"from"] doubleValue]), long_as);
                double to = MIN(MAX(from, [word[@"to"] doubleValue]), long_as);
                [words addObject:@{@"from": @(start + from), @"to": @(start + to), @"text": word[@"text"]}];
            }
        }
        [held replaceBytesInRange:NSMakeRange(0, piece * sizeof(float)) withBytes:NULL length:0];
        heard += piece;
        if (total > 0) cap_answer(job, @{@"kind": @"progress", @"done": @(MIN(1, heard / (total * CAP_RATE)))});
    }
    if (atomic_load(&job->cancel)) {
        [reader cancelReading];
        return cap_answer(job, @{@"kind": @"cancelled"});
    }
    if (reader.status == AVAssetReaderStatusFailed) return cap_fail(job, @"", unread);
    if (!any_sound)
        return cap_fail(job, @"", [NSString stringWithFormat:@"The %@ in this recording is silent. %@", what,
                                   job.system ? @"" : @"Check which microphone is picked before you record again."]);
    if (!words.count) return cap_fail(job, @"", @"No speech was found in this recording.");
    cap_answer(job, @{@"kind": @"done", @"words": words});
}

static void cap_allowed(CapJob *job, SFSpeechRecognizerAuthorizationStatus status) {
    if (atomic_load(&job->cancel)) return cap_answer(job, @{@"kind": @"cancelled"});
    if (status != SFSpeechRecognizerAuthorizationStatusAuthorized)
        return cap_fail(job, @"denied", @"macOS does not let this app turn speech into text yet. Open System Settings and turn on "
                        @"Complete Blood Work under Speech Recognition. Your sound stays on this Mac.");
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            id<NSObject> awake = [NSProcessInfo.processInfo beginActivityWithOptions:NSActivityUserInitiated reason:@"Making captions"];
            cap_run(job);
            [NSProcessInfo.processInfo endActivity:awake];
        }
    });
}

void cbw_captions_start(const uint8_t *bytes, uint64_t len) {
    NSDictionary *d = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:bytes length:len] options:0 error:nil];
    if (![d isKindOfClass:NSDictionary.class] || ![d[@"folder"] isKindOfClass:NSString.class] ||
        ![d[@"language"] isKindOfClass:NSString.class]) return;
    cbw_captions_cancel();
    CapJob *job = [CapJob new];
    job.folder = d[@"folder"];
    job.language = d[@"language"];
    job.system = [d[@"system"] isKindOfClass:NSNumber.class] && [d[@"system"] boolValue];
    cap_job = job;
    SFSpeechRecognizerAuthorizationStatus status = cap_status_of();
    if (status != SFSpeechRecognizerAuthorizationStatusNotDetermined) return cap_allowed(job, status);
    // macOS ends an app that asks without saying why in its Info.plist, as a bare program outside the app would.
    if (cap_ask == cap_request && ![NSBundle.mainBundle objectForInfoDictionaryKey:@"NSSpeechRecognitionUsageDescription"])
        return cap_fail(job, @"", @"This copy of the app cannot ask to use speech recognition. Open Complete Blood Work from its app icon.");
    cap_ask(^(SFSpeechRecognizerAuthorizationStatus answer) {
        dispatch_async(dispatch_get_main_queue(), ^{ cap_allowed(job, answer); });
    });
}

void cbw_captions_cancel(void) {
    if (cap_job) atomic_store(&cap_job->cancel, true);
    cap_job = nil;
}

void cbw_captions_open_privacy_settings(void) {
    [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:
        @"x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition"]];
}

#pragma mark - Subtitle files

// Returns the name it was saved under, or nil.
static NSString *cap_write(NSString *wanted, NSData *data) {
    NSString *folder = wanted.stringByDeletingLastPathComponent;
    NSString *temp = [folder stringByAppendingPathComponent:[@".subtitles-" stringByAppendingString:NSUUID.UUID.UUIDString]];
    if (![data writeToFile:temp options:NSDataWritingWithoutOverwriting error:nil]) {
        unlink(temp.fileSystemRepresentation);
        return nil;
    }
    NSString *base = wanted.stringByDeletingPathExtension, *ext = wanted.pathExtension;
    for (int i = 1; i < 1000; i++) {
        NSString *path = i == 1 ? wanted : [NSString stringWithFormat:@"%@ %d.%@", base, i, ext];
        if (renamex_np(temp.fileSystemRepresentation, path.fileSystemRepresentation, RENAME_EXCL) == 0) return path;
        if (errno == ENOTSUP || errno == EINVAL) { // Disks without it, such as some USB sticks
            if (![NSFileManager.defaultManager fileExistsAtPath:path] &&
                rename(temp.fileSystemRepresentation, path.fileSystemRepresentation) == 0) return path;
        } else if (errno != EEXIST) {
            break;
        }
    }
    unlink(temp.fileSystemRepresentation);
    return nil;
}

void cbw_captions_save(const uint8_t *path, uint64_t len, const uint8_t *text, uint64_t text_len) {
    NSString *wanted = cap_text(path, len);
    NSData *data = [NSData dataWithBytes:text length:text_len];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            NSString *saved = wanted.length ? cap_write(wanted, data) : nil;
            if (saved) cap_finish(@{@"kind": @"saved", @"path": saved});
            else cap_finish(@{@"kind": @"unsaved", @"why": @"The subtitles file could not be saved there. Try another folder."});
        }
    });
}
