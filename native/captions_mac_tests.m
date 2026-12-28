// Run:  clang -fobjc-arc -Wall -Wextra -framework AppKit -framework IOKit -framework AVFoundation -framework CoreImage \
//         -framework CoreVideo -framework CoreMedia -framework ImageIO -framework Metal -framework VideoToolbox \
//         -framework QuartzCore -framework Speech native/captions_mac_tests.m -o build/captions_tests && build/captions_tests DIR
// A recording with spoken sentences, for trying the app:  build/captions_tests --fixture PATH
// The recognizer is never used and the permission never asked for: stand-ins take their places.
#define main studio_tests_main
#include "studio_mac_tests.m"
#undef main
#include "captions_mac.m"
#include <sys/stat.h>

#pragma mark - Sound

enum { RATE = 16000 };

static void add_silence(NSMutableData *s, double seconds) { [s increaseLengthBy:(size_t)llround(seconds * RATE) * sizeof(float)]; }

// A stand-in word: a third of a second of one of twenty notes, which the stand-in recognizer can name.
static void add_note(NSMutableData *s, int note) {
    size_t n = RATE * 3 / 10, at = s.length / sizeof(float);
    [s increaseLengthBy:n * sizeof(float)];
    float *p = (float *)s.mutableBytes + at;
    for (size_t i = 0; i < n; i++) p[i] = (float)(0.5 * sin(2 * M_PI * (400 + note * 100) * i / RATE));
}

// Writes one channel of sound as AAC, as the recorder does.
static void write_samples(NSString *path, NSData *samples) {
    unlink(path.fileSystemRepresentation);
    AVAssetWriter *writer = [AVAssetWriter assetWriterWithURL:[NSURL fileURLWithPath:path] fileType:AVFileTypeQuickTimeMovie error:nil];
    AVAssetWriterInput *input = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio outputSettings:@{
        AVFormatIDKey: @(kAudioFormatMPEG4AAC), AVSampleRateKey: @(RATE), AVNumberOfChannelsKey: @1, AVEncoderBitRateKey: @32000}];
    [writer addInput:input];
    CHECK([writer startWriting]);
    [writer startSessionAtSourceTime:kCMTimeZero];
    AudioStreamBasicDescription f = {RATE, kAudioFormatLinearPCM, kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, 4, 1, 4, 1, 32, 0};
    CMAudioFormatDescriptionRef format = NULL;
    CHECK(CMAudioFormatDescriptionCreate(NULL, &f, 0, NULL, 0, NULL, NULL, &format) == noErr);
    size_t total = samples.length / sizeof(float);
    for (size_t start = 0; start < total; start += RATE) @autoreleasepool {
        size_t n = MIN((size_t)RATE, total - start);
        CMBlockBufferRef block = NULL;
        CHECK(CMBlockBufferCreateWithMemoryBlock(NULL, NULL, n * 4, NULL, NULL, 0, n * 4, kCMBlockBufferAssureMemoryNowFlag, &block) == noErr);
        CMBlockBufferReplaceDataBytes((const float *)samples.bytes + start, block, 0, n * 4);
        CMSampleBufferRef s = NULL;
        CHECK(CMAudioSampleBufferCreateReadyWithPacketDescriptions(NULL, block, format, n, CMTimeMake((int64_t)start, RATE), NULL, &s) == noErr);
        wait_ready(input);
        CHECK([input appendSampleBuffer:s]);
        CFRelease(s);
        CFRelease(block);
    }
    CFRelease(format);
    [input markAsFinished];
    finish_writer(writer, path, NO, path);
}

// A sentence spoken by the Mac, without the silence around it.
static NSData *spoken(NSString *text) {
    NSString *path = in_dir([NSString stringWithFormat:@"say-%lu.aiff", text.hash]);
    run(@"/usr/bin/say", @[@"-o", path, text]);
    NSMutableData *all = [NSMutableData data];
    read_samples([NSURL fileURLWithPath:path], RATE, ^(const float *s, size_t n, __unused size_t start) {
        for (size_t i = 0; i < n; i++) [all appendBytes:s + i * 2 length:sizeof(float)];
    });
    const float *p = all.bytes;
    size_t from = 0, to = all.length / sizeof(float);
    while (from < to && fabsf(p[from]) < 0.01f) from++;
    while (to > from && fabsf(p[to - 1]) < 0.01f) to--;
    CHECK(to - from > RATE / 2);
    return [all subdataWithRange:NSMakeRange(from * sizeof(float), (to - from) * sizeof(float))];
}

