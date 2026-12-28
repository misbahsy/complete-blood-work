#import <AVFoundation/AVFoundation.h>
#import <CoreImage/CoreImage.h>
#import <CoreText/CoreText.h>
#import <ImageIO/ImageIO.h>
#import <VideoToolbox/VideoToolbox.h>
#include <sys/stat.h>
#include "kit_mac.h"

// The blocking forms of these readers are what a one-job helper wants.
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

#define FAIL(...) do { *why = [NSString stringWithFormat:__VA_ARGS__]; return nil; } while (0)

static double num(NSDictionary *args, NSString *key) { return [args[key] description].doubleValue; }
static NSString *str(NSDictionary *args, NSString *key) { return [args[key] description] ?: @""; }
static double secs(CMTime t) { return CMTIME_IS_NUMERIC(t) ? CMTimeGetSeconds(t) : 0; }
static unsigned long long bytes_of(NSString *path) { return [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil].fileSize; }

static NSString *size_words(unsigned long long bytes) {
    return [NSByteCountFormatter stringFromByteCount:(long long)bytes countStyle:NSByteCountFormatterCountStyleFile];
}

static NSString *clock_words(double t) {
    long long tenths = llround(t * 10);
    long long s = tenths / 10;
    NSString *out = s >= 3600 ? [NSString stringWithFormat:@"%lld:%02lld:%02lld", s / 3600, s / 60 % 60, s % 60]
                              : [NSString stringWithFormat:@"%lld:%02lld", s / 60, s % 60];
    return tenths % 10 ? [out stringByAppendingFormat:@".%lld", tenths % 10] : out;
}

static NSString *stem(NSString *path, NSString *extra) {
    return [NSString stringWithFormat:@"%@ %@", path.lastPathComponent.stringByDeletingPathExtension, extra];
}

#pragma mark - Opening

static AVURLAsset *open_video(NSString *path, NSString **why) {
    NSString *name = path.lastPathComponent, *ending = path.pathExtension.lowercaseString;
    if (access(path.fileSystemRepresentation, R_OK) != 0) FAIL(@"\"%@\" could not be opened. It may have been moved.", name);
    if ([@[@"webm", @"mkv", @"avi", @"wmv", @"flv"] containsObject:ending])
        FAIL(@"macOS cannot read %@ videos, so this app cannot either. MP4 and MOV work.", ending.uppercaseString);
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @YES}];
    if (![asset tracksWithMediaType:AVMediaTypeVideo].count || !asset.readable || secs(asset.duration) <= 0)
        FAIL(@"\"%@\" is not a video this Mac can read.", name);
    if (asset.hasProtectedContent) FAIL(@"\"%@\" is copy protected, so it cannot be changed.", name);
    return asset;
}

static AVAssetTrack *picture_of(AVAsset *asset) { return [asset tracksWithMediaType:AVMediaTypeVideo].firstObject; }

static CMFormatDescriptionRef format_of(AVAssetTrack *track) {
    return (__bridge CMFormatDescriptionRef)track.formatDescriptions.firstObject;
}

static FourCharCode codec_of(AVAssetTrack *track) {
    return format_of(track) ? CMFormatDescriptionGetMediaSubType(format_of(track)) : 0;
}

static NSString *color_ext(AVAssetTrack *track, CFStringRef key) {
    CMFormatDescriptionRef f = format_of(track);
    return f ? (__bridge NSString *)CMFormatDescriptionGetExtension(f, key) : nil;
}

static BOOL is_hdr(AVAssetTrack *track) {
    NSString *transfer = color_ext(track, kCMFormatDescriptionExtension_TransferFunction);
    return [transfer isEqual:(__bridge NSString *)kCVImageBufferTransferFunction_ITU_R_2100_HLG] ||
           [transfer isEqual:(__bridge NSString *)kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ];
}

// Quarter turns clockwise, as the picture is shown.
static int turns_of(CGAffineTransform t) { return ((int)lround(atan2(t.b, t.a) / M_PI_2) + 4) % 4; }

// The size as a player shows it.
static CGSize shown_size(AVAssetTrack *track) {
    CGSize s = track.naturalSize;
    return turns_of(track.preferredTransform) % 2 ? CGSizeMake(s.height, s.width) : s;
}

static CMTimeRange range_of(AVAsset *asset, NSDictionary *args, NSString **why) {
    double total = secs(asset.duration), from = num(args, @"from"), to = str(args, @"to").length ? num(args, @"to") : total;
    if (from >= total) { *why = [NSString stringWithFormat:@"The video is only %@ long, so it cannot start there.", clock_words(total)]; return kCMTimeRangeInvalid; }
    to = MIN(to, total);
    if (to <= from) { *why = @"The end has to be after the start."; return kCMTimeRangeInvalid; }
    return CMTimeRangeFromTimeToTime(CMTimeMakeWithSeconds(from, 90000), to >= total ? asset.duration : CMTimeMakeWithSeconds(to, 90000));
}

#pragma mark - Copying without re-encoding

// The same pictures and sound in a new wrapper: nothing is decoded, so nothing is lost.
static BOOL copy_film(AVAsset *asset, CMTimeRange range, BOOL sound, const CGAffineTransform *turned, AVFileType type, NSString *temp, NSString **why) {
    AVMutableComposition *film = [AVMutableComposition composition];
    for (AVAssetTrack *track in asset.tracks) {
        BOOL picture = [track.mediaType isEqual:AVMediaTypeVideo];
        if (!picture && !(sound && [track.mediaType isEqual:AVMediaTypeAudio])) continue;
        CMTimeRange part = CMTimeRangeGetIntersection(range, track.timeRange);
        if (CMTimeRangeGetEnd(part).value == 0 || secs(part.duration) <= 0) continue;
        AVMutableCompositionTrack *to = [film addMutableTrackWithMediaType:track.mediaType preferredTrackID:kCMPersistentTrackID_Invalid];
        if (![to insertTimeRange:part ofTrack:track atTime:CMTimeSubtract(part.start, range.start) error:nil]) {
            *why = @"That part of the video could not be read.";
            return NO;
        }
        if (picture) to.preferredTransform = turned ? *turned : track.preferredTransform;
        to.languageCode = track.languageCode;
        to.extendedLanguageTag = track.extendedLanguageTag;
    }
    AVAssetExportSession *job = [AVAssetExportSession exportSessionWithAsset:film presetName:AVAssetExportPresetPassthrough];
    job.outputURL = [NSURL fileURLWithPath:temp];
    job.outputFileType = type;
    job.metadata = asset.metadata;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [job exportAsynchronouslyWithCompletionHandler:^{ dispatch_semaphore_signal(done); }];
    while (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 5))) cbw_kit_progress(job.progress);
    if (job.status == AVAssetExportSessionStatusCompleted) return YES;
    *why = [NSString stringWithFormat:@"The video could not be saved. %@", job.error.localizedDescription ?: @""];
    return NO;
}

#pragma mark - Re-encoding

@interface CbwPlan : NSObject
@property NSArray<AVURLAsset *> *clips; // One, or several to be joined
@property CMTimeRange range;            // Of a single clip
@property double speed;
@property int shortSide;                // 0 keeps the size
@property double ratio;                 // Width over height as shown; 0 keeps the shape
@property BOOL mirror, flip;            // As shown
@property BOOL hevc, sound;
@property double videoRate;             // Bits a second; 0 picks one that keeps the quality
@property int audioRate;                // 0 copies AAC sound when it can, else picks one
@property double maxFps;
@property AVFileType type;
@property BOOL sdr;                     // Out: HDR colours were turned into ordinary ones
@end
@implementation CbwPlan
@end

static int even(double x) { return MAX(2, (int)llround(x / 2) * 2); }

