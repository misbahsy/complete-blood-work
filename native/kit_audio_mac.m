#import <Accelerate/Accelerate.h>
#import <AudioToolbox/AudioToolbox.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreText/CoreText.h>
#import <ImageIO/ImageIO.h>
#import <Speech/Speech.h>
#include <libproc.h>
#include <sys/stat.h>
#include "kit_mac.h"

// The blocking forms of these readers are what a one-job helper wants.
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

#define FAIL(...) do { *why = [NSString stringWithFormat:__VA_ARGS__]; return nil; } while (0)
// Frames handled at a time, so that a long file is never all in memory.
#define CHUNK 16384

static double num(NSDictionary *args, NSString *key) { return [args[key] description].doubleValue; }
static NSString *str(NSDictionary *args, NSString *key) { return [args[key] description] ?: @""; }

static NSString *clock_words(double t) {
    long long ms = llround(t * 1000), s = ms / 1000;
    NSString *out = s >= 3600 ? [NSString stringWithFormat:@"%lld:%02lld:%02lld", s / 3600, s / 60 % 60, s % 60]
                              : [NSString stringWithFormat:@"%lld:%02lld", s / 60, s % 60];
    return ms % 1000 ? [out stringByAppendingFormat:@".%02lld", ms % 1000 / 10] : out;
}

static NSString *db_words(double amplitude) { return amplitude > 0 ? [NSString stringWithFormat:@"%.1f dB", 20 * log10(amplitude)] : @"silent"; }

#pragma mark - Reading

// Any sound file, or the sound of a video, as floats with the channels side by side.
@interface CbwSound : NSObject {
@public
    int channels, tracks;
    double rate, length; // `length` is what the file says, in seconds
}
- (size_t)read:(float *)out max:(size_t)frames;
- (BOOL)rewind;
@property BOOL broken;
@end

@implementation CbwSound {
    AVURLAsset *_asset;
    NSArray<AVAssetTrack *> *_tracks;
    AVAssetReader *_reader;
    AVAssetReaderOutput *_out;
    NSMutableData *_held;
    size_t _used;
    BOOL _first;
}

// `channels` and `rate` of 0 keep the file's own, with no more than two channels. `track` 0 mixes all sound tracks.
+ (instancetype)open:(NSString *)path track:(int)track channels:(int)channels rate:(double)rate why:(NSString **)why {
    NSString *name = path.lastPathComponent, *ending = path.pathExtension.lowercaseString;
    if (access(path.fileSystemRepresentation, R_OK) != 0) FAIL(@"\"%@\" could not be opened. It may have been moved.", name);
    if ([@[@"ogg", @"opus", @"webm", @"mkv", @"wma"] containsObject:ending]) FAIL(@"macOS cannot read %@ files, so this app cannot either.", ending.uppercaseString);
    CbwSound *s = [CbwSound new];
    s->_asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @YES}];
    s->_tracks = [s->_asset tracksWithMediaType:AVMediaTypeAudio];
    s->tracks = (int)s->_tracks.count;
    if (!s->tracks) {
        if ([s->_asset tracksWithMediaType:AVMediaTypeVideo].count) FAIL(@"\"%@\" has no sound.", name);
        FAIL(@"\"%@\" is not a sound file this Mac can read.", name);
    }
    if (s->_asset.hasProtectedContent) FAIL(@"\"%@\" is copy protected, so it cannot be changed.", name);
    if (track > s->tracks) FAIL(@"\"%@\" has %d sound track%@.", name, s->tracks, s->tracks == 1 ? @"" : @"s");
    if (track > 0) s->_tracks = @[s->_tracks[track - 1]];
    CMFormatDescriptionRef f = (__bridge CMFormatDescriptionRef)s->_tracks[0].formatDescriptions.firstObject;
    const AudioStreamBasicDescription *was = f ? CMAudioFormatDescriptionGetStreamBasicDescription(f) : NULL;
    if (!was) FAIL(@"\"%@\" is not a sound file this Mac can read.", name);
    s->channels = channels ?: MIN((int)was->mChannelsPerFrame, 2);
    s->rate = rate ?: was->mSampleRate;
    s->length = CMTimeGetSeconds(s->_asset.duration);
    if (![s rewind]) FAIL(@"\"%@\" could not be read. It may be damaged.", name);
    return s;
}

- (BOOL)rewind {
    [_reader cancelReading];
    _reader = [AVAssetReader assetReaderWithAsset:_asset error:nil];
    AudioChannelLayout layout = {.mChannelLayoutTag = channels == 1 ? kAudioChannelLayoutTag_Mono : kAudioChannelLayoutTag_Stereo};
    NSDictionary *wants = @{AVFormatIDKey: @(kAudioFormatLinearPCM), AVSampleRateKey: @(rate), AVNumberOfChannelsKey: @(channels),
        AVChannelLayoutKey: [NSData dataWithBytes:&layout length:sizeof layout], AVLinearPCMBitDepthKey: @32,
        AVLinearPCMIsFloatKey: @YES, AVLinearPCMIsBigEndianKey: @NO, AVLinearPCMIsNonInterleaved: @NO};
    _out = [AVAssetReaderAudioMixOutput assetReaderAudioMixOutputWithAudioTracks:_tracks audioSettings:wants];
    if (!_reader || ![_reader canAddOutput:_out]) return NO;
    [_reader addOutput:_out];
    _held = [NSMutableData data];
    _used = 0;
    _first = YES;
    return [_reader startReading];
}

- (size_t)read:(float *)out max:(size_t)frames {
    size_t got = 0, size = channels * sizeof(float);
    while (got < frames) @autoreleasepool {
        if (_used < _held.length) {
            size_t n = MIN(frames - got, (_held.length - _used) / size);
            memcpy(out + got * channels, (const char *)_held.bytes + _used, n * size);
            _used += n * size;
            got += n;
            continue;
        }
        CMSampleBufferRef s = [_out copyNextSampleBuffer];
        if (!s) {
            if (_reader.status == AVAssetReaderStatusFailed) self.broken = YES;
            break;
        }
        CMBlockBufferRef block = CMSampleBufferGetDataBuffer(s);
        size_t bytes = block ? CMBlockBufferGetDataLength(block) : 0;
        // Sound that begins late in a video begins late here too, so the two stay together.
        double late = _first && bytes ? CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(s)) : 0;
        size_t lead = late > 0.001 && late < 3600 ? (size_t)llround(late * rate) * size : 0;
        if (bytes) _first = NO;
        _held.length = lead + bytes;
        memset(_held.mutableBytes, 0, lead);
        if (bytes) CMBlockBufferCopyDataBytes(block, 0, bytes, (char *)_held.mutableBytes + lead);
        _used = 0;
        CFRelease(s);
    }
    return got;
}
@end

// Reads the rest of the sound, handing over pieces. Returns how many frames there were.
static long long each(CbwSound *sound, double share_from, double share, void (^piece)(const float *x, size_t n)) {
    NSMutableData *room = [NSMutableData dataWithLength:CHUNK * sound->channels * sizeof(float)];
    long long total = 0;
    double expect = MAX(1, sound->length * sound->rate);
    for (size_t n; (n = [sound read:room.mutableBytes max:CHUNK]);) @autoreleasepool {
        piece(room.bytes, n);
        total += n;
        if (share > 0) cbw_kit_progress(share_from + share * MIN(1, total / expect));
    }
    return total;
}

static BOOL sound_ok(CbwSound *s, NSString **why) {
    if (s.broken) *why = @"Part of this file could not be read. It may be damaged.";
    return !s.broken;
}

#pragma mark - Writing

// The kinds of file this Mac can write. There is no MP3 writer in macOS.
static NSString *ending_of(NSString *format) {
    if ([format hasPrefix:@"WAV"]) return @"wav";
    if ([format hasPrefix:@"M4A"]) return @"m4a";
    return format.lowercaseString;
}

@interface CbwWriter : NSObject {
@public
    long long written;
}
@property BOOL broken;
- (void)write:(const float *)x frames:(size_t)n;
- (BOOL)close;
@end

@implementation CbwWriter {
    ExtAudioFileRef _file;
    int _channels;
}