static NSString *const SENTENCES[] = {
    @"Welcome to the show, everyone.", @"Today we are looking at the new recording studio.",
    @"First, press the red button to begin, and wait for the countdown to finish before you speak.",
    @"It works.", @"Now drag across the part of the screen that you want to keep.",
    @"The quick brown fox jumps over the lazy dog while seven wizards quietly watch from the hill.",
    @"Thank you, and goodbye."};

#pragma mark - Stand-ins

static SFSpeechRecognizerAuthorizationStatus g_allowed = SFSpeechRecognizerAuthorizationStatusAuthorized;
static SFSpeechRecognizerAuthorizationStatus g_answer;
static int g_asked, g_pieces, g_mode; // Mode: 0 names the notes, 1 hears nothing, 2 fails, 3 is slow, 4 notes the joins
static NSMutableArray<NSNumber *> *g_joins; // Where each piece ends, in samples
static size_t g_longest;

static SFSpeechRecognizerAuthorizationStatus fake_status(void) { return g_allowed; }
static void fake_ask(void (^then)(SFSpeechRecognizerAuthorizationStatus)) {
    g_asked++;
    then(g_answer);
}
static NSArray<NSString *> *fake_offered(void) { return @[@"de-DE", @"en-CA", @"en-US", @"fr-FR"]; }

// Names the notes that lie wholly in the piece it is handed, with times counted from the start of that piece.
static NSArray<NSDictionary *> *fake_hear(const float *s, size_t count, __unused NSString *language, __unused CapJob *job, NSString **why) {
    g_pieces++;
    if (g_mode == 4) {
        [g_joins addObject:@(g_joins.lastObject.unsignedLongValue + count)];
        return @[@{@"from": @0, @"to": @0.1, @"text": @"piece"}];
    }
    g_longest = MAX(g_longest, count);
    if (g_mode == 1) return @[];
    if (g_mode == 2) {
        *why = @"It broke.";
        return nil;
    }
    if (g_mode == 3) usleep(100000);
    NSMutableArray *words = [NSMutableArray array];
    size_t step = 80, start = 0;
    BOOL in = NO;
    for (size_t i = 0; i <= count; i += step) {
        float peak = i < count ? cap_peak(s + i, MIN(step, count - i)) : 0;
        if (peak > 0.2f && !in) in = YES, start = i;
        if (peak <= 0.2f && in) {
            in = NO;
            int crossings = 0;
            for (size_t j = start + 1; j < i; j++) crossings += (s[j - 1] < 0) != (s[j] < 0);
            double length = (double)(i - start) / RATE, pitch = crossings / 2.0 / length;
            int note = (int)llround((pitch - 400) / 100);
            if (length < 0.02) continue; // A click the compression leaves
            // Anything shorter than a whole note was cut in two.
            NSString *name = length > 0.27 && length < 0.34 ? [NSString stringWithFormat:@"n%d", note] : @"cut";
            [words addObject:@{@"from": @((double)start / RATE), @"to": @((double)i / RATE), @"text": name}];
        }
    }
    return words;
}

#pragma mark - Tests

static NSDictionary *cap_next(double timeout) {
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:timeout];
    while (!cbw_captions_result_len()) {
        CHECK([end timeIntervalSinceNow] > 0);
        pump(0.01);
    }
    NSMutableData *d = [NSMutableData dataWithLength:cbw_captions_result_len()];
    CHECK(cbw_captions_take_result(d.mutableBytes, d.length) == d.length);
    return [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
}

// The last answer of a job, after its progress, which must only grow.
static NSDictionary *cap_outcome(void) {
    double done = 0;
    for (;;) {
        NSDictionary *r = cap_next(60);
        if (![r[@"kind"] isEqual:@"progress"]) return r;
        CHECK([r[@"done"] doubleValue] >= done && [r[@"done"] doubleValue] <= 1);
        done = [r[@"done"] doubleValue];
    }
}