static CVPixelBufferRef new_buffer(CVPixelBufferPoolRef *pool, int w, int h, OSType format) {
    if (!*pool) {
        NSDictionary *wants = @{(id)kCVPixelBufferWidthKey: @(w), (id)kCVPixelBufferHeightKey: @(h),
            (id)kCVPixelBufferPixelFormatTypeKey: @(format), (id)kCVPixelBufferIOSurfacePropertiesKey: @{}};
        CVPixelBufferPoolCreate(NULL, NULL, (__bridge CFDictionaryRef)wants, pool);
    }
    CVPixelBufferRef b = NULL;
    CVPixelBufferPoolCreatePixelBuffer(NULL, *pool, &b);
    return b;
}

// Feeds one writer input until `next` says there is no more. The block returned waits for whatever the
// feed is doing and ends it, so that what `next` uses can be released. `over` is only touched on its queue.
static dispatch_block_t pump(dispatch_group_t group, AVAssetWriter *writer, AVAssetWriterInput *input, BOOL (^next)(void)) {
    dispatch_group_enter(group);
    dispatch_queue_t queue = dispatch_queue_create("cbw.kit.video", DISPATCH_QUEUE_SERIAL);
    __block BOOL over = NO;
    dispatch_block_t end = ^{
        if (over) return;
        over = YES;
        if (writer.status == AVAssetWriterStatusWriting) [input markAsFinished];
        dispatch_group_leave(group);
    };
    [input requestMediaDataWhenReadyOnQueue:queue usingBlock:^{
        while (!over && input.readyForMoreMediaData) @autoreleasepool {
            if (writer.status != AVAssetWriterStatusWriting || !next()) end();
        }
    }];
    return ^{ dispatch_sync(queue, end); };
}

static NSDictionary *pcm_settings(double rate, int channels) {
    AudioChannelLayout layout = {.mChannelLayoutTag = channels == 1 ? kAudioChannelLayoutTag_Mono : kAudioChannelLayoutTag_Stereo};
    return @{AVFormatIDKey: @(kAudioFormatLinearPCM), AVSampleRateKey: @(rate), AVNumberOfChannelsKey: @(channels),
        AVChannelLayoutKey: [NSData dataWithBytes:&layout length:sizeof layout], AVLinearPCMBitDepthKey: @16,
        AVLinearPCMIsFloatKey: @NO, AVLinearPCMIsBigEndianKey: @NO, AVLinearPCMIsNonInterleaved: @NO};
}

// A sound output and the input it goes to. `tracks` are mixed into one.
static BOOL add_sound(AVAssetReader *reader, AVAssetWriter *writer, NSArray<AVAssetTrack *> *tracks, BOOL copy, int bitrate,
                      NSMutableArray *outputs, NSMutableArray *inputs) {
    CMFormatDescriptionRef f = format_of(tracks.firstObject);
    const AudioStreamBasicDescription *was = f ? CMAudioFormatDescriptionGetStreamBasicDescription(f) : NULL;
    if (!was) return NO;
    int channels = was->mChannelsPerFrame == 1 && tracks.count == 1 ? 1 : 2;
    double rate = was->mSampleRate == 44100 ? 44100 : 48000;
    AVAssetReaderOutput *out;
    AVAssetWriterInput *in;
    if (copy && tracks.count == 1 && was->mFormatID == kAudioFormatMPEG4AAC) {
        out = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:tracks.firstObject outputSettings:nil];
        in = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio outputSettings:nil sourceFormatHint:f];
    } else {
        AVAssetReaderAudioMixOutput *mix = [AVAssetReaderAudioMixOutput assetReaderAudioMixOutputWithAudioTracks:tracks audioSettings:pcm_settings(rate, channels)];
        mix.audioTimePitchAlgorithm = AVAudioTimePitchAlgorithmSpectral; // Keeps voices at their pitch when the speed changes
        out = mix;
        AudioChannelLayout layout = {.mChannelLayoutTag = channels == 1 ? kAudioChannelLayoutTag_Mono : kAudioChannelLayoutTag_Stereo};
        int most = channels == 1 ? 96000 : 160000;
        in = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio outputSettings:@{
            AVFormatIDKey: @(kAudioFormatMPEG4AAC), AVSampleRateKey: @(rate), AVNumberOfChannelsKey: @(channels),
            AVChannelLayoutKey: [NSData dataWithBytes:&layout length:sizeof layout],
            AVEncoderBitRateKey: @(bitrate ? MIN(bitrate, most) : most)}];
    }
    in.expectsMediaDataInRealTime = NO;
    in.languageCode = tracks.firstObject.languageCode;
    in.extendedLanguageTag = tracks.firstObject.extendedLanguageTag;
    if (![reader canAddOutput:out] || ![writer canAddInput:in]) return NO;
    [reader addOutput:out];
    [writer addInput:in];
    [outputs addObject:out];
    [inputs addObject:in];
    return YES;
}