// `heard` is the rate the frames given are played at; when it differs from `rate` they are converted.
+ (instancetype)to:(NSString *)path format:(NSString *)format rate:(double)rate heard:(double)heard channels:(int)channels why:(NSString **)why {
    CbwWriter *w = [CbwWriter new];
    w->_channels = channels;
    NSString *ending = ending_of(format);
    int bits = [format containsString:@"24"] ? 24 : 16;
    AudioStreamBasicDescription file = {.mSampleRate = rate, .mChannelsPerFrame = channels};
    AudioFileTypeID type = kAudioFileWAVEType;
    if ([ending isEqual:@"m4a"]) {
        type = kAudioFileM4AType;
        file.mFormatID = kAudioFormatMPEG4AAC;
        double usual[] = {8000, 11025, 12000, 16000, 22050, 24000, 32000, 44100, 48000};
        file.mSampleRate = 48000;
        for (int i = 8; i >= 0; i--) if (usual[i] >= rate) file.mSampleRate = usual[i];
    } else if ([ending isEqual:@"flac"]) {
        type = kAudioFileFLACType;
        file.mFormatID = kAudioFormatFLAC;
        file.mFormatFlags = bits == 24 ? kAppleLosslessFormatFlag_24BitSourceData : kAppleLosslessFormatFlag_16BitSourceData;
    } else {
        type = [ending isEqual:@"aiff"] ? kAudioFileAIFFType : [ending isEqual:@"caf"] ? kAudioFileCAFType : kAudioFileWAVEType;
        file.mFormatID = kAudioFormatLinearPCM;
        file.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked | (type == kAudioFileAIFFType ? kAudioFormatFlagIsBigEndian : 0);
        file.mBitsPerChannel = bits;
        file.mFramesPerPacket = 1;
        file.mBytesPerFrame = file.mBytesPerPacket = channels * bits / 8;
    }
    AudioChannelLayout layout = {.mChannelLayoutTag = channels == 1 ? kAudioChannelLayoutTag_Mono : kAudioChannelLayoutTag_Stereo};
    AudioStreamBasicDescription ours = {.mSampleRate = heard, .mChannelsPerFrame = channels, .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, .mBitsPerChannel = 32, .mFramesPerPacket = 1,
        .mBytesPerFrame = channels * 4, .mBytesPerPacket = channels * 4};
    OSStatus status = ExtAudioFileCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], type, &file, &layout, kAudioFileFlags_EraseFile, &w->_file);
    if (status == noErr) status = ExtAudioFileSetProperty(w->_file, kExtAudioFileProperty_ClientDataFormat, sizeof ours, &ours);
    if (status != noErr) FAIL(@"A %@ file of this kind could not be created.", ending.uppercaseString);
    return w;
}

- (void)write:(const float *)x frames:(size_t)n {
    for (size_t at = 0; at < n && !self.broken;) {
        UInt32 some = (UInt32)MIN(n - at, CHUNK);
        AudioBufferList list = {.mNumberBuffers = 1, .mBuffers = {{_channels, some * _channels * 4, (void *)(x + at * _channels)}}};
        if (ExtAudioFileWrite(_file, some, &list) != noErr) self.broken = YES;
        at += some;
        written += some;
    }
}

- (BOOL)close {
    if (_file && ExtAudioFileDispose(_file) != noErr) self.broken = YES;
    _file = NULL;
    return !self.broken;
}

- (void)dealloc { [self close]; }
@end

#pragma mark - Saving

static NSString *out_folder(NSString *path, NSString **why) {
    NSString *folder = path.stringByDeletingLastPathComponent;
    if (access(folder.fileSystemRepresentation, W_OK) != 0) FAIL(@"Nothing can be saved next to that file. Copy it to another folder, such as Downloads, and try again.");
    return folder;
}

// What kind of file to make: the one asked for, or one like the original.
static NSString *format_for(NSDictionary *args, NSString *path, NSString **note) {
    NSString *asked = str(args, @"format");
    if (asked.length && ![asked hasPrefix:@"Same"]) return asked;
    NSString *was = path.pathExtension.lowercaseString;
    if ([was isEqual:@"wav"]) return @"WAV";
    if ([@[@"aif", @"aiff"] containsObject:was]) return @"AIFF";
    if ([was isEqual:@"flac"]) return @"FLAC";
    if ([was isEqual:@"caf"]) return @"CAF";
    if ([was isEqual:@"mp3"]) *note = @"macOS cannot write MP3, so this is an M4A file. ";
    return @"M4A";
}

static NSDictionary *finished(CbwWriter *w, NSString *temp, NSString *folder, NSString *name, double rate, NSString *note, NSString **why) {
    if (![w close]) FAIL(@"The sound could not be saved. Check that the disk is not full.");
    NSString *made = cbw_kit_place(temp, folder, name, temp.pathExtension);
    if (!made) FAIL(@"The new file could not be saved. Check that the disk is not full.");
    return @{@"answer": [NSString stringWithFormat:@"Saved, %@ long", clock_words(w->written / rate)], @"files": @[made], @"note": note};
}

// A new file beside `path`, filled by `fill`. Frames are given at `heard` a second.
static NSDictionary *make(NSString *path, NSString *extra, NSString *format, double rate, double heard, int channels, NSString *note,
                          BOOL (^fill)(CbwWriter *w, NSString **why), NSString **why) {
    NSString *folder = out_folder(path, why);
    if (!folder) return nil;
    NSString *temp = cbw_kit_temp(folder, ending_of(format));
    if (!temp) FAIL(@"Nothing can be saved next to that file.");
    CbwWriter *w = [CbwWriter to:temp format:format rate:rate heard:heard channels:channels why:why];
    if (!w || !fill(w, why)) return nil;
    if (w.broken) FAIL(@"The sound could not be saved. Check that the disk is not full.");
    NSString *stem = path.lastPathComponent.stringByDeletingPathExtension;
    return finished(w, temp, folder, extra.length ? [NSString stringWithFormat:@"%@ %@", stem, extra] : stem, heard, note, why);
}

static NSDictionary *with_note(NSDictionary *made, NSString *note) {
    NSMutableDictionary *out = [made mutableCopy];
    out[@"note"] = note;
    return out;
}

#pragma mark - Changing sound

// Cuts, loudness and fades, and the plain change of file type.
static NSDictionary *shape(CbwSound *s, NSString *path, NSString *extra, NSString *format, double gain, double from, double to,
                           double fade_in, double fade_out, NSString *note, NSString **why) {
    long long first = llround(from * s->rate), last = to >= 0 ? llround(to * s->rate) : LLONG_MAX;
    // The end has to be known before the fade out can start.
    if (fade_out > 0 || first > 0) {
        long long total = each(s, 0, 0.3, ^(const float *x, size_t n) { (void)x; (void)n; });
        if (!sound_ok(s, why)) return nil;
        if (first >= total) FAIL(@"The sound is only %@ long, so it cannot start there.", clock_words(total / s->rate));
        last = MIN(last, total);
        if (![s rewind]) FAIL(@"This file could not be read again.");
    }
    if (last <= first) FAIL(@"The end has to be after the start.");
    long long in_frames = llround(fade_in * s->rate), out_frames = llround(fade_out * s->rate);
    int channels = s->channels;
    __block long long at = 0, clipped = 0;
    NSDictionary *made = make(path, extra, format, s->rate, s->rate, channels, note, ^BOOL(CbwWriter *w, NSString **w_why) {
        NSMutableData *room = [NSMutableData dataWithLength:CHUNK * channels * sizeof(float)];
        each(s, 0.3, 0.69, ^(const float *x, size_t n) {
            long long a = MAX(first, at), b = MIN(last, at + (long long)n);
            float *to_write = room.mutableBytes;
            for (long long i = a; i < b; i++) {
                double g = gain;
                if (in_frames && i - first < in_frames) g *= (double)(i - first) / in_frames;
                if (out_frames && last - 1 - i < out_frames) g *= (double)(last - 1 - i) / out_frames;
                for (int c = 0; c < channels; c++) {
                    float v = (float)(x[(i - at) * channels + c] * g);
                    if (fabsf(v) > 1.0001f) clipped++;
                    to_write[(i - a) * channels + c] = v;
                }
            }
            if (b > a) [w write:to_write frames:(size_t)(b - a)];
            at += n;
        });
        return sound_ok(s, w_why);
    }, why);
    if (!made || !clipped || gain <= 1) return made;
    return with_note(made, [note stringByAppendingString:@"Some of the loudest parts are now distorted. Use less, or make the sound as loud as possible instead. "]);
}

static NSDictionary *normalize(CbwSound *s, NSString *path, NSString *format, double target_db, NSString *note, NSString **why) {
    __block float peak = 0;
    int channels = s->channels;
    each(s, 0, 0.3, ^(const float *x, size_t n) {
        float m = 0;
        vDSP_maxmgv(x, 1, &m, n * channels);
        peak = MAX(peak, m);
    });
    if (!sound_ok(s, why)) return nil;
    if (peak < 1e-5) FAIL(@"This file is silent, so there is nothing to make louder.");
    if (![s rewind]) FAIL(@"This file could not be read again.");
    NSString *said = [note stringByAppendingFormat:@"The loudest point was %@; it is now %.1f dB. ", db_words(peak), target_db];
    return shape(s, path, @"normalized", format, pow(10, target_db / 20) / peak, 0, -1, 0, 0, said, why);
}