static void start(NSString *folder, NSString *language, BOOL system) {
    NSData *job = [NSJSONSerialization dataWithJSONObject:@{@"folder": folder, @"language": language, @"system": @(system)} options:0 error:nil];
    cbw_captions_start(job.bytes, job.length);
}

static NSString *folder_with(NSString *name, NSData *mic) {
    NSString *folder = in_dir(name);
    CHECK([NSFileManager.defaultManager createDirectoryAtPath:folder withIntermediateDirectories:NO attributes:nil error:nil]);
    if (mic) write_samples([folder stringByAppendingPathComponent:@"mic.mov"], mic);
    return folder;
}

// Cuts as a job does and returns where, in samples.
static NSArray<NSNumber *> *cuts_of(NSData *sound) {
    const float *s = sound.bytes;
    size_t total = sound.length / sizeof(float), heard = 0;
    NSMutableArray *cuts = [NSMutableArray array];
    while (heard < total) {
        size_t held = MIN(total - heard, CAP_MOST + CAP_RATE);
        size_t piece = cap_cut(s + heard, held);
        CHECK(piece > 0 && piece <= held && piece <= CAP_MOST);
        heard += piece;
        if (heard < total) [cuts addObject:@(heard)];
    }
    CHECK(heard == total);
    return cuts;
}

// Spoken sentences with pauses between them, over three minutes: no cut may fall inside one.
static void test_cuts_in_speech(void) {
    NSData *said[7];
    for (int i = 0; i < 7; i++) said[i] = spoken(SENTENCES[i]);
    double gaps[] = {0.35, 1.6, 0.2, 0.5, 3.0, 0.25};
    NSMutableData *all = [NSMutableData data];
    NSMutableArray<NSValue *> *where = [NSMutableArray array];
    for (int i = 0; all.length / sizeof(float) < 200 * RATE; i++) {
        size_t n = said[i % 7].length / sizeof(float);
        [where addObject:[NSValue valueWithRange:NSMakeRange(all.length / sizeof(float), n)]];
        [all appendData:said[i % 7]];
        add_silence(all, gaps[i % 6]);
    }
    NSArray<NSNumber *> *cuts = cuts_of(all);
    CHECK(cuts.count >= 4);
    for (NSNumber *cut in cuts) {
        for (NSValue *v in where) CHECK(!(cut.unsignedLongValue > v.rangeValue.location && cut.unsignedLongValue < NSMaxRange(v.rangeValue)));
    }
    printf("%.0f s of speech in %lu pieces, every cut between sentences\n", all.length / 4.0 / RATE, cuts.count + 1);

    // The same speech as a recording's sound, cut by a job itself.
    g_joins = [NSMutableArray array];
    g_mode = 4;
    start(folder_with(@"speech.cbwrec", all), @"en-US", NO);
    CHECK([cap_outcome()[@"kind"] isEqual:@"done"]);
    g_mode = 0;
    CHECK(g_joins.count >= 5 && llabs((long long)g_joins.lastObject.unsignedLongValue - (long long)(all.length / sizeof(float))) < RATE / 5);
    for (NSNumber *cut in [g_joins subarrayWithRange:NSMakeRange(0, g_joins.count - 1)]) {
        for (NSValue *v in where) CHECK(!(cut.unsignedLongValue > v.rangeValue.location && cut.unsignedLongValue < NSMaxRange(v.rangeValue)));
    }
    printf("as a recording: %lu pieces, every join between sentences\n", g_joins.count);

    // Sentences with no pause added at all: cuts still fall where it is quiet.
    NSMutableData *run_on = [NSMutableData data];
    for (int i = 0; run_on.length / sizeof(float) < 150 * RATE; i++) [run_on appendData:said[i % 7]];
    for (NSNumber *cut in cuts_of(run_on)) {
        size_t at = cut.unsignedLongValue;
        CHECK(cap_peak((const float *)run_on.bytes + at - 80, 160) < 0.03f);
    }
}