static BOOL encode(CbwPlan *plan, NSString *temp, NSString **why) {
    BOOL joining = plan.clips.count > 1;
    AVAssetTrack *first = picture_of(plan.clips[0]);
    BOOL hdr = is_hdr(first);
    for (AVURLAsset *clip in plan.clips)
        if (![color_ext(picture_of(clip), kCMFormatDescriptionExtension_TransferFunction) ?: @"" isEqual:color_ext(first, kCMFormatDescriptionExtension_TransferFunction) ?: @""]) {
            hdr = NO;
        }
    BOOL keep = hdr && plan.hevc;
    for (AVURLAsset *clip in plan.clips) if (is_hdr(picture_of(clip)) && !keep) plan.sdr = YES;
    OSType pixels = keep ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    NSDictionary *color = nil;
    NSString *primaries = color_ext(first, kCMFormatDescriptionExtension_ColorPrimaries),
             *transfer = color_ext(first, kCMFormatDescriptionExtension_TransferFunction),
             *matrix = color_ext(first, kCMFormatDescriptionExtension_YCbCrMatrix);
    if (plan.sdr || (joining && !keep)) {
        color = @{AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2, AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                  AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2};
    } else if (primaries && transfer && matrix) {
        color = @{AVVideoColorPrimariesKey: primaries, AVVideoTransferFunctionKey: transfer, AVVideoYCbCrMatrixKey: matrix};
    }

    // The size of what is written. A single video keeps the way its pixels lie and the note that says how to turn them.
    CGSize whole = joining ? shown_size(first) : first.naturalSize;
    int turns = turns_of(first.preferredTransform);
    BOOL sideways = !joining && turns % 2;
    double cw = whole.width, ch = whole.height;
    if (plan.ratio > 0) {
        double want = sideways ? 1 / plan.ratio : plan.ratio;
        if (cw / ch > want) cw = ch * want; else ch = cw / want;
    }
    double scale = plan.shortSide && MIN(cw, ch) > plan.shortSide ? plan.shortSide / MIN(cw, ch) : 1;
    int w = even(cw * scale), h = even(ch * scale);
    double fps = 0;
    for (AVURLAsset *clip in plan.clips) fps = MAX(fps, picture_of(clip).nominalFrameRate);
    double rate = plan.videoRate;
    if (!rate) {
        // What the original used for as many pixels, with a little to spare, within sensible limits.
        double was = first.estimatedDataRate * ((double)w * h / MAX(1, first.naturalSize.width * first.naturalSize.height));
        double floor = w * h * MAX(24, fps) * (plan.hevc ? 0.04 : 0.07), top = w * h * MAX(24, fps) * (plan.hevc ? 0.12 : 0.2);
        rate = MIN(MAX(was * (plan.hevc ? 1.0 : codec_of(first) == kCMVideoCodecType_HEVC ? 1.6 : 1.15), floor), MAX(top, floor));
    }

    NSError *error = nil;
    AVAssetWriter *writer = [AVAssetWriter assetWriterWithURL:[NSURL fileURLWithPath:temp] fileType:plan.type error:&error];
    if (!writer) { *why = @"The new video could not be created."; return NO; }
    if (!joining) writer.metadata = plan.clips[0].metadata;
    NSMutableDictionary *compress = [@{AVVideoAverageBitRateKey: @((int)rate), AVVideoExpectedSourceFrameRateKey: @((int)ceil(MAX(1, fps))),
        AVVideoMaxKeyFrameIntervalDurationKey: @2,
        AVVideoProfileLevelKey: plan.hevc ? (__bridge NSString *)(keep ? kVTProfileLevel_HEVC_Main10_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel)
                                          : AVVideoProfileLevelH264HighAutoLevel} mutableCopy];
    NSMutableDictionary *settings = [@{AVVideoCodecKey: plan.hevc ? AVVideoCodecTypeHEVC : AVVideoCodecTypeH264,
        AVVideoWidthKey: @(w), AVVideoHeightKey: @(h), AVVideoCompressionPropertiesKey: compress} mutableCopy];
    if (color) settings[AVVideoColorPropertiesKey] = color;
    if (![writer canApplyOutputSettings:settings forMediaType:AVMediaTypeVideo]) { *why = @"This Mac cannot make a video of that size."; return NO; }
    AVAssetWriterInput *video = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:settings];
    video.expectsMediaDataInRealTime = NO;
    if (!joining) video.transform = first.preferredTransform;
    AVAssetWriterInputPixelBufferAdaptor *adaptor =
        [AVAssetWriterInputPixelBufferAdaptor assetWriterInputPixelBufferAdaptorWithAssetWriterInput:video sourcePixelBufferAttributes:nil];
    [writer addInput:video];

    // Sound: each track stays its own track, except when joining videos, where there is one for all.
    NSMutableArray<AVAssetReader *> *readers = [NSMutableArray array];
    NSMutableArray<AVAssetReaderOutput *> *sounds = [NSMutableArray array];
    NSMutableArray<AVAssetWriterInput *> *ears = [NSMutableArray array];
    AVMutableComposition *heard = [AVMutableComposition composition];
    CMTime start = joining ? kCMTimeZero : plan.range.start, total = plan.range.duration;
    double speed = plan.speed > 0 ? plan.speed : 1;
    BOOL wholeFile = !joining && speed == 1 && CMTimeCompare(start, kCMTimeZero) == 0 && CMTimeCompare(total, plan.clips[0].duration) == 0;
    if (joining) {
        total = kCMTimeZero;
        NSMutableArray<AVMutableCompositionTrack *> *lanes = [NSMutableArray array];
        for (AVURLAsset *clip in plan.clips) {
            CMTime length = picture_of(clip).timeRange.duration;
            NSArray<AVAssetTrack *> *tracks = [clip tracksWithMediaType:AVMediaTypeAudio];
            for (NSUInteger i = 0; i < tracks.count && plan.sound; i++) {
                if (i >= lanes.count) [lanes addObject:[heard addMutableTrackWithMediaType:AVMediaTypeAudio preferredTrackID:kCMPersistentTrackID_Invalid]];
                CMTimeRange part = CMTimeRangeGetIntersection(tracks[i].timeRange, CMTimeRangeMake(kCMTimeZero, length));
                [lanes[i] insertTimeRange:part ofTrack:tracks[i] atTime:CMTimeAdd(total, part.start) error:nil];
            }
            total = CMTimeAdd(total, length);
        }
    } else if (plan.sound && speed != 1) {
        for (AVAssetTrack *track in [plan.clips[0] tracksWithMediaType:AVMediaTypeAudio]) {
            AVMutableCompositionTrack *to = [heard addMutableTrackWithMediaType:AVMediaTypeAudio preferredTrackID:kCMPersistentTrackID_Invalid];
            CMTimeRange part = CMTimeRangeGetIntersection(plan.range, track.timeRange);
            [to insertTimeRange:part ofTrack:track atTime:CMTimeSubtract(part.start, start) error:nil];
            [to scaleTimeRange:to.timeRange toDuration:CMTimeMultiplyByFloat64(to.timeRange.duration, 1 / speed)];
            to.languageCode = track.languageCode;
        }
    }
    CMTime length = CMTimeMultiplyByFloat64(total, 1 / speed), end = CMTimeAdd(start, length);
    NSArray<AVAssetTrack *> *ear_tracks = @[];
    AVAsset *ear_source = nil;
    if (plan.sound) {
        ear_source = joining || speed != 1 ? heard : plan.clips[0];
        ear_tracks = [ear_source tracksWithMediaType:AVMediaTypeAudio];
    }
    if (ear_tracks.count) {
        AVAssetReader *reader = [AVAssetReader assetReaderWithAsset:ear_source error:&error];
        reader.timeRange = joining || speed != 1 ? CMTimeRangeMake(kCMTimeZero, length) : plan.range;
        BOOL ok = reader != nil;
        if (joining) ok = ok && add_sound(reader, writer, ear_tracks, NO, plan.audioRate, sounds, ears);
        else for (AVAssetTrack *track in ear_tracks) ok = ok && add_sound(reader, writer, @[track], wholeFile && !plan.audioRate, plan.audioRate, sounds, ears);
        if (!ok || ![reader startReading]) { *why = @"The sound of this video cannot be read."; return NO; }
        [readers addObject:reader];
    }
    if (![writer startWriting]) { *why = [NSString stringWithFormat:@"The video could not be saved. %@", writer.error.localizedDescription]; return NO; }
    [writer startSessionAtSourceTime:start];

    VTPixelTransferSessionRef resizer = NULL;
    VTPixelTransferSessionCreate(NULL, &resizer);
    __block VTPixelRotationSessionRef turner = NULL;
    VTSessionSetProperty(resizer, kVTPixelTransferPropertyKey_ScalingMode,
                         joining ? kVTScalingMode_Letterbox : kVTScalingMode_CropSourceToCleanAperture);
    if (color) {
        VTSessionSetProperty(resizer, kVTPixelTransferPropertyKey_DestinationColorPrimaries, (__bridge CFStringRef)color[AVVideoColorPrimariesKey]);
        VTSessionSetProperty(resizer, kVTPixelTransferPropertyKey_DestinationTransferFunction, (__bridge CFStringRef)color[AVVideoTransferFunctionKey]);
        VTSessionSetProperty(resizer, kVTPixelTransferPropertyKey_DestinationYCbCrMatrix, (__bridge CFStringRef)color[AVVideoYCbCrMatrixKey]);
    }
    __block CVPixelBufferPoolRef sized = NULL, turned = NULL;
    __block AVAssetReader *eye = nil;
    __block AVAssetReaderTrackOutput *frames = nil;
    __block NSUInteger clip = 0;
    __block CMTime clip_at = kCMTimeZero, last = kCMTimeNegativeInfinity;
    __block int spin = 0;
    __block BOOL broke = NO, flip_h = NO, flip_v = NO;

    BOOL (^open_clip)(void) = ^BOOL {
        AVURLAsset *asset = plan.clips[clip];
        AVAssetTrack *track = picture_of(asset);
        eye = [AVAssetReader assetReaderWithAsset:asset error:nil];
        NSMutableDictionary *wants = [@{(id)kCVPixelBufferPixelFormatTypeKey: @(pixels)} mutableCopy];
        if (plan.sdr && is_hdr(track)) wants[AVVideoColorPropertiesKey] = color; // macOS maps the bright parts down
        frames = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:track outputSettings:wants];
        frames.alwaysCopiesSampleData = NO;
        if (!eye || ![eye canAddOutput:frames]) return NO;
        [eye addOutput:frames];
        if (!joining) eye.timeRange = plan.range;
        CGAffineTransform t = track.preferredTransform;
        BOOL mirrored = t.a * t.d - t.b * t.c < 0;
        spin = joining ? turns_of(mirrored ? CGAffineTransformScale(t, -1, 1) : t) : 0;
        // Mirroring what is shown is mirroring the other way round in pixels that lie on their side.
        flip_h = joining ? mirrored : sideways ? plan.flip : plan.mirror;
        flip_v = !joining && (sideways ? plan.mirror : plan.flip);
        return [eye startReading];
    };
    if (!open_clip()) { *why = @"The pictures of this video cannot be read."; return NO; }

    dispatch_group_t group = dispatch_group_create();
    NSMutableArray<dispatch_block_t> *stops = [NSMutableArray array];
    [stops addObject:pump(group, writer, video, ^BOOL {
        CMSampleBufferRef s = NULL;
        while (!(s = [frames copyNextSampleBuffer]) || !CMSampleBufferGetImageBuffer(s)) {
            if (s) { CFRelease(s); continue; }
            if (eye.status == AVAssetReaderStatusFailed) { broke = YES; return NO; }
            if (clip + 1 >= plan.clips.count) return NO;
            clip_at = CMTimeAdd(clip_at, picture_of(plan.clips[clip]).timeRange.duration);
            clip++;
            if (!open_clip()) { broke = YES; return NO; }
        }
        CMTime pts = CMSampleBufferGetPresentationTimeStamp(s);
        if (joining) pts = CMTimeAdd(clip_at, CMTimeSubtract(pts, picture_of(plan.clips[clip]).timeRange.start));
        else {
            // A frame that began before the cut is shown from the cut on.
            pts = CMTimeMaximum(pts, start);
            if (speed != 1) pts = CMTimeAdd(start, CMTimeMultiplyByFloat64(CMTimeSubtract(pts, start), 1 / speed));
        }
        if (CMTimeCompare(pts, end) >= 0 ||
            (plan.maxFps > 0 && CMTIME_IS_NUMERIC(last) && secs(CMTimeSubtract(pts, last)) < 0.95 / plan.maxFps) ||
            (CMTIME_IS_NUMERIC(last) && CMTimeCompare(pts, last) <= 0)) {
            CFRelease(s);
            return YES;
        }
        CVPixelBufferRef from = CMSampleBufferGetImageBuffer(s), made = NULL;
        CVPixelBufferRef lying = NULL;
        if (spin || flip_h || flip_v) {
            if (!turner) VTPixelRotationSessionCreate(NULL, &turner);
            CFStringRef angle[] = {kVTRotation_0, kVTRotation_CW90, kVTRotation_180, kVTRotation_CCW90};
            VTSessionSetProperty(turner, kVTPixelRotationPropertyKey_Rotation, angle[spin]);
            VTSessionSetProperty(turner, kVTPixelRotationPropertyKey_FlipHorizontalOrientation, flip_h ? kCFBooleanTrue : kCFBooleanFalse);
            VTSessionSetProperty(turner, kVTPixelRotationPropertyKey_FlipVerticalOrientation, flip_v ? kCFBooleanTrue : kCFBooleanFalse);
            int fw = (int)CVPixelBufferGetWidth(from), fh = (int)CVPixelBufferGetHeight(from);
            if (turned) {
                NSDictionary *a = (__bridge NSDictionary *)CVPixelBufferPoolGetPixelBufferAttributes(turned);
                if ([a[(id)kCVPixelBufferWidthKey] intValue] != (spin % 2 ? fh : fw) || [a[(id)kCVPixelBufferHeightKey] intValue] != (spin % 2 ? fw : fh)) {
                    CVPixelBufferPoolRelease(turned);
                    turned = NULL;
                }
            }
            lying = new_buffer(&turned, spin % 2 ? fh : fw, spin % 2 ? fw : fh, pixels);
            if (lying && VTPixelRotationSessionRotateImage(turner, from, lying) == noErr) {
                CVBufferPropagateAttachments(from, lying);
                from = lying;
            } else broke = YES;
        }
        if (!joining && plan.ratio > 0) {
            NSDictionary *window = @{(id)kCVImageBufferCleanApertureWidthKey: @(cw), (id)kCVImageBufferCleanApertureHeightKey: @(ch),
                (id)kCVImageBufferCleanApertureHorizontalOffsetKey: @0, (id)kCVImageBufferCleanApertureVerticalOffsetKey: @0};
            CVBufferSetAttachment(from, kCVImageBufferCleanApertureKey, (__bridge CFDictionaryRef)window, kCVAttachmentMode_ShouldPropagate);
        }
        made = new_buffer(&sized, w, h, pixels);
        if (!made || VTPixelTransferSessionTransferImage(resizer, from, made) != noErr) broke = YES;
        BOOL ok = !broke && [adaptor appendPixelBuffer:made withPresentationTime:pts];
        if (made) CVPixelBufferRelease(made);
        if (lying) CVPixelBufferRelease(lying);
        CFRelease(s);
        last = pts;
        cbw_kit_progress(0.98 * secs(CMTimeSubtract(pts, start)) / MAX(0.001, secs(length)));
        return ok;
    })];
    for (NSUInteger i = 0; i < ears.count; i++) {
        AVAssetWriterInput *ear = ears[i];
        AVAssetReaderOutput *out = sounds[i];
        [stops addObject:pump(group, writer, ear, ^BOOL {
            CMSampleBufferRef s = [out copyNextSampleBuffer];
            if (!s) return NO;
            BOOL ok = !CMSampleBufferGetNumSamples(s) || [ear appendSampleBuffer:s];
            CFRelease(s);
            return ok;
        })];
    }
    // A writer that fails may never ask for more, so this also watches it.
    while (dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 10))) {
        if (writer.status == AVAssetWriterStatusFailed) break;
    }
    // A feed may still be running on its queue: nothing below may be released until all of them have ended.
    for (dispatch_block_t stop in stops) stop();
    for (AVAssetReader *reader in readers) if (reader.status == AVAssetReaderStatusFailed) broke = YES;
    if (sized) CVPixelBufferPoolRelease(sized);
    if (turned) CVPixelBufferPoolRelease(turned);
    VTPixelTransferSessionInvalidate(resizer);
    CFRelease(resizer);
    if (turner) { VTPixelRotationSessionInvalidate(turner); CFRelease(turner); }
    if (broke || writer.status != AVAssetWriterStatusWriting) {
        *why = broke ? @"Part of this video could not be read. It may be damaged."
                     : [NSString stringWithFormat:@"The video could not be saved. %@", writer.error.localizedDescription ?: @"Check that the disk is not full."];
        if (writer.status == AVAssetWriterStatusWriting) [writer cancelWriting];
        return NO;
    }
    [writer endSessionAtSourceTime:end];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [writer finishWritingWithCompletionHandler:^{ dispatch_semaphore_signal(done); }];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    if (writer.status == AVAssetWriterStatusCompleted) return YES;
    *why = [NSString stringWithFormat:@"The video could not be saved. %@", writer.error.localizedDescription ?: @""];
    return NO;
}