static NSDictionary *reverse(CbwSound *s, NSString *path, NSString *format, NSString *note, NSString **why) {
    int channels = s->channels;
    NSString *folder = out_folder(path, why);
    if (!folder) return nil;
    // The sound is set down in a plain file first, then picked up from its end.
    NSString *raw = cbw_kit_temp(folder, @"raw");
    FILE *file = raw ? fopen(raw.fileSystemRepresentation, "w+b") : NULL;
    if (!file) FAIL(@"Nothing can be saved next to that file.");
    size_t size = channels * sizeof(float);
    long long total = each(s, 0, 0.5, ^(const float *x, size_t n) { fwrite(x, size, n, file); });
    if (fflush(file) || ferror(file)) { fclose(file); FAIL(@"There is not enough room on the disk."); }
    NSDictionary *made = make(path, @"reversed", format, s->rate, s->rate, channels, note, ^BOOL(CbwWriter *w, NSString **w_why) {
        NSMutableData *room = [NSMutableData dataWithLength:CHUNK * size];
        float *x = room.mutableBytes;
        for (long long end = total; end > 0;) {
            size_t n = (size_t)MIN(end, CHUNK);
            end -= n;
            if (fseeko(file, end * size, SEEK_SET) || fread(x, size, n, file) != n) { *w_why = @"The sound could not be turned around."; return NO; }
            for (size_t i = 0; i < n / 2; i++) for (int c = 0; c < channels; c++) {
                float keep = x[i * channels + c];
                x[i * channels + c] = x[(n - 1 - i) * channels + c];
                x[(n - 1 - i) * channels + c] = keep;
            }
            [w write:x frames:n];
            cbw_kit_progress(0.5 + 0.49 * (total - end) / total);
        }
        return sound_ok(s, w_why);
    }, why);
    fclose(file);
    return made;
}

static NSDictionary *remove_silence(CbwSound *s, NSString *path, NSString *format, double quiet_db, double pause, NSString *note, NSString **why) {
    int channels = s->channels;
    size_t window = MAX(1, (size_t)(s->rate / 100)), size = channels * sizeof(float);
    double limit = pow(10, quiet_db / 20);
    // A little of each pause is kept on both sides, so that words are not clipped.
    size_t keep = (size_t)(MIN(0.1, pause / 2) * s->rate) * size, longest = MAX((size_t)(pause * s->rate) * size, 2 * keep);
    __block long long in = 0, out = 0;
    __block BOOL spoken = NO, long_run = NO;
    // The window being looked at, a pause not yet long enough to cut, and the last bit of one that is.
    NSMutableData *part = [NSMutableData data], *silent = [NSMutableData data], *tail = [NSMutableData data];
    NSDictionary *made = make(path, @"without silence", format, s->rate, s->rate, channels, note, ^BOOL(CbwWriter *w, NSString **w_why) {
        void (^window_done)(void) = ^{
            float peak = 0;
            vDSP_maxmgv(part.bytes, 1, &peak, part.length / sizeof(float));
            if (peak >= limit) {
                NSData *before = long_run ? tail : silent;
                [w write:before.bytes frames:before.length / size];
                [w write:part.bytes frames:part.length / size];
                silent.length = tail.length = 0;
                long_run = NO;
                spoken = YES;
            } else if (long_run) {
                [tail appendData:part];
                if (tail.length > keep) [tail replaceBytesInRange:NSMakeRange(0, tail.length - keep) withBytes:NULL length:0];
            } else {
                [silent appendData:part];
                // Silence before the first sound is cut however short it is.
                if (silent.length > (spoken ? longest : keep)) {
                    long_run = YES;
                    if (spoken) [w write:silent.bytes frames:keep / size];
                    [tail setData:[silent subdataWithRange:NSMakeRange(silent.length - keep, keep)]];
                    silent.length = 0;
                }
            }
            part.length = 0;
        };
        in = each(s, 0, 0.99, ^(const float *x, size_t n) {
            for (size_t at = 0; at < n;) {
                size_t some = MIN(n - at, window - part.length / size);
                [part appendBytes:x + at * channels length:some * size];
                at += some;
                if (part.length == window * size) window_done();
            }
        });
        if (part.length) window_done();
        // What is left is the silence at the end: only its beginning stays.
        if (!long_run && spoken) [w write:silent.bytes frames:MIN(silent.length, keep) / size];
        if (!spoken) { *w_why = @"All of this file is quieter than the level chosen. Choose a lower one, such as -60."; return NO; }
        out = w->written;
        return sound_ok(s, w_why);
    }, why);
    if (!made) return nil;
    return with_note(made, [note stringByAppendingFormat:@"%@ of quiet was taken out. ", clock_words(MAX(0, (in - out) / s->rate))]);
}

static NSDictionary *channel_change(CbwSound *s, NSString *path, NSString *format, NSString *how, NSString *note, NSString **why) {
    int from = s->channels, to = [how hasPrefix:@"Stereo"] || [how hasPrefix:@"Swap"] ? 2 : 1;
    if (from == 1 && ![how hasPrefix:@"Stereo"]) FAIL(@"This file is already mono: it has one channel.");
    if (from == 2 && [how hasPrefix:@"Stereo"]) FAIL(@"This file is already stereo.");
    NSString *extra = [how hasPrefix:@"Stereo"] ? @"stereo" : [how hasPrefix:@"Swap"] ? @"swapped" : [how hasPrefix:@"Left"] ? @"left" : [how hasPrefix:@"Right"] ? @"right" : @"mono";
    int pick = [how hasPrefix:@"Left"] ? 0 : [how hasPrefix:@"Right"] ? 1 : -1;
    return make(path, extra, format, s->rate, s->rate, to, note, ^BOOL(CbwWriter *w, NSString **w_why) {
        NSMutableData *room = [NSMutableData dataWithLength:CHUNK * 2 * sizeof(float)];
        float *y = room.mutableBytes;
        each(s, 0, 0.99, ^(const float *x, size_t n) {
            for (size_t i = 0; i < n; i++) {
                if (to == 2) {
                    y[2 * i] = x[i * from + (from == 2 ? 1 : 0)];
                    y[2 * i + 1] = x[i * from];
                } else y[i] = pick >= 0 ? x[2 * i + pick] : (x[2 * i] + x[2 * i + 1]) / 2;
            }
            [w write:y frames:n];
        });
        return sound_ok(s, w_why);
    }, why);
}

// Faster or slower at the same pitch, or higher or lower at the same length.
static NSDictionary *stretch(CbwSound *s, NSString *path, NSString *extra, NSString *format, double speed, double semitones, NSString *note, NSString **why) {
    int channels = s->channels;
    double rate = s->rate;
    long long total = each(s, 0, 0.2, ^(const float *x, size_t n) { (void)x; (void)n; });
    if (!sound_ok(s, why)) return nil;
    if (![s rewind]) FAIL(@"This file could not be read again.");
    AVAudioFormat *form = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:rate channels:channels];
    AVAudioEngine *engine = [AVAudioEngine new];
    NSMutableData *room = [NSMutableData dataWithLength:CHUNK * channels * sizeof(float)];
    AVAudioSourceNode *source = [[AVAudioSourceNode alloc] initWithFormat:form renderBlock:^OSStatus(BOOL *silence, const AudioTimeStamp *when, AVAudioFrameCount frames, AudioBufferList *out) {
        (void)silence; (void)when;
        float *x = room.mutableBytes;
        for (AVAudioFrameCount at = 0; at < frames;) {
            AVAudioFrameCount some = MIN(frames - at, (AVAudioFrameCount)CHUNK);
            size_t got = [s read:x max:some];
            for (int c = 0; c < channels; c++) {
                float *to = (float *)out->mBuffers[c].mData + at;
                for (AVAudioFrameCount i = 0; i < some; i++) to[i] = i < got ? x[i * channels + c] : 0;
            }
            at += some;
        }
        return noErr;
    }];
    AVAudioUnitTimePitch *change = [AVAudioUnitTimePitch new];
    change.rate = (float)speed;
    change.pitch = (float)(semitones * 100);
    change.overlap = 16;
    [engine attachNode:source];
    [engine attachNode:change];
    [engine connect:source to:change format:form];
    [engine connect:change to:engine.mainMixerNode format:form];
    NSError *error = nil;
    // Offline: the sound is worked out, not played.
    if (![engine enableManualRenderingMode:AVAudioEngineManualRenderingModeOffline format:form maximumFrameCount:4096 error:&error] || ![engine startAndReturnError:&error])
        FAIL(@"The sound could not be changed on this Mac.");
    long long want = llround(total / speed), wait = llround(change.AUAudioUnit.latency * rate);
    NSDictionary *made = make(path, extra, format, rate, rate, channels, note, ^BOOL(CbwWriter *w, NSString **w_why) {
        AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:form frameCapacity:4096];
        NSMutableData *mixed = [NSMutableData dataWithLength:4096 * channels * sizeof(float)];
        float *y = mixed.mutableBytes;
        long long skip = wait, done = 0;
        while (done < want) @autoreleasepool {
            NSError *e = nil;
            if ([engine renderOffline:4096 toBuffer:buffer error:&e] != AVAudioEngineManualRenderingStatusSuccess || !buffer.frameLength) {
                *w_why = @"The sound could not be changed.";
                return NO;
            }
            long long n = buffer.frameLength, from = MIN(skip, n);
            skip -= from;
            long long some = MIN(n - from, want - done);
            for (int c = 0; c < channels; c++)
                for (long long i = 0; i < some; i++) y[i * channels + c] = buffer.floatChannelData[c][from + i];
            [w write:y frames:(size_t)some];
            done += some;
            cbw_kit_progress(0.2 + 0.79 * done / MAX(1, want));
        }
        return sound_ok(s, w_why);
    }, why);
    [engine stop];
    return made;
}