// Words at known times through more than three minutes, with every kind of join: each must come back once, at its time.
static void test_joins(void) {
    NSMutableData *s = [NSMutableData data];
    NSMutableArray<NSDictionary *> *want = [NSMutableArray array];
    int k = 0;
    void (^word)(double) = ^(double gap) {
        add_silence(s, gap);
        int note = (int)(want.count * 7 % 20);
        [want addObject:@{@"at": @((double)(s.length / sizeof(float)) / RATE), @"text": [NSString stringWithFormat:@"n%d", note]}];
        add_note(s, note);
    };
    for (; k < 60; k++) word(k % 9 == 8 ? 1.4 : 0.2);   // Talk with pauses
    for (k = 0; k < 250; k++) word(0.08);               // Ninety seconds without a break
    word(70);                                           // A long silence
    for (k = 0; k < 120; k++) word(k % 40 == 39 ? 2.5 : 0.3);
    add_silence(s, 2);
    NSString *folder = folder_with(@"long é.cbwrec", s);
    printf("join sample: %.0f s, %lu words\n", s.length / 4.0 / RATE, want.count);
    g_mode = 0, g_pieces = 0, g_longest = 0;
    start(folder, @"en-US", NO);
    NSDictionary *done = cap_outcome();
    CHECK([done[@"kind"] isEqual:@"done"] && [done[@"folder"] isEqual:folder]);
    NSArray<NSDictionary *> *got = done[@"words"];
    if (got.count != want.count) {
        printf("got %lu of %lu\n", got.count, want.count);
        for (NSUInteger i = 0, j = 0; i < got.count && j < want.count; i++, j++) {
            double a = [got[i][@"from"] doubleValue], b = [want[j][@"at"] doubleValue];
            if (fabs(a - b) > 0.03 || ![got[i][@"text"] isEqual:want[j][@"text"]]) {
                printf("first difference at %lu: got %s %.3f, want %s %.3f\n", i, [got[i][@"text"] UTF8String], a, [want[j][@"text"] UTF8String], b);
                break;
            }
        }
    }
    CHECK(got.count == want.count);
    for (NSUInteger i = 0; i < got.count; i++) {
        CHECK([got[i][@"text"] isEqual:want[i][@"text"]]);
        CHECK(fabs([got[i][@"from"] doubleValue] - [want[i][@"at"] doubleValue]) < 0.03);
    }
    printf("all %lu words once and on time, over %d pieces of at most %.0f s\n", got.count, g_pieces, g_longest / (double)RATE);
    CHECK(g_pieces >= 6 && g_longest <= CAP_MOST);

    // Cancelling while it listens.
    g_mode = 3;
    start(folder, @"en-US", NO);
    CHECK([cap_next(10)[@"kind"] isEqual:@"progress"]);
    cbw_captions_cancel();
    CHECK([cap_outcome()[@"kind"] isEqual:@"cancelled"]);
    pump(0.2);
    CHECK(!cbw_captions_result_len());
    g_mode = 0;
}

static void test_merge(void) {
    NSDictionary *(^w)(double, NSString *) = ^(double at, NSString *text) { return @{@"from": @(at), @"to": @(at + 0.4), @"text": text}; };
    NSMutableArray *words = [NSMutableArray array];
    cap_merge(words, @[w(0, @"one"), w(0.5, @"too")]);
    cap_merge(words, @[w(0, @"one"), w(0.5, @"two"), w(1, @"three")]); // The same stretch heard again, better
    cap_merge(words, @[]);
    cap_merge(words, @[w(4, @"four"), w(4.5, @"five")]); // The text starts over after a pause
    cap_merge(words, @[w(4.52, @"five.")]);              // A closing result for the last bit
    CHECK(([[words valueForKey:@"text"] isEqual:@[@"one", @"two", @"three", @"four", @"five."]]));

    NSString *whole = @"Hello, world. It's 5 pm!";
    NSMutableArray *ranges = [NSMutableArray array];
    for (NSString *part in @[@"Hello", @"world", @"It's", @"5"]) [ranges addObject:[NSValue valueWithRange:[whole rangeOfString:part]]];
    NSArray *got = cap_words(whole, ranges, @[@0, @1, @2, @3], @[@0.5, @0.5, @0.5, @0.5]);
    CHECK(([[got valueForKey:@"text"] isEqual:@[@"Hello,", @"world.", @"It's", @"5 pm!"]]));
    CHECK([got[1][@"from"] doubleValue] == 1 && [got[1][@"to"] doubleValue] == 1.5);
}