static CbwPlan *plan_for(AVURLAsset *asset) {
    CbwPlan *p = [CbwPlan new];
    p.clips = @[asset];
    p.range = CMTimeRangeMake(kCMTimeZero, asset.duration);
    p.speed = 1;
    p.sound = YES;
    p.type = AVFileTypeMPEG4;
    p.hevc = is_hdr(picture_of(asset)); // HDR survives in HEVC only
    return p;
}

#pragma mark - Saving

// Where to write before the file gets its name. It sits in a hidden folder of its own, because ImageIO and
// AVFoundation put scratch files next to what they write: a cancelled job removes the folder with all of them.
static NSString *temp_for(NSString *path, NSString *ending, NSString **why) {
    NSString *room = cbw_kit_temp(path.stringByDeletingLastPathComponent, @"d");
    if (!room || mkdir(room.fileSystemRepresentation, 0755)) {
        *why = @"Nothing can be saved next to that file. Copy it to another folder, such as Downloads, and try again.";
        return nil;
    }
    if (!ending.length) return room; // For a tool that makes a whole folder
    return [room stringByAppendingPathComponent:[@"new." stringByAppendingString:ending]];
}

static NSDictionary *placed(NSString *temp, NSString *path, NSString *name, NSString *ending, NSString *note, NSString **why) {
    NSString *made = cbw_kit_place(temp, path.stringByDeletingLastPathComponent, name, ending);
    if (!made) FAIL(@"The new file could not be saved. Check that the disk is not full.");
    struct stat st;
    stat(made.fileSystemRepresentation, &st);
    NSString *answer = S_ISDIR(st.st_mode) ? @"Saved" : [NSString stringWithFormat:@"Saved, %@", size_words(st.st_size)];
    return @{@"answer": answer, @"files": @[made], @"note": note};
}