static NSDictionary *join(NSDictionary *args, NSString **why) {
    NSArray<NSString *> *paths = [str(args, @"files") componentsSeparatedByString:@"\n"];
    if (paths.count < 2) FAIL(@"Choose at least two files to join.");
    double gap = num(args, @"gap"), cross = num(args, @"crossfade");
    if (gap > 0 && cross > 0) FAIL(@"Choose a gap or a crossfade, not both.");
    double rate = 0;
    int channels = 1;
    for (NSString *path in paths) {
        CbwSound *s = [CbwSound open:path track:0 channels:0 rate:0 why:why];
        if (!s) return nil;
        if (!rate) rate = s->rate;
        channels = MAX(channels, s->channels);
        if (cross > 0 && s->length < cross * 2) FAIL(@"\"%@\" is too short for a crossfade of %g seconds.", path.lastPathComponent, cross);
    }
    NSString *note = @"", *format = format_for(args, paths[0], &note);
    size_t size = channels * sizeof(float), over = (size_t)llround(cross * rate) * size;
    return make(paths[0], @"joined", format, rate, rate, channels, note, ^BOOL(CbwWriter *w, NSString **w_why) {
        NSMutableData *kept = [NSMutableData data]; // The end of the last one, waiting for the start of the next
        NSString *problem = nil; // Outlives each file's pool, which would free a message made inside it
        for (NSUInteger f = 0; f < paths.count && !problem; f++) @autoreleasepool {
            NSString *said = nil;
            CbwSound *s = [CbwSound open:paths[f] track:0 channels:channels rate:rate why:&said];
            if (!s) { problem = said; break; }
            if (f && gap > 0) {
                NSMutableData *quiet = [NSMutableData dataWithLength:CHUNK * size];
                for (long long left = llround(gap * rate); left > 0; left -= CHUNK) [w write:quiet.bytes frames:(size_t)MIN(left, CHUNK)];
            }
            NSData *before = [kept copy];
            kept.length = 0;
            NSMutableData *head = [NSMutableData data];
            __block BOOL mixed = before.length == 0;
            void (^pass)(const void *, size_t) = ^(const void *bytes, size_t length) {
                [kept appendBytes:bytes length:length];
                size_t spare = f + 1 < paths.count ? over : 0;
                if (kept.length > spare) {
                    [w write:kept.bytes frames:(kept.length - spare) / size];
                    [kept replaceBytesInRange:NSMakeRange(0, kept.length - spare) withBytes:NULL length:0];
                }
            };
            void (^blend)(void) = ^{
                size_t n = before.length / size, m = head.length / size;
                const float *a = before.bytes;
                float *b = head.mutableBytes;
                // Equal power, so that the middle of the fade is not quieter.
                for (size_t i = 0; i < n && i < m; i++) {
                    double t = (i + 0.5) / n;
                    for (int c = 0; c < channels; c++) b[i * channels + c] = (float)(b[i * channels + c] * sin(t * M_PI_2) + a[i * channels + c] * cos(t * M_PI_2));
                }
                if (m < n) [head appendData:[before subdataWithRange:NSMakeRange(m * size, (n - m) * size)]];
                mixed = YES;
                pass(head.bytes, head.length);
            };
            each(s, (double)f / paths.count, 0.99 / paths.count, ^(const float *x, size_t n) {
                if (mixed) return pass(x, n * size);
                [head appendBytes:x length:n * size];
                if (head.length >= before.length) blend();
            });
            if (!mixed) blend();
            if (!sound_ok(s, &said)) problem = said;
        }
        if (problem) { *w_why = problem; return NO; }
        [w write:kept.bytes frames:kept.length / size];
        return YES;
    }, why);
}

#pragma mark - Looking at sound

static NSDictionary *details(NSString *path, NSString **why) {
    CbwSound *s = [CbwSound open:path track:0 channels:0 rate:0 why:why];
    if (!s) return nil;
    NSMutableArray *rows = [NSMutableArray array];
    void (^row)(NSString *, NSString *) = ^(NSString *label, NSString *value) { [rows addObject:@{@"label": label, @"value": value}]; };
    __block float peak = 0;
    __block double squares = 0;
    int channels = s->channels;
    long long total = each(s, 0, 0.99, ^(const float *x, size_t n) {
        float m = 0, sum = 0;
        vDSP_maxmgv(x, 1, &m, n * channels);
        vDSP_svesq(x, 1, &sum, n * channels);
        peak = MAX(peak, m);
        squares += sum;
    });
    if (!sound_ok(s, why)) return nil;
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:nil];
    AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeAudio].firstObject;
    CMFormatDescriptionRef f = (__bridge CMFormatDescriptionRef)track.formatDescriptions.firstObject;
    const AudioStreamBasicDescription *a = f ? CMAudioFormatDescriptionGetStreamBasicDescription(f) : NULL;
    NSString *kind = @"Other";
    int bits = 0;
    if (a) {
        switch (a->mFormatID) {
            case kAudioFormatLinearPCM: kind = a->mFormatFlags & kAudioFormatFlagIsFloat ? @"Uncompressed, floating point" : @"Uncompressed"; bits = a->mBitsPerChannel; break;
            case kAudioFormatMPEG4AAC: case kAudioFormatMPEG4AAC_HE: kind = @"AAC"; break;
            case kAudioFormatMPEGLayer3: kind = @"MP3"; break;
            case kAudioFormatFLAC: kind = @"FLAC (no loss)"; break;
            case kAudioFormatAppleLossless: kind = @"Apple Lossless"; break;
            case kAudioFormatOpus: kind = @"Opus"; break;
        }
        if (a->mFormatID == kAudioFormatFLAC || a->mFormatID == kAudioFormatAppleLossless) {
            int depth[] = {0, 16, 20, 24, 32};
            bits = depth[a->mFormatFlags < 5 ? a->mFormatFlags : 0];
        }
    }
    double seconds = total / s->rate;
    row(@"Length", clock_words(seconds));
    row(@"Format", kind);
    row(@"Sample rate", [NSString stringWithFormat:@"%g kHz", (a ? a->mSampleRate : s->rate) / 1000]);
    int was = a ? (int)a->mChannelsPerFrame : channels;
    row(@"Channels", was == 1 ? @"1 (mono)" : was == 2 ? @"2 (stereo)" : [NSString stringWithFormat:@"%d", was]);
    if (bits) row(@"Bits", [NSString stringWithFormat:@"%d", bits]);
    if (s->tracks > 1) row(@"Sound tracks", [NSString stringWithFormat:@"%d", s->tracks]);
    row(@"Loudest point", db_words(peak));
    row(@"Average level", db_words(total ? sqrt(squares / (total * channels)) : 0));
    unsigned long long bytes = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil].fileSize;
    row(@"File size", [NSByteCountFormatter stringFromByteCount:(long long)bytes countStyle:NSByteCountFormatterCountStyleFile]);
    if (track.estimatedDataRate > 0) row(@"Data rate", [NSString stringWithFormat:@"%.0f kbit a second", track.estimatedDataRate / 1000]);
    NSDictionary *names = @{AVMetadataCommonKeyTitle: @"Title", AVMetadataCommonKeyArtist: @"Artist", AVMetadataCommonKeyAlbumName: @"Album",
        AVMetadataCommonKeyCreationDate: @"Made on", AVMetadataCommonKeySoftware: @"Made with"};
    for (AVMetadataItem *item in asset.commonMetadata) {
        NSString *key = item.commonKey, *value = item.stringValue;
        if (key && names[key] && value.length) row(names[key], value);
    }
    return @{@"answer": [NSString stringWithFormat:@"%@, %@", clock_words(seconds), kind], @"rows": rows};
}