static void test_words_of_errors(void) {
    NSError *(^e)(NSString *, NSInteger) = ^(NSString *domain, NSInteger code) {
        return [NSError errorWithDomain:domain code:code userInfo:@{NSLocalizedDescriptionKey: @"Something odd."}];
    };
    CHECK(!cap_why(e(@"kAFAssistantErrorDomain", 1110), @"en-US") && !cap_why(e(@"kAFAssistantErrorDomain", 203), @"en-US"));
    CHECK([cap_why(e(@"kLSRErrorDomain", 201), @"en-US") containsString:@"Dictation is switched off"]);
    CHECK([cap_why(e(@"kLSRErrorDomain", 102), @"fr-FR") containsString:@"French"]);
    CHECK([cap_why(e(@"other", 7), @"en-US") containsString:@"Something odd."]);
}

static void test_languages(void) {
    NSArray *(^first)(NSString *) = ^(NSString *preferred) { return [cap_sorted(fake_offered(), preferred) valueForKey:@"id"]; };
    CHECK([first(@"en-CA")[0] isEqual:@"en-CA"] && [first(@"en-GB")[0] isEqual:@"en-US"] && [first(@"fr-CA")[0] isEqual:@"fr-FR"]);
    CHECK([first(@"ja-JP") count] == 4 && [first(@"de-DE")[0] isEqual:@"de-DE"]);
    cbw_captions_languages();
    NSArray *listed = cap_next(10)[@"languages"];
    CHECK(listed.count == 4 && [listed[0][@"name"] containsString:@"English"]);
}

static void test_permission(void) {
    NSString *folder = in_dir(@"long é.cbwrec");
    g_allowed = SFSpeechRecognizerAuthorizationStatusDenied;
    start(folder, @"en-US", NO);
    NSDictionary *r = cap_outcome();
    CHECK([r[@"problem"] isEqual:@"denied"] && [r[@"why"] containsString:@"Speech Recognition"] && g_asked == 0);
    g_allowed = SFSpeechRecognizerAuthorizationStatusNotDetermined;
    g_answer = SFSpeechRecognizerAuthorizationStatusDenied;
    start(folder, @"en-US", NO);
    CHECK([cap_outcome()[@"problem"] isEqual:@"denied"] && g_asked == 1);
    g_answer = SFSpeechRecognizerAuthorizationStatusAuthorized;
    g_mode = 1;
    start(folder, @"en-US", NO);
    CHECK([cap_outcome()[@"why"] containsString:@"No speech was found"] && g_asked == 2);
    g_allowed = SFSpeechRecognizerAuthorizationStatusAuthorized;
}