// Encodes the plan into a new file next to `path`.
static NSDictionary *saved(CbwPlan *plan, NSString *path, NSString *extra, NSString *ending, NSString *note, NSString **why) {
    NSString *temp = temp_for(path, ending, why);
    if (!temp || !encode(plan, temp, why)) return nil;
    if (plan.sdr) note = [note stringByAppendingString:@"The original is HDR; this copy has ordinary (SDR) colours. "];
    return placed(temp, path, stem(path, extra), ending, note, why);
}

// The ending and type that keep a video what it was.
static NSString *same_ending(NSString *path, AVFileType *type) {
    BOOL mov = [path.pathExtension.lowercaseString isEqual:@"mov"];
    *type = mov ? AVFileTypeQuickTimeMovie : AVFileTypeMPEG4;
    return mov ? @"mov" : @"mp4";
}

#pragma mark - The tools

static NSDictionary *trim(AVURLAsset *asset, NSString *path, NSDictionary *args, NSString **why) {
    CMTimeRange range = range_of(asset, args, why);
    if (!CMTIMERANGE_IS_VALID(range)) return nil;
    AVFileType type;
    NSString *ending = same_ending(path, &type);
    if ([str(args, @"cut") hasPrefix:@"Exact"]) {
        CbwPlan *plan = plan_for(asset);
        plan.range = range;
        plan.type = type;
        return saved(plan, path, @"trimmed", ending, @"Re-encoded, so the file itself starts and ends on the frames you chose. ", why);
    }
    NSString *temp = temp_for(path, ending, why);
    if (!temp || !copy_film(asset, range, YES, NULL, type, temp, why)) return nil;
    return placed(temp, path, stem(path, @"trimmed"), ending,
                  @"Copied without re-encoding, so nothing was lost. A few hidden frames before the start may be kept inside the file.", why);
}

static NSDictionary *compress(AVURLAsset *asset, NSString *path, NSDictionary *args, NSString **why) {
    NSString *size = str(args, @"size");
    AVAssetTrack *track = picture_of(asset);
    double total = secs(asset.duration);
    unsigned long long was = bytes_of(path), target = [size containsString:@"10 MB"] ? 10000000 : [size containsString:@"25 MB"] ? 25000000 : 0;
    NSUInteger tracks = [asset tracksWithMediaType:AVMediaTypeAudio].count;
    CbwPlan *plan = plan_for(asset);
    plan.audioRate = 128000;
    double fps = track.nominalFrameRate, shown = MIN(track.naturalSize.width, track.naturalSize.height);
    if (target) {
        if (was <= target) FAIL(@"This video is already %@, so it needs no work.", size_words(was));
        if (target * 8 / total < 800000) plan.audioRate = 64000;
        plan.videoRate = MIN(target * 8 * 0.9 / total - (double)plan.audioRate * tracks, track.estimatedDataRate * 1.5);
        if (plan.videoRate < 80000) FAIL(@"At %@ long it cannot get under %@ and still be watchable. Trim it first.", clock_words(total), size_words(target));
        plan.shortSide = plan.videoRate >= 4e6 ? 1080 : plan.videoRate >= 1.8e6 ? 720 : plan.videoRate >= 8e5 ? 540 : plan.videoRate >= 3.5e5 ? 480 : 360;
        if (plan.videoRate < 2.5e6) plan.maxFps = 30;
    } else {
        double bits = [size hasPrefix:@"Small"] ? 0.05 : [size hasPrefix:@"Medium"] ? 0.08 : 0.12;
        plan.shortSide = [size hasPrefix:@"Small"] ? 720 : [size hasPrefix:@"Medium"] ? 1080 : 0;
        if ([size hasPrefix:@"Small"]) plan.maxFps = 30;
        if ([size hasPrefix:@"Best"]) plan.hevc = YES;
        double short_side = plan.shortSide ? MIN(plan.shortSide, shown) : shown, scale = short_side / shown;
        double pixels = track.naturalSize.width * track.naturalSize.height * scale * scale;
        plan.videoRate = MIN(pixels * MIN(plan.maxFps ?: 60, MAX(24, fps)) * bits, track.estimatedDataRate * (plan.hevc && codec_of(track) != kCMVideoCodecType_HEVC ? 0.55 : 0.75));
        plan.videoRate = MAX(plan.videoRate, 60000);
    }
    NSString *temp = temp_for(path, @"mp4", why);
    if (!temp) return nil;
    for (int again = 0;; again++) {
        if (!encode(plan, temp, why)) return nil;
        if (!target || bytes_of(temp) < target) break;
        if (again == 3) FAIL(@"It could not be made to fit under %@. Trim it first.", size_words(target));
        [NSFileManager.defaultManager removeItemAtPath:temp error:nil];
        plan.videoRate *= 0.85 * target / bytes_of(temp) < 0.8 ? 0.85 * target / MAX(1, bytes_of(temp)) : 0.8;
    }
    if (bytes_of(temp) >= was) FAIL(@"This video is already well compressed: a new copy would not be any smaller.");
    NSString *note = [NSString stringWithFormat:@"It was %@. %@", size_words(was), plan.sdr ? @"The HDR colours are now ordinary (SDR) ones. " : @""];
    return placed(temp, path, stem(path, @"smaller"), @"mp4", note, why);
}

static NSDictionary *resize(AVURLAsset *asset, NSString *path, NSDictionary *args, NSString **why) {
    int want = str(args, @"size").intValue;
    CGSize s = shown_size(picture_of(asset));
    if (MIN(s.width, s.height) <= want) FAIL(@"This video is %d x %d, which is already %dp or smaller.", (int)s.width, (int)s.height, want);
    CbwPlan *plan = plan_for(asset);
    plan.shortSide = want;
    AVFileType type;
    NSString *ending = same_ending(path, &type);
    plan.type = type;
    return saved(plan, path, str(args, @"size"), ending, @"", why);
}