static void label(CGContextRef c, NSString *words, double x, double y, double size) {
    CTFontRef font = CTFontCreateUIFontForLanguage(kCTFontUIFontSystem, size, NULL);
    CGColorRef white = CGColorCreateSRGB(0.85, 0.85, 0.88, 1);
    NSAttributedString *text = [[NSAttributedString alloc] initWithString:words attributes:@{
        (id)kCTFontAttributeName: (__bridge id)font, (id)kCTForegroundColorAttributeName: (__bridge id)white}];
    CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)text);
    CGContextSetTextPosition(c, x, y);
    CTLineDraw(line, c);
    CFRelease(line);
    CFRelease(font);
    CGColorRelease(white);
}

static CGContextRef new_canvas(size_t w, size_t h) {
    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef c = CGBitmapContextCreate(NULL, w, h, 8, w * 4, srgb, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
    CGColorSpaceRelease(srgb);
    CGContextSetRGBFillColor(c, 0.08, 0.08, 0.1, 1);
    CGContextFillRect(c, CGRectMake(0, 0, w, h));
    return c;
}

// Saves the picture and releases the canvas.
static NSDictionary *save_picture(CGContextRef c, NSString *path, NSString *extra, NSString **why) {
    NSString *folder = out_folder(path, why);
    // ImageIO puts a scratch file next to what it writes, so it gets a folder that a cancelled job removes whole.
    NSString *room = folder ? cbw_kit_temp(folder, @"d") : nil;
    NSString *temp = room && !mkdir(room.fileSystemRepresentation, 0755) ? [room stringByAppendingPathComponent:@"new.png"] : nil;
    CGImageRef image = CGBitmapContextCreateImage(c);
    CGContextRelease(c);
    BOOL ok = NO;
    if (temp) {
        CGImageDestinationRef to = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:temp], CFSTR("public.png"), 1, NULL);
        if (to) {
            CGImageDestinationAddImage(to, image, NULL);
            ok = CGImageDestinationFinalize(to);
            CFRelease(to);
        }
    }
    CGImageRelease(image);
    NSString *made = ok ? cbw_kit_place(temp, folder, [NSString stringWithFormat:@"%@ %@", path.lastPathComponent.stringByDeletingPathExtension, extra], @"png") : nil;
    if (!made) FAIL(@"The picture could not be saved.");
    return @{@"answer": @"Saved", @"files": @[made]};
}

static NSDictionary *waveform(CbwSound *s, NSString *path, NSString **why) {
    int channels = s->channels;
    long long total = each(s, 0, 0.4, ^(const float *x, size_t n) { (void)x; (void)n; });
    if (!total || ![s rewind]) FAIL(@"There is no sound in this file.");
    enum { W = 1600, H = 500 };
    NSMutableData *lows = [NSMutableData dataWithLength:W * 2 * sizeof(float)], *highs = [NSMutableData dataWithLength:W * 2 * sizeof(float)];
    float *low = lows.mutableBytes, *high = highs.mutableBytes;
    __block long long at = 0;
    each(s, 0.4, 0.55, ^(const float *x, size_t n) {
        for (size_t i = 0; i < n; i++, at++) {
            int col = (int)MIN(W - 1, at * W / total);
            for (int c = 0; c < channels; c++) {
                float v = x[i * channels + c];
                low[c * W + col] = MIN(low[c * W + col], v);
                high[c * W + col] = MAX(high[c * W + col], v);
            }
        }
    });
    if (!sound_ok(s, why)) return nil;
    CGContextRef c = new_canvas(W, H);
    double lane = (double)H / channels;
    for (int ch = 0; ch < channels; ch++) {
        double middle = H - lane * (ch + 0.5);
        CGContextSetRGBFillColor(c, 0.35, 0.35, 0.4, 1);
        CGContextFillRect(c, CGRectMake(0, middle - 0.5, W, 1));
        CGContextSetRGBFillColor(c, 0.62, 0.45, 0.95, 1);
        for (int x = 0; x < W; x++) {
            double a = MAX(-1, low[ch * W + x]) * lane * 0.46, b = MIN(1, high[ch * W + x]) * lane * 0.46;
            if (b - a > 0.3) CGContextFillRect(c, CGRectMake(x, middle + a, 1, b - a));
        }
    }
    label(c, clock_words(total / s->rate), W - 90, 10, 18);
    return save_picture(c, path, @"waveform", why);
}

static NSString *note_name(double hz) {
    NSArray *names = @[@"C", @"C#", @"D", @"D#", @"E", @"F", @"F#", @"G", @"G#", @"A", @"A#", @"B"];
    int midi = (int)lround(69 + 12 * log2(hz / 440));
    return midi < 12 ? @"" : [NSString stringWithFormat:@"%@%d", names[midi % 12], midi / 12 - 1];
}

static NSDictionary *spectrogram(CbwSound *s, NSString *path, NSString **why) {
    long long total = each(s, 0, 0.3, ^(const float *x, size_t n) { (void)x; (void)n; });
    if (!total || ![s rewind]) FAIL(@"There is no sound in this file.");
    enum { W = 1600, H = 600, LOG = 13, N = 1 << LOG, HALF = N / 2 };
    FFTSetup setup = vDSP_create_fftsetup(LOG, kFFTRadix2);
    double rate = s->rate, step = (double)total / W, top = rate / 2, bottom = 30;
    // Each column of the picture covers `step` frames, looked at often enough that none are missed.
    int hops = (int)MAX(1, ceil(step / (N / 2)));
    NSMutableData *room = [NSMutableData dataWithLength:(N * 3 + HALF * 4) * sizeof(float)];
    float *window = room.mutableBytes, *ring = window + N, *piece = ring + N, *real = piece + N, *imag = real + HALF,
          *power = imag + HALF, *column = power + HALF;
    NSMutableData *sums = [NSMutableData dataWithLength:HALF * sizeof(double)];
    double *all = sums.mutableBytes;
    vDSP_hann_window(window, N, vDSP_HANN_NORM);
    CGContextRef c = new_canvas(W, H);
    uint8_t *pixels = CGBitmapContextGetData(c);
    __block long long at = 0;
    __block int col = 0, hop = 0;
    void (^look)(void) = ^{
        // `ring` holds the last N frames; the oldest is at `at`.
        for (int i = 0; i < N; i++) piece[i] = ring[(at + i) % N] * window[i];
        DSPSplitComplex split = {real, imag};
        vDSP_ctoz((const DSPComplex *)piece, 2, &split, 1, HALF);
        vDSP_fft_zrip(setup, &split, 1, LOG, kFFTDirection_Forward);
        imag[0] = 0;
        vDSP_zvmags(&split, 1, power, 1, HALF);
        for (int i = 0; i < HALF; i++) { column[i] = MAX(column[i], power[i]); all[i] += power[i]; }
        if (++hop < hops) return;
        hop = 0;
        for (int y = 0; y < H && col < W; y++) {
            double f0 = bottom * pow(top / bottom, (double)y / H), f1 = bottom * pow(top / bottom, (double)(y + 1) / H);
            int a = MIN(HALF - 1, (int)(f0 / rate * N)), b = MIN(HALF, MAX(a + 1, (int)(f1 / rate * N)));
            float m = 0;
            for (int i = a; i < b; i++) m = MAX(m, column[i]);
            // Full scale is near 0 dB; anything 100 dB below it is black.
            double db = 10 * log10(m / ((double)N * N) + 1e-20), v = MAX(0, MIN(1, (db + 100) / 100));
            uint8_t *p = pixels + (size_t)(H - 1 - y) * W * 4 + (size_t)col * 4;
            p[0] = (uint8_t)(255 * MIN(1, v * 1.8));
            p[1] = (uint8_t)(255 * MIN(1, MAX(0, v * 1.6 - 0.6)));
            p[2] = (uint8_t)(255 * (v < 0.5 ? v * 1.4 : MIN(1, MAX(0.1, 1.4 - v * 1.4) + MAX(0, v - 0.8) * 3)));
        }
        col++;
        memset(column, 0, HALF * sizeof(float));
    };
    int channels = s->channels;
    double every = step / hops;
    __block double next = every;
    each(s, 0.3, 0.65, ^(const float *x, size_t n) {
        for (size_t i = 0; i < n; i++) {
            float sum = 0;
            for (int ch = 0; ch < channels; ch++) sum += x[i * channels + ch];
            ring[at % N] = sum / channels;
            at++;
            while (at >= next) { look(); next += every; }
        }
    });
    int loudest = 1;
    for (int i = 2; i < HALF - 1; i++) if (all[i] > all[loudest]) loudest = i;
    double hz = 0;
    if (all[loudest] > 1e-9) {
        double l = log(all[loudest - 1] + 1e-30), m = log(all[loudest] + 1e-30), r = log(all[loudest + 1] + 1e-30);
        hz = (loudest + 0.5 * (l - r) / (l - 2 * m + r)) * rate / N;
    }
    double marks[] = {100, 500, 1000, 5000, 10000, 20000};
    for (int i = 0; i < 6 && marks[i] < top; i++) {
        double y = H * log(marks[i] / bottom) / log(top / bottom);
        CGContextSetRGBFillColor(c, 1, 1, 1, 0.25);
        CGContextFillRect(c, CGRectMake(0, y, 12, 1));
        label(c, marks[i] >= 1000 ? [NSString stringWithFormat:@"%g kHz", marks[i] / 1000] : [NSString stringWithFormat:@"%g Hz", marks[i]], 16, y - 5, 14);
    }
    label(c, clock_words(total / rate), W - 90, 8, 16);
    vDSP_destroy_fftsetup(setup);
    if (!sound_ok(s, why)) { CGContextRelease(c); return nil; }
    NSDictionary *made = save_picture(c, path, @"spectrogram", why);
    if (!made) return nil;
    NSMutableDictionary *out = [made mutableCopy];
    out[@"answer"] = hz > 0 ? [NSString stringWithFormat:@"Strongest pitch: %.1f Hz %@", hz, note_name(hz)] : @"This file is silent";
    out[@"note"] = @"Time runs to the right, low sounds are at the bottom and bright parts are louder.";
    return out;
}