static void test_nothing_to_hear(void) {
    NSString *folder = in_dir(@"long é.cbwrec");
    g_mode = 2;
    start(folder, @"en-US", NO);
    CHECK([cap_outcome()[@"why"] isEqual:@"It broke."]);
    g_mode = 0;
    start(folder, @"it-IT", NO);
    CHECK([cap_outcome()[@"why"] containsString:@"Italian"]);
    start(folder, @"en-US", YES);
    CHECK([cap_outcome()[@"why"] containsString:@"no Mac sound"]);
    start(folder_with(@"mute.cbwrec", nil), @"en-US", NO);
    CHECK([cap_outcome()[@"why"] containsString:@"no microphone sound"]);
    NSMutableData *flat = [NSMutableData data];
    add_silence(flat, 100);
    g_pieces = 0;
    start(folder_with(@"flat.cbwrec", flat), @"en-US", NO);
    CHECK([cap_outcome()[@"why"] containsString:@"silent"] && g_pieces == 0);
    NSString *broken = folder_with(@"broken.cbwrec", nil);
    [@"not a movie" writeToFile:[broken stringByAppendingPathComponent:@"mic.mov"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
    start(broken, @"en-US", NO);
    CHECK([cap_outcome()[@"kind"] isEqual:@"failed"]);
    // Mac sound is heard from its own file.
    NSMutableData *one = [NSMutableData data];
    add_silence(one, 1);
    add_note(one, 3);
    add_silence(one, 1);
    write_samples([folder_with(@"mac.cbwrec", nil) stringByAppendingPathComponent:@"system.mov"], one);
    start(in_dir(@"mac.cbwrec"), @"en-US", YES);
    CHECK([cap_outcome()[@"words"][0][@"text"] isEqual:@"n3"]);
}

static void save(NSString *path, NSString *text) {
    NSData *d = [text dataUsingEncoding:NSUTF8StringEncoding];
    cbw_captions_save((const uint8_t *)path.UTF8String, strlen(path.UTF8String), d.bytes, d.length);
}

static void test_save(void) {
    NSString *folder = in_dir(@"subtitles");
    CHECK([NSFileManager.defaultManager createDirectoryAtPath:folder withIntermediateDirectories:NO attributes:nil error:nil]);
    NSString *path = [folder stringByAppendingPathComponent:@"Film é.srt"];
    save(path, @"first");
    CHECK([cap_next(10)[@"path"] isEqual:path]);
    save(path, @"second");
    NSString *other = cap_next(10)[@"path"];
    CHECK([other.lastPathComponent.precomposedStringWithCanonicalMapping isEqual:@"Film é 2.srt"]);
    CHECK([[NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil] isEqual:@"first"]);
    CHECK([[NSString stringWithContentsOfFile:other encoding:NSUTF8StringEncoding error:nil] isEqual:@"second"]);
    CHECK(files_in(folder).count == 2);
    chmod(folder.fileSystemRepresentation, 0500);
    save([folder stringByAppendingPathComponent:@"new.srt"], @"x");
    CHECK([cap_next(10)[@"kind"] isEqual:@"unsaved"]);
    chmod(folder.fileSystemRepresentation, 0700);
    CHECK(files_in(folder).count == 2);
}

int main(int argc, __unused char **argv) {
    @autoreleasepool {
        setvbuf(stdout, NULL, _IOLBF, 0);
        [NSApplication sharedApplication];
        NSArray<NSString *> *args = NSProcessInfo.processInfo.arguments;
        cap_status_of = fake_status;
        cap_ask = fake_ask;
        cap_hear = fake_hear;
        cap_offered = fake_offered;
        if (argc >= 3 && [args[1] isEqual:@"--fixture"]) {
            g_dir = [args[2] stringByDeletingLastPathComponent];
            NSMutableData *all = [NSMutableData data];
            add_silence(all, 0.5);
            for (int i = 0; i < 7; i++) {
                [all appendData:spoken(SENTENCES[i])];
                add_silence(all, 1);
            }
            write_fixture(args[2], ceil(all.length / 4.0 / RATE), 2880, 1800, 30, NO);
            write_samples([args[2] stringByAppendingPathComponent:@"mic.mov"], all);
            return 0;
        }
        CHECK(argc == 2);
        g_dir = [args[1] stringByAppendingPathComponent:[NSString stringWithFormat:@"captions-%d", getpid()]];
        CHECK([NSFileManager.defaultManager createDirectoryAtPath:g_dir withIntermediateDirectories:YES attributes:nil error:nil]);
        struct { const char *name; void (*test)(void); } tests[] = {
            {"merging results", test_merge}, {"errors", test_words_of_errors}, {"languages", test_languages},
            {"cuts in speech", test_cuts_in_speech}, {"joins", test_joins}, {"permission", test_permission},
            {"nothing to hear", test_nothing_to_hear}, {"subtitle files", test_save}};
        for (size_t i = 0; i < sizeof tests / sizeof *tests; i++) {
            CFTimeInterval at = CACurrentMediaTime();
            tests[i].test();
            printf("ok: %s (%.1f s)\n", tests[i].name, CACurrentMediaTime() - at);
        }
        puts("ok");
    }
    return 0;
}