static NSDictionary *crop(AVURLAsset *asset, NSString *path, NSDictionary *args, NSString **why) {
    NSArray<NSString *> *parts = [[str(args, @"ratio") componentsSeparatedByString:@" "].firstObject componentsSeparatedByString:@":"];
    double ratio = parts.firstObject.doubleValue / parts.lastObject.doubleValue;
    CGSize s = shown_size(picture_of(asset));
    if (fabs(s.width / s.height - ratio) < 0.01) FAIL(@"This video already has that shape.");
    CbwPlan *plan = plan_for(asset);
    plan.ratio = ratio;
    AVFileType type;
    NSString *ending = same_ending(path, &type);
    plan.type = type;
    return saved(plan, path, [NSString stringWithFormat:@"%@x%@", parts.firstObject, parts.lastObject], ending, @"The middle of the picture was kept. ", why);
}

static NSDictionary *turn(AVURLAsset *asset, NSString *path, NSDictionary *args, NSString **why) {
    NSString *how = str(args, @"turn");
    AVFileType type;
    NSString *ending = same_ending(path, &type);
    if ([how hasPrefix:@"Mirror"] || [how hasPrefix:@"Flip"]) {
        CbwPlan *plan = plan_for(asset);
        plan.mirror = [how hasPrefix:@"Mirror"];
        plan.flip = !plan.mirror;
        plan.type = type;
        return saved(plan, path, plan.mirror ? @"mirrored" : @"flipped", ending, @"", why);
    }
    AVAssetTrack *track = picture_of(asset);
    double angle = [how hasPrefix:@"Right"] ? M_PI_2 : [how hasPrefix:@"Left"] ? -M_PI_2 : M_PI;
    CGAffineTransform t = CGAffineTransformConcat(track.preferredTransform, CGAffineTransformMakeRotation(angle));
    CGRect box = CGRectApplyAffineTransform((CGRect){CGPointZero, track.naturalSize}, t);
    t = CGAffineTransformConcat(t, CGAffineTransformMakeTranslation(-box.origin.x, -box.origin.y));
    t.a = round(t.a), t.b = round(t.b), t.c = round(t.c), t.d = round(t.d), t.tx = round(t.tx), t.ty = round(t.ty);
    NSString *temp = temp_for(path, ending, why);
    if (!temp || !copy_film(asset, CMTimeRangeMake(kCMTimeZero, asset.duration), YES, &t, type, temp, why)) return nil;
    return placed(temp, path, stem(path, @"turned"), ending, @"Turned without re-encoding, so nothing was lost.", why);
}

static NSDictionary *speed_up(AVURLAsset *asset, NSString *path, NSDictionary *args, NSString **why) {
    double speed = str(args, @"speed").doubleValue;
    CbwPlan *plan = plan_for(asset);
    plan.speed = speed;
    plan.maxFps = MAX(60, picture_of(asset).nominalFrameRate);
    AVFileType type;
    NSString *ending = same_ending(path, &type);
    plan.type = type;
    return saved(plan, path, str(args, @"speed"), ending, [asset tracksWithMediaType:AVMediaTypeAudio].count ? @"Voices keep their pitch. " : @"", why);
}

static NSDictionary *mute(AVURLAsset *asset, NSString *path, NSString **why) {
    if (![asset tracksWithMediaType:AVMediaTypeAudio].count) FAIL(@"This video has no sound already.");
    AVFileType type;
    NSString *ending = same_ending(path, &type);
    NSString *temp = temp_for(path, ending, why);
    if (!temp || !copy_film(asset, CMTimeRangeMake(kCMTimeZero, asset.duration), NO, NULL, type, temp, why)) return nil;
    return placed(temp, path, stem(path, @"without sound"), ending, @"The picture was copied without re-encoding.", why);
}

static NSString *codec_words(FourCharCode c) {
    switch (c) {
        case kCMVideoCodecType_H264: return @"H.264";
        case kCMVideoCodecType_HEVC: case 'hev1': return @"HEVC";
        case kCMVideoCodecType_AppleProRes422: case kCMVideoCodecType_AppleProRes422HQ: case kCMVideoCodecType_AppleProRes4444: return @"ProRes";
        case kAudioFormatMPEG4AAC: return @"AAC";
        case kAudioFormatLinearPCM: return @"uncompressed";
        default: break;
    }
    char s[5] = {(char)(c >> 24), (char)(c >> 16), (char)(c >> 8), (char)c, 0};
    return [[NSString stringWithCString:s encoding:NSASCIIStringEncoding] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet] ?: @"unknown";
}

static NSDictionary *convert(AVURLAsset *asset, NSString *path, NSDictionary *args, NSString **why) {
    NSString *to = str(args, @"to");
    AVAssetTrack *track = picture_of(asset);
    FourCharCode codec = codec_of(track);
    BOOL mov = [to hasPrefix:@"MOV"], hevc = [to containsString:@"HEVC"], h264 = [to containsString:@"H.264"];
    BOOL fits = mov ? (codec == kCMVideoCodecType_H264 || codec == kCMVideoCodecType_HEVC || [codec_words(codec) isEqual:@"ProRes"])
                    : hevc ? codec == kCMVideoCodecType_HEVC : codec == kCMVideoCodecType_H264;
    for (AVAssetTrack *sound in [asset tracksWithMediaType:AVMediaTypeAudio]) if (!mov && codec_of(sound) != kAudioFormatMPEG4AAC) fits = NO;
    NSString *ending = mov ? @"mov" : @"mp4";
    AVFileType type = mov ? AVFileTypeQuickTimeMovie : AVFileTypeMPEG4;
    if (fits) {
        if ([path.pathExtension.lowercaseString isEqual:ending]) FAIL(@"This video is already what you asked for.");
        NSString *temp = temp_for(path, ending, why);
        if (!temp || !copy_film(asset, CMTimeRangeMake(kCMTimeZero, asset.duration), YES, NULL, type, temp, why)) return nil;
        return placed(temp, path, stem(path, @"converted"), ending, @"Copied into the new type without re-encoding, so nothing was lost.", why);
    }
    CbwPlan *plan = plan_for(asset);
    plan.type = type;
    plan.hevc = hevc || (!h264 && is_hdr(track));
    return saved(plan, path, hevc ? @"HEVC" : mov ? @"converted" : @"H.264", ending, @"", why);
}

static NSDictionary *join(NSArray<NSString *> *paths, NSString **why) {
    if (paths.count < 2) FAIL(@"Choose at least two videos to join.");
    NSMutableArray<AVURLAsset *> *clips = [NSMutableArray array];
    for (NSString *path in paths) {
        AVURLAsset *asset = open_video(path, why);
        if (!asset) return nil;
        [clips addObject:asset];
    }
    CbwPlan *plan = plan_for(clips[0]);
    plan.clips = clips;
    plan.hevc = YES;
    for (AVURLAsset *clip in clips) if (!is_hdr(picture_of(clip))) plan.hevc = NO;
    CGSize first = shown_size(picture_of(clips[0]));
    NSString *note = @"";
    for (AVURLAsset *clip in clips) {
        CGSize s = shown_size(picture_of(clip));
        if (!CGSizeEqualToSize(s, first)) note = [NSString stringWithFormat:@"All were fitted into the first video's size, %d x %d. ", (int)first.width, (int)first.height];
        if ([clip tracksWithMediaType:AVMediaTypeAudio].count > 1) note = [note stringByAppendingString:@"Separate sound tracks were mixed into one. "];
    }
    return saved(plan, paths[0], @"joined", @"mp4", note, why);
}

#pragma mark - Pictures from videos

static AVAssetImageGenerator *grabber(AVAsset *asset, double longest) {
    AVAssetImageGenerator *g = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
    g.appliesPreferredTrackTransform = YES;
    g.requestedTimeToleranceBefore = g.requestedTimeToleranceAfter = kCMTimeZero;
    if (longest) g.maximumSize = CGSizeMake(longest, longest);
    return g;
}