#pragma mark - Making sounds

static NSString *chosen_folder(NSDictionary *args, NSString **why) {
    NSString *folder = str(args, @"folder");
    if (!folder.length) folder = NSSearchPathForDirectoriesInDomains(NSDownloadsDirectory, NSUserDomainMask, YES).firstObject;
    BOOL is_folder = NO;
    if (![NSFileManager.defaultManager fileExistsAtPath:folder isDirectory:&is_folder] || !is_folder || access(folder.fileSystemRepresentation, W_OK) != 0)
        FAIL(@"Nothing can be saved in that folder. Choose another one.");
    return folder;
}

// Smooths the jump of a square or saw wave, which would otherwise ring at wrong pitches.
static double blep(double t, double dt) {
    if (t < dt) { t /= dt; return t + t - t * t - 1; }
    if (t > 1 - dt) { t = (t - 1) / dt; return t * t + t + t + 1; }
    return 0;
}

static uint64_t next_random(uint64_t *seed) {
    *seed ^= *seed << 13;
    *seed ^= *seed >> 7;
    *seed ^= *seed << 17;
    return *seed;
}

// The longest sound that is made: three hours, which still fits in a WAV file at 24 bits.
#define LONGEST (3 * 3600 * 48000LL)

static BOOL within(double v, double low, double high) { return isfinite(v) && v >= low && v <= high; }

// Writes `frames` frames that `at` works out one by one.
static NSDictionary *generate(NSDictionary *args, NSString *name, int channels, long long frames, void (^at)(long long i, float *out), NSString **why) {
    double rate = 48000;
    NSString *folder = chosen_folder(args, why), *format = str(args, @"format");
    if (!folder) return nil;
    if (frames < 1) FAIL(@"Choose a longer time.");
    if (frames > LONGEST) FAIL(@"That would be %.1f hours of sound. Choose 3 hours or less.", frames / rate / 3600);
    NSString *temp = cbw_kit_temp(folder, ending_of(format));
    CbwWriter *w = temp ? [CbwWriter to:temp format:format rate:rate heard:rate channels:channels why:why] : nil;
    if (!w) return nil;
    NSMutableData *room = [NSMutableData dataWithLength:CHUNK * channels * sizeof(float)];
    float *x = room.mutableBytes;
    for (long long done = 0; done < frames && !w.broken;) {
        size_t n = (size_t)MIN(CHUNK, frames - done);
        for (size_t i = 0; i < n; i++) at(done + i, x + i * channels);
        [w write:x frames:n];
        done += n;
        cbw_kit_progress(0.99 * done / frames);
    }
    if (w.broken) FAIL(@"The sound could not be saved. Check that the disk is not full.");
    return finished(w, temp, folder, name, rate, @"", why);
}

static NSDictionary *tone(NSString *job, NSDictionary *args, NSString **why) {
    const double rate = 48000;
    // Nothing here trusts the caller: each number a job uses is checked before it is used.
    NSDictionary<NSString *, NSArray<NSArray *> *> *ranges = @{
        @"tone": @[@[@"hz", @1, @22000], @[@"seconds", @0.1, @10800], @[@"level", @-60, @0]],
        @"binaural": @[@[@"hz", @40, @1500], @[@"beat", @0.5, @40], @[@"seconds", @0.1, @10800], @[@"level", @-60, @0]],
        @"sweep": @[@[@"from", @1, @22000], @[@"to", @1, @22000], @[@"seconds", @0.1, @10800], @[@"level", @-60, @0]],
        @"noise": @[@[@"seconds", @0.1, @10800], @[@"level", @-60, @0]],
        @"silence": @[@[@"seconds", @0.1, @10800]],
        @"keypad": @[@[@"ms", @40, @2000], @[@"pause", @0, @2000]],
        @"metronome": @[@[@"bpm", @30, @260], @[@"beats", @1, @16], @[@"bars", @1, @2000]]};
    for (NSArray *range in ranges[job]) {
        if (!within(num(args, range[0]), [range[1] doubleValue], [range[2] doubleValue]))
            FAIL(@"\"%@\" has to be a number from %@ to %@.", range[0], range[1], range[2]);
    }
    double seconds = [job isEqual:@"keypad"] || [job isEqual:@"metronome"] ? 0 : num(args, @"seconds"),
           level = [job isEqual:@"silence"] || [job isEqual:@"keypad"] || [job isEqual:@"metronome"] ? 0 : pow(10, num(args, @"level") / 20);
    long long frames = llround(seconds * rate), edge = MIN(480, frames / 2);
    // A short rise and fall, so that the start and end do not click.
    double (^ramp)(long long) = ^(long long i) { return edge ? MIN(1.0, (double)MIN(i, frames - 1 - i) / edge) : 1.0; };
    if ([job isEqual:@"tone"]) {
        NSString *wave = str(args, @"wave");
        double hz = num(args, @"hz"), dt = hz / rate;
        __block double phase = 0;
        return generate(args, [NSString stringWithFormat:@"%g Hz %@ tone", hz, wave.lowercaseString], 1, frames, ^(long long i, float *out) {
            double v;
            if ([wave isEqual:@"Square"]) v = (phase < 0.5 ? 1 : -1) + blep(phase, dt) - blep(fmod(phase + 0.5, 1), dt);
            else if ([wave isEqual:@"Saw"]) v = 2 * phase - 1 - blep(phase, dt);
            else if ([wave isEqual:@"Triangle"]) v = 1 - 4 * fabs(phase - 0.5);
            else v = sin(2 * M_PI * phase);
            phase = fmod(phase + dt, 1);
            out[0] = (float)(MAX(-1, MIN(1, v)) * level * ramp(i));
        }, why);
    }
    if ([job isEqual:@"binaural"]) {
        double hz = num(args, @"hz"), beat = num(args, @"beat");
        return generate(args, [NSString stringWithFormat:@"Binaural %g Hz beat", beat], 2, frames, ^(long long i, float *out) {
            out[0] = (float)(sin(2 * M_PI * hz * i / rate) * level * ramp(i));
            out[1] = (float)(sin(2 * M_PI * (hz + beat) * i / rate) * level * ramp(i));
        }, why);
    }
    if ([job isEqual:@"sweep"]) {
        double a = num(args, @"from"), b = num(args, @"to");
        __block double phase = 0;
        return generate(args, [NSString stringWithFormat:@"Sweep %g to %g Hz", a, b], 1, frames, ^(long long i, float *out) {
            out[0] = (float)(sin(2 * M_PI * phase) * level * ramp(i));
            // Each octave takes the same time, which is how hearing works.
            phase = fmod(phase + a * pow(b / a, (double)i / MAX(1, frames - 1)) / rate, 1);
        }, why);
    }
    if ([job isEqual:@"noise"]) {
        NSString *color = str(args, @"color");
        __block uint64_t seed = ((uint64_t)arc4random() << 32) | arc4random() | 1;
        __block double b0 = 0, b1 = 0, b2 = 0, b3 = 0, b4 = 0, b5 = 0, b6 = 0, brown = 0;
        return generate(args, [color stringByAppendingString:@" noise"], 1, frames, ^(long long i, float *out) {
            double white = (double)(next_random(&seed) >> 11) / (1ull << 52) - 1, v = white;
            if ([color isEqual:@"Pink"]) { // Paul Kellet's filter: the same power in every octave
                b0 = 0.99886 * b0 + white * 0.0555179; b1 = 0.99332 * b1 + white * 0.0750759; b2 = 0.96900 * b2 + white * 0.1538520;
                b3 = 0.86650 * b3 + white * 0.3104856; b4 = 0.55000 * b4 + white * 0.5329522; b5 = -0.7616 * b5 - white * 0.0168980;
                v = (b0 + b1 + b2 + b3 + b4 + b5 + b6 + white * 0.5362) * 0.11;
                b6 = white * 0.115926;
            } else if ([color isEqual:@"Brown"]) { // Summed up, with a slow leak so that it stays in range
                brown = (brown + 0.02 * white) / 1.02;
                v = brown * 3.5;
            }
            out[0] = (float)(MAX(-1, MIN(1, v)) * level * ramp(i));
        }, why);
    }
    if ([job isEqual:@"silence"]) return generate(args, @"Silence", 2, frames, ^(long long i, float *out) { (void)i; out[0] = out[1] = 0; }, why);
    if ([job isEqual:@"keypad"]) {
        NSString *keys = str(args, @"number").uppercaseString, *pad = @"123A456B789C*0#D";
        NSMutableString *dialled = [NSMutableString string];
        for (NSUInteger i = 0; i < keys.length; i++) {
            NSString *k = [keys substringWithRange:NSMakeRange(i, 1)];
            if ([pad containsString:k]) [dialled appendString:k];
            else if (![@" -().+" containsString:k]) FAIL(@"A phone keypad has no \"%@\". Use 0 to 9, * and #.", k);
        }
        if (!dialled.length || dialled.length > 1000) FAIL(@"Type a phone number.");
        long long on = llround(num(args, @"ms") * rate / 1000), one = on + llround(num(args, @"pause") * rate / 1000), fade = MIN(240, on / 2);
        return generate(args, @"Keypad tones", 1, one * (long long)dialled.length, ^(long long i, float *out) {
            long long in = i % one;
            NSUInteger k = [pad rangeOfString:[dialled substringWithRange:NSMakeRange((NSUInteger)(i / one), 1)]].location;
            double low[] = {697, 770, 852, 941}, high[] = {1209, 1336, 1477, 1633};
            double g = in < on ? MIN(1.0, (double)MIN(in, on - 1 - in) / MAX(1, fade)) : 0;
            out[0] = (float)((sin(2 * M_PI * low[k / 4] * in / rate) + sin(2 * M_PI * high[k % 4] * in / rate)) * 0.4 * g);
        }, why);
    }
    // Metronome
    double bpm = num(args, @"bpm"), beat = 60.0 / bpm * rate;
    int in_bar = (int)num(args, @"beats"), bars = (int)num(args, @"bars");
    return generate(args, [NSString stringWithFormat:@"Metronome %g BPM", bpm], 1, llround(beat * in_bar * bars), ^(long long i, float *out) {
        long long n = (long long)floor((i + 0.5) / beat);
        double t = (i - llround(n * beat)) / rate;
        BOOL accent = in_bar > 1 && n % in_bar == 0;
        out[0] = t >= 0 && t < 0.03 ? (float)(sin(2 * M_PI * (accent ? 1600 : 1000) * t) * exp(-t * 150) * (accent ? 0.9 : 0.6)) : 0;
    }, why);
}