// The picture on screen at `t`. Past the last frame it is the last frame.
static CGImageRef new_picture(AVAssetImageGenerator *g, double t, double total) {
    CGImageRef image = [g copyCGImageAtTime:CMTimeMakeWithSeconds(MIN(t, total), 90000) actualTime:NULL error:nil];
    if (!image) {
        g.requestedTimeToleranceBefore = CMTimeMakeWithSeconds(1, 90000);
        image = [g copyCGImageAtTime:CMTimeMakeWithSeconds(MAX(0, total - 0.05), 90000) actualTime:NULL error:nil];
        g.requestedTimeToleranceBefore = kCMTimeZero;
    }
    return image;
}

static BOOL write_picture(CGImageRef image, NSString *path, BOOL png) {
    CGImageDestinationRef to = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], png ? CFSTR("public.png") : CFSTR("public.jpeg"), 1, NULL);
    if (!to) return NO;
    CGImageDestinationAddImage(to, image, (__bridge CFDictionaryRef)@{(id)kCGImageDestinationLossyCompressionQuality: @0.92});
    BOOL made = CGImageDestinationFinalize(to);
    CFRelease(to);
    return made;
}

static NSDictionary *frames(AVURLAsset *asset, NSString *path, NSDictionary *args, NSString **why) {
    BOOL png = [str(args, @"format") isEqual:@"PNG"], one = [str(args, @"mode") isEqual:@"One moment"];
    NSString *ending = png ? @"png" : @"jpg";
    double total = secs(asset.duration), every = num(args, @"every"), at = num(args, @"at");
    AVAssetImageGenerator *g = grabber(asset, 0);
    if (one) {
        if (at > total) FAIL(@"The video is only %@ long.", clock_words(total));
        CGImageRef image = new_picture(g, at, total);
        NSString *temp = temp_for(path, ending, why);
        if (!temp) { CGImageRelease(image); return nil; }
        BOOL ok = image && write_picture(image, temp, png);
        CGImageRelease(image);
        if (!ok) FAIL(@"The picture at that moment could not be read.");
        return placed(temp, path, stem(path, [@"at " stringByAppendingString:[clock_words(at) stringByReplacingOccurrencesOfString:@":" withString:@"."]]), ending, @"", why);
    }
    double count = floor((total - 0.001) / every) + 1;
    if (count > 2000) FAIL(@"That would be %.0f pictures. Choose more seconds between them.", count);
    NSString *dir = temp_for(path, @"", why);
    if (!dir) return nil;
    BOOL saved_all = YES;
    for (int i = 0; i < (int)count && saved_all; i++) @autoreleasepool {
        CGImageRef image = new_picture(g, i * every, total);
        BOOL ok = image && write_picture(image, [dir stringByAppendingFormat:@"/frame %04d.%@", i + 1, ending], png);
        CGImageRelease(image);
        saved_all = ok;
        cbw_kit_progress((i + 1) / count);
    }
    // Said out here: a message made inside the pool would be freed with it.
    if (!saved_all) FAIL(@"A picture could not be saved. The video may be damaged, or the disk full.");
    return placed(dir, path, stem(path, @"frames"), @"", [NSString stringWithFormat:@"%.0f pictures.", count], why);
}

static void write_words(CGContextRef c, NSString *words, double x, double y, double size) {
    CTFontRef font = CTFontCreateUIFontForLanguage(kCTFontUIFontSystem, size, NULL);
    CGColorRef white = CGColorCreateSRGB(1, 1, 1, 1);
    NSAttributedString *text = [[NSAttributedString alloc] initWithString:words attributes:@{
        (id)kCTFontAttributeName: (__bridge id)font, (id)kCTForegroundColorAttributeName: (__bridge id)white}];
    CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)text);
    double width = CTLineGetTypographicBounds(line, NULL, NULL, NULL);
    CGContextSetRGBFillColor(c, 0, 0, 0, 0.65);
    CGContextFillRect(c, CGRectMake(x, y, width + size * 0.7, size * 1.45));
    CGContextSetTextPosition(c, x + size * 0.35, y + size * 0.4);
    CTLineDraw(line, c);
    CFRelease(line);
    CFRelease(font);
    CGColorRelease(white);
}

static NSDictionary *sheet(AVURLAsset *asset, NSString *path, NSDictionary *args, NSString **why) {
    int across = (int)num(args, @"across"), down = (int)num(args, @"down"), n = across * down;
    CGSize s = shown_size(picture_of(asset));
    double total = secs(asset.duration);
    size_t cw = 400, ch = MAX(2, (size_t)llround(400 * s.height / s.width)), gap = 8;
    if (ch > 700) { ch = 700; cw = (size_t)llround(700 * s.width / s.height); }
    size_t w = across * (cw + gap) + gap, h = down * (ch + gap) + gap;
    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef c = CGBitmapContextCreate(NULL, w, h, 8, 0, srgb, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
    CGColorSpaceRelease(srgb);
    if (!c) FAIL(@"A sheet that big cannot be made.");
    CGContextSetRGBFillColor(c, 0.08, 0.08, 0.09, 1);
    CGContextFillRect(c, CGRectMake(0, 0, w, h));
    AVAssetImageGenerator *g = grabber(asset, MAX(cw, ch));
    BOOL read_all = YES;
    for (int i = 0; i < n && read_all; i++) @autoreleasepool {
        double t = total * (i + 0.5) / n;
        CGImageRef image = new_picture(g, t, total);
        if (!image) { read_all = NO; break; }
        double x = gap + (i % across) * (cw + gap), y = h - (i / across + 1) * (ch + gap);
        CGContextDrawImage(c, CGRectMake(x, y, cw, ch), image);
        CGImageRelease(image);
        write_words(c, clock_words(t), x + 6, y + 6, 14);
        cbw_kit_progress((i + 1.0) / n);
    }
    if (!read_all) { CGContextRelease(c); FAIL(@"A picture could not be read. The video may be damaged."); }
    CGImageRef made = CGBitmapContextCreateImage(c);
    CGContextRelease(c);
    NSString *temp = temp_for(path, @"jpg", why);
    if (!temp) { CGImageRelease(made); return nil; }
    BOOL ok = write_picture(made, temp, NO);
    CGImageRelease(made);
    if (!ok) FAIL(@"The sheet could not be saved.");
    return placed(temp, path, stem(path, @"thumbnails"), @"jpg", @"", why);
}

static NSDictionary *to_gif(AVURLAsset *asset, NSString *path, NSDictionary *args, NSString **why) {
    CMTimeRange range = range_of(asset, args, why);
    if (!CMTIMERANGE_IS_VALID(range)) return nil;
    double fps = str(args, @"fps").doubleValue, from = secs(range.start), length = secs(range.duration), total = secs(asset.duration);
    int width = str(args, @"width").intValue;
    int n = MAX(1, (int)ceil(length * fps - 1e-6));
    CGSize s = shown_size(picture_of(asset));
    double w = MIN(width, s.width), h = round(w * s.height / s.width);
    // The whole animation is held in memory while it is made.
    double most = floor(MIN(900, 3e8 / (w * h * 4)));
    if (n > most) FAIL(@"That GIF would be too big. Choose a part of up to %@, or a smaller size.", clock_words(floor(most / fps)));
    NSString *temp = temp_for(path, @"gif", why);
    if (!temp) return nil;
    CGImageDestinationRef to = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:temp], CFSTR("com.compuserve.gif"), n, NULL);
    if (!to) FAIL(@"The GIF could not be created.");
    CGImageDestinationSetProperties(to, (__bridge CFDictionaryRef)@{(id)kCGImagePropertyGIFDictionary: @{(id)kCGImagePropertyGIFLoopCount: @0}});
    AVAssetImageGenerator *g = grabber(asset, MAX(w, h));
    BOOL read_all = YES;
    for (int i = 0; i < n && read_all; i++) @autoreleasepool {
        CGImageRef image = new_picture(g, from + i / fps, total);
        if (!image) { read_all = NO; break; }
        // Delays are whole hundredths of a second; rounding the running total keeps the length right.
        double delay = (llround((i + 1) * 100 / fps) - llround(i * 100 / fps)) / 100.0;
        CGImageDestinationAddImage(to, image, (__bridge CFDictionaryRef)@{(id)kCGImagePropertyGIFDictionary:
            @{(id)kCGImagePropertyGIFDelayTime: @(delay), (id)kCGImagePropertyGIFUnclampedDelayTime: @(delay)}});
        CGImageRelease(image);
        cbw_kit_progress(0.9 * (i + 1) / n);
    }
    if (!read_all) { CFRelease(to); FAIL(@"A picture could not be read. The video may be damaged."); }
    BOOL ok = CGImageDestinationFinalize(to);
    CFRelease(to);
    if (!ok) FAIL(@"The GIF could not be saved.");
    return placed(temp, path, path.lastPathComponent.stringByDeletingPathExtension, @"gif", @"GIFs have no sound.", why);
}

static NSDictionary *gif_frames(NSString *path, NSString **why) {
    CGImageSourceRef from = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], NULL);
    size_t n = from ? CGImageSourceGetCount(from) : 0;
    if (!n || ![(__bridge NSString *)CGImageSourceGetType(from) isEqual:@"com.compuserve.gif"]) {
        if (from) CFRelease(from);
        FAIL(@"\"%@\" is not a GIF this Mac can read.", path.lastPathComponent);
    }
    NSString *dir = temp_for(path, @"", why);
    if (!dir) {
        CFRelease(from);
        return nil;
    }
    double total = 0;
    size_t unread = 0; // The first picture that failed, counted from 1
    for (size_t i = 0; i < n && !unread; i++) @autoreleasepool {
        NSDictionary *about = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(from, i, NULL));
        total += [about[(id)kCGImagePropertyGIFDictionary][(id)kCGImagePropertyGIFUnclampedDelayTime] doubleValue];
        CGImageRef image = CGImageSourceCreateImageAtIndex(from, i, NULL);
        BOOL ok = image && write_picture(image, [dir stringByAppendingFormat:@"/frame %04zu.png", i + 1], YES);
        CGImageRelease(image);
        if (!ok) unread = i + 1;
        cbw_kit_progress((i + 1.0) / n);
    }
    CFRelease(from);
    if (unread) FAIL(@"Picture %zu of the GIF could not be read.", unread);
    return placed(dir, path, stem(path, @"frames"), @"", [NSString stringWithFormat:@"%zu pictures, %.2f seconds in all.", n, total], why);
}

static NSDictionary *details(AVURLAsset *asset, NSString *path) {
    AVAssetTrack *track = picture_of(asset);
    CGSize s = shown_size(track);
    NSMutableArray *rows = [NSMutableArray array];
    void (^row)(NSString *, NSString *) = ^(NSString *label, NSString *value) { [rows addObject:@{@"label": label, @"value": value}]; };
    row(@"Length", clock_words(secs(asset.duration)));
    row(@"Size on screen", [NSString stringWithFormat:@"%d x %d", (int)s.width, (int)s.height]);
    int turns = turns_of(track.preferredTransform);
    if (turns) row(@"Turned", [NSString stringWithFormat:@"Stored sideways or upside down, shown turned %d°", turns * 90]);
    // A phone's frames do not all last the same.
    double shortest = 1e9, longest = 0;
    AVSampleCursor *cursor = track.canProvideSampleCursors ? [track makeSampleCursorAtFirstSampleInDecodeOrder] : nil;
    for (int i = 0; cursor && i < 3000; i++) {
        double d = secs(cursor.currentSampleDuration);
        if ([cursor stepInDecodeOrderByCount:1] != 1) break;
        if (d > 0) shortest = MIN(shortest, d), longest = MAX(longest, d);
    }
    NSString *fps = [NSString stringWithFormat:@"%.4g", round(track.nominalFrameRate * 1000) / 1000];
    row(@"Frames a second", longest > shortest * 1.2 ? [NSString stringWithFormat:@"%@ on average (it varies)", fps] : fps);
    row(@"Picture", codec_words(codec_of(track)));
    row(@"Colours", is_hdr(track) ? @"HDR" : @"Ordinary (SDR)");
    NSArray<AVAssetTrack *> *sounds = [asset tracksWithMediaType:AVMediaTypeAudio];
    if (!sounds.count) row(@"Sound", @"None");
    for (NSUInteger i = 0; i < sounds.count; i++) {
        CMFormatDescriptionRef f = format_of(sounds[i]);
        const AudioStreamBasicDescription *a = f ? CMAudioFormatDescriptionGetStreamBasicDescription(f) : NULL;
        if (!a) continue;
        row(sounds.count > 1 ? [NSString stringWithFormat:@"Sound track %lu", i + 1] : @"Sound",
            [NSString stringWithFormat:@"%@, %g kHz, %@", codec_words(a->mFormatID), a->mSampleRate / 1000,
                a->mChannelsPerFrame == 1 ? @"mono" : a->mChannelsPerFrame == 2 ? @"stereo" : [NSString stringWithFormat:@"%u channels", a->mChannelsPerFrame]]);
    }
    row(@"File size", size_words(bytes_of(path)));
    row(@"Data rate", [NSString stringWithFormat:@"%.2f Mbit a second", bytes_of(path) * 8 / secs(asset.duration) / 1e6]);
    for (AVMetadataItem *item in asset.commonMetadata) {
        if (!item.stringValue.length) continue;
        if ([item.commonKey isEqual:AVMetadataCommonKeyCreationDate]) row(@"Made on", item.stringValue);
        if ([item.commonKey isEqual:AVMetadataCommonKeyModel]) row(@"Camera", item.stringValue);
        if ([item.commonKey isEqual:AVMetadataCommonKeyLocation]) row(@"Place (saved in the file)", item.stringValue);
    }
    return @{@"answer": [NSString stringWithFormat:@"%d x %d, %@", (int)s.width, (int)s.height, clock_words(secs(asset.duration))], @"rows": rows};
}

NSDictionary *cbw_kit_video(NSString *job, NSDictionary *args, NSString **why) {
    NSString *path = str(args, @"file");
    if ([job isEqualToString:@"join"]) return join([str(args, @"files") componentsSeparatedByString:@"\n"], why);
    if ([job isEqualToString:@"gif-frames"]) return gif_frames(path, why);
    AVURLAsset *asset = open_video(path, why);
    if (!asset) return nil;
    if ([job isEqualToString:@"trim"]) return trim(asset, path, args, why);
    if ([job isEqualToString:@"compress"]) return compress(asset, path, args, why);
    if ([job isEqualToString:@"resize"]) return resize(asset, path, args, why);
    if ([job isEqualToString:@"crop"]) return crop(asset, path, args, why);
    if ([job isEqualToString:@"rotate"]) return turn(asset, path, args, why);
    if ([job isEqualToString:@"speed"]) return speed_up(asset, path, args, why);
    if ([job isEqualToString:@"mute"]) return mute(asset, path, why);
    if ([job isEqualToString:@"convert"]) return convert(asset, path, args, why);
    if ([job isEqualToString:@"frames"]) return frames(asset, path, args, why);
    if ([job isEqualToString:@"sheet"]) return sheet(asset, path, args, why);
    if ([job isEqualToString:@"gif"]) return to_gif(asset, path, args, why);
    if ([job isEqualToString:@"details"]) return details(asset, path);
    FAIL(@"This tool is missing.");
}