#pragma mark - Speech

// What the speech callbacks fill in. They are only listened to until `closed`.
@interface CbwSpeech : NSObject {
@public
    CbwWriter *writer;
    BOOL done, closed;
    double rate;
    CFAbsoluteTime heard;
    NSString *problem;
}
@end
@implementation CbwSpeech
@end

static NSDictionary *speak(NSDictionary *args, NSString **why) {
    NSString *text = str(args, @"text"), *wanted = str(args, @"voice"), *folder = chosen_folder(args, why), *format = str(args, @"format");
    if (!folder) return nil;
    AVSpeechUtterance *said = [AVSpeechUtterance speechUtteranceWithString:text];
    if (wanted.length) {
        AVSpeechSynthesisVoice *voice = nil;
        for (AVSpeechSynthesisVoice *v in AVSpeechSynthesisVoice.speechVoices)
            if ([v.name caseInsensitiveCompare:wanted] == NSOrderedSame) voice = v;
        voice = voice ?: [AVSpeechSynthesisVoice voiceWithLanguage:wanted];
        if (!voice) FAIL(@"This Mac has no voice called \"%@\". Try a name such as Samantha, or a language such as en-GB.", wanted);
        said.voice = voice;
    }
    NSString *speed = str(args, @"speed");
    said.rate = AVSpeechUtteranceDefaultSpeechRate * ([speed isEqual:@"Slow"] ? 0.8 : [speed isEqual:@"Fast"] ? 1.2 : 1.0);
    AVSpeechSynthesizer *synth = [AVSpeechSynthesizer new];
    NSString *temp = cbw_kit_temp(folder, ending_of(format));
    if (!temp) FAIL(@"Nothing can be saved in that folder.");
    CbwSpeech *got = [CbwSpeech new];
    got->heard = CFAbsoluteTimeGetCurrent();
    // This writes the speech into buffers. Nothing is played.
    [synth writeUtterance:said toBufferCallback:^(AVAudioBuffer *buffer) {
        @synchronized (got) {
            if (got->closed || got->done) return;
            got->heard = CFAbsoluteTimeGetCurrent();
            AVAudioPCMBuffer *pcm = (AVAudioPCMBuffer *)buffer;
            if (![pcm isKindOfClass:AVAudioPCMBuffer.class] || !pcm.frameLength) { got->done = YES; return; }
            AVAudioFormat *mono = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32 sampleRate:pcm.format.sampleRate channels:1 interleaved:NO];
            AVAudioConverter *to_float = [[AVAudioConverter alloc] initFromFormat:pcm.format toFormat:mono];
            AVAudioPCMBuffer *out = [[AVAudioPCMBuffer alloc] initWithPCMFormat:mono frameCapacity:pcm.frameLength];
            if (![to_float convertToBuffer:out fromBuffer:pcm error:nil]) { got->done = YES; got->problem = @"The speech could not be saved."; return; }
            if (!got->writer) {
                NSString *e = nil;
                got->rate = mono.sampleRate;
                got->writer = [CbwWriter to:temp format:format rate:got->rate heard:got->rate channels:1 why:&e];
                if (!got->writer) { got->done = YES; got->problem = e; return; }
            }
            [got->writer write:out.floatChannelData[0] frames:out.frameLength];
        }
    }];
    for (;;) {
        [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
        @synchronized (got) { if (got->done || CFAbsoluteTimeGetCurrent() - got->heard > 30) break; }
    }
    @synchronized (got) { got->closed = YES; }
    [synth stopSpeakingAtBoundary:AVSpeechBoundaryImmediate];
    CbwWriter *w = got->writer;
    if (got->problem || !w || !w->written) FAIL(@"%@", got->problem ?: @"This Mac could not speak that text. Check that a voice is installed in System Settings, Accessibility.");
    return finished(w, temp, folder, @"Speech", got->rate, got->done ? @"" : @"The end may be missing. ", why);
}

// May this copy of the program ask to use speech recognition? Only the app itself has the words macOS shows.
static BOOL started_by_app(void) {
    char mine[PROC_PIDPATHINFO_MAXSIZE] = {0}, theirs[PROC_PIDPATHINFO_MAXSIZE] = {0};
    proc_pidpath(getpid(), mine, sizeof mine);
    proc_pidpath(getppid(), theirs, sizeof theirs);
    return !strcmp(mine, theirs);
}

static NSDictionary *transcribe(NSString *path, NSDictionary *args, NSString **why) {
    CbwSound *s = [CbwSound open:path track:0 channels:1 rate:16000 why:why];
    if (!s) return nil;
    if (![NSBundle.mainBundle objectForInfoDictionaryKey:@"NSSpeechRecognitionUsageDescription"])
        FAIL(@"Transcribing works in the Complete Blood Work app, which can ask you for permission.");
    SFSpeechRecognizerAuthorizationStatus status = SFSpeechRecognizer.authorizationStatus;
    if (status == SFSpeechRecognizerAuthorizationStatusNotDetermined) {
        if (!started_by_app()) FAIL(@"Open Complete Blood Work and use Transcribe there once, so that you can allow it.");
        dispatch_semaphore_t answered = dispatch_semaphore_create(0);
        [SFSpeechRecognizer requestAuthorization:^(SFSpeechRecognizerAuthorizationStatus a) { (void)a; dispatch_semaphore_signal(answered); }];
        while (dispatch_semaphore_wait(answered, DISPATCH_TIME_NOW))
            [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
        status = SFSpeechRecognizer.authorizationStatus;
    }
    if (status != SFSpeechRecognizerAuthorizationStatusAuthorized)
        FAIL(@"Speech recognition is not allowed. Turn it on in System Settings, Privacy and Security, Speech Recognition.");
    NSString *language = str(args, @"language");
    SFSpeechRecognizer *recognizer = [[SFSpeechRecognizer alloc] initWithLocale:[NSLocale localeWithLocaleIdentifier:language]];
    if (!recognizer.supportsOnDeviceRecognition)
        FAIL(@"This Mac cannot turn %@ speech into text by itself. Turning on Dictation in System Settings, Keyboard, may add it.", language);
    recognizer.queue = [NSOperationQueue new];
    NSMutableArray<NSString *> *heard = [NSMutableArray array];
    size_t piece = 16000 * 55, have = 0;
    NSMutableData *room = [NSMutableData dataWithLength:piece * sizeof(float)];
    float *x = room.mutableBytes;
    double done_seconds = 0;
    NSString *problem = nil; // Outlives each piece's pool, which would free a message made inside it
    for (BOOL end = NO; !problem && (!end || have);) @autoreleasepool {
        if (!end) {
            have += [s read:x + have max:piece - have];
            end = have < piece;
        }
        if (!have) break;
        // A long file is heard in pieces, cut where it is quietest near the end of each.
        size_t cut = have;
        if (!end) {
            float quietest = INFINITY;
            for (size_t at = piece - 16000 * 10; at + 3200 <= piece; at += 1600) {
                float sum = 0;
                vDSP_svesq(x + at, 1, &sum, 3200);
                if (sum < quietest) quietest = sum, cut = at + 1600;
            }
        }
        SFSpeechAudioBufferRecognitionRequest *request = [SFSpeechAudioBufferRecognitionRequest new];
        request.requiresOnDeviceRecognition = YES; // Never a server
        request.addsPunctuation = YES;
        request.shouldReportPartialResults = YES;
        AVAudioFormat *format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:16000 channels:1];
        AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:(AVAudioFrameCount)cut];
        memcpy(buffer.floatChannelData[0], x, cut * sizeof(float));
        buffer.frameLength = (AVAudioFrameCount)cut;
        // A pause starts the words afresh, so each finished stretch is kept by where it began.
        NSMutableDictionary<NSNumber *, NSString *> *stretches = [NSMutableDictionary dictionary];
        __block NSError *failure = nil;
        dispatch_semaphore_t ended = dispatch_semaphore_create(0);
        SFSpeechRecognitionTask *task = [recognizer recognitionTaskWithRequest:request resultHandler:^(SFSpeechRecognitionResult *result, NSError *error) {
            @synchronized (stretches) {
                if (result && (result.speechRecognitionMetadata || result.isFinal) && result.bestTranscription.formattedString.length) {
                    double from = result.bestTranscription.segments.firstObject.timestamp;
                    stretches[@((long long)llround(from * 10))] = result.bestTranscription.formattedString;
                }
                if (error) failure = error;
            }
            if (error || result.isFinal) dispatch_semaphore_signal(ended);
        }];
        [request appendAudioPCMBuffer:buffer];
        [request endAudio];
        if (dispatch_semaphore_wait(ended, dispatch_time(DISPATCH_TIME_NOW, 180 * NSEC_PER_SEC))) {
            [task cancel];
            problem = @"Speech recognition stopped answering. Try again.";
            break;
        }
        @synchronized (stretches) {
            // "No speech" for a quiet piece is not a failure.
            if (failure && !stretches.count && failure.code != 1110) {
                problem = [NSString stringWithFormat:@"The speech could not be turned into text. %@", failure.localizedDescription];
                break;
            }
            for (NSNumber *k in [stretches.allKeys sortedArrayUsingSelector:@selector(compare:)]) [heard addObject:stretches[k]];
        }
        memmove(x, x + cut, (have - cut) * sizeof(float));
        have -= cut;
        done_seconds += cut / 16000.0;
        cbw_kit_progress(MIN(0.99, done_seconds / MAX(1, s->length)));
    }
    if (problem) FAIL(@"%@", problem);
    if (!sound_ok(s, why)) return nil;
    NSString *words = [heard componentsJoinedByString:@" "];
    if (!words.length) return @{@"answer": @"No speech was heard"};
    NSString *folder = out_folder(path, why), *temp = folder ? cbw_kit_temp(folder, @"txt") : nil;
    if (!temp || ![words writeToFile:temp atomically:NO encoding:NSUTF8StringEncoding error:nil]) FAIL(@"The text could not be saved next to the file.");
    NSString *made = cbw_kit_place(temp, folder, [path.lastPathComponent.stringByDeletingPathExtension stringByAppendingString:@" words"], @"txt");
    if (!made) FAIL(@"The text could not be saved.");
    return @{@"text": words, @"files": @[made], @"note": @"Done on this Mac. Read it through: speech recognition makes mistakes."};
}

#pragma mark - Jobs

NSDictionary *cbw_kit_audio(NSString *job, NSDictionary *args, NSString **why) {
    if ([@[@"tone", @"binaural", @"sweep", @"noise", @"silence", @"keypad", @"metronome"] containsObject:job]) return tone(job, args, why);
    if ([job isEqual:@"join"]) return join(args, why);
    if ([job isEqual:@"speak"]) return speak(args, why);
    NSString *path = str(args, @"file");
    if ([job isEqual:@"details"]) return details(path, why);
    if ([job isEqual:@"transcribe"]) return transcribe(path, args, why);
    CbwSound *s = [CbwSound open:path track:(int)num(args, @"track") channels:0 rate:num(args, @"rate") why:why];
    if (!s) return nil;
    if ([job isEqual:@"waveform"]) return waveform(s, path, why);
    if ([job isEqual:@"spectrogram"]) return spectrogram(s, path, why);
    NSString *note = @"", *format = format_for(args, path, &note);
    double to = str(args, @"to").length ? num(args, @"to") : -1;
    if ([job isEqual:@"trim"]) return shape(s, path, @"trimmed", format, 1, num(args, @"from"), to, 0, 0, note, why);
    if ([job isEqual:@"volume"])
        return shape(s, path, num(args, @"gain") >= 0 ? @"louder" : @"quieter", format, pow(10, num(args, @"gain") / 20), 0, -1, num(args, @"fade_in"), num(args, @"fade_out"), note, why);
    if ([job isEqual:@"fade"]) return shape(s, path, @"faded", format, 1, 0, -1, num(args, @"fade_in"), num(args, @"fade_out"), note, why);
    if ([job isEqual:@"convert"]) {
        if (s->tracks > 1 && !(int)num(args, @"track")) note = [note stringByAppendingString:@"All its sound tracks were mixed together. "];
        BOOL video = [@[@"mp4", @"mov", @"m4v"] containsObject:path.pathExtension.lowercaseString];
        return shape(s, path, video ? @"sound" : @"", format, 1, num(args, @"from"), to, num(args, @"fade_in"), num(args, @"fade_out"), note, why);
    }
    if ([job isEqual:@"normalize"]) return normalize(s, path, format, num(args, @"peak"), note, why);
    if ([job isEqual:@"reverse"]) return reverse(s, path, format, note, why);
    if ([job isEqual:@"silence-cut"]) return remove_silence(s, path, format, num(args, @"level"), num(args, @"pause"), note, why);
    if ([job isEqual:@"channels"]) return channel_change(s, path, format, str(args, @"how"), note, why);
    if ([job isEqual:@"speed"]) {
        // Like a tape: the frames are simply played at another rate.
        double speed = num(args, @"speed");
        return make(path, [NSString stringWithFormat:@"%gx", speed], format, s->rate, s->rate * speed, s->channels, note, ^BOOL(CbwWriter *w, NSString **w_why) {
            each(s, 0, 0.99, ^(const float *x, size_t n) { [w write:x frames:n]; });
            return sound_ok(s, w_why);
        }, why);
    }
    if ([job isEqual:@"tempo"]) return stretch(s, path, [NSString stringWithFormat:@"%gx", num(args, @"speed")], format, num(args, @"speed"), 0, note, why);
    if ([job isEqual:@"pitch"]) return stretch(s, path, [NSString stringWithFormat:@"%+g semitones", num(args, @"semitones")], format, 1, num(args, @"semitones"), note, why);
    FAIL(@"This tool is missing.");
}
