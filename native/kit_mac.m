#import <AppKit/AppKit.h>
#include <sandbox.h>
#include <signal.h>
#include <sys/stat.h>
#include "kit_mac.h"
#include "shell_mac.h"

#define CBW_EV_TASK 'K'
#define CBW_EV_BOX  'E'

static NSString *string_of(const uint8_t *bytes, uint64_t len) {
    return [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding] ?: @"";
}

#pragma mark - Files

static NSMutableSet<NSString *> *temps(void) {
    static NSMutableSet *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ set = [NSMutableSet set]; });
    return set;
}

static void remove_temps(void) {
    NSMutableSet *set = temps();
    @synchronized (set) {
        for (NSString *path in set) [NSFileManager.defaultManager removeItemAtPath:path error:nil];
        [set removeAllObjects];
    }
}

NSString *cbw_kit_temp(NSString *folder, NSString *ending) {
    if (access(folder.fileSystemRepresentation, W_OK) != 0) return nil;
    NSString *name = [NSString stringWithFormat:@".cbw-%@.%@", NSUUID.UUID.UUIDString, ending];
    NSString *path = [folder stringByAppendingPathComponent:name];
    NSMutableSet *set = temps();
    @synchronized (set) { [set addObject:path]; }
    return path;
}

void cbw_kit_unfinished(const uint8_t *path, uint64_t len) {
    @autoreleasepool {
        NSMutableSet *set = temps();
        @synchronized (set) { [set addObject:string_of(path, len)]; }
    }
}

NSString *cbw_kit_place(NSString *temp, NSString *folder, NSString *name, NSString *ending) {
    NSString *clean = [[name stringByReplacingOccurrencesOfString:@"/" withString:@"-"] stringByReplacingOccurrencesOfString:@":" withString:@"-"];
    if (!clean.length) clean = @"Untitled";
    for (int n = 1; n < 10000; n++) {
        NSString *leaf = n == 1 ? clean : [NSString stringWithFormat:@"%@ %d", clean, n];
        NSString *path = [folder stringByAppendingPathComponent:ending.length ? [leaf stringByAppendingPathExtension:ending] : leaf];
        if (renamex_np(temp.fileSystemRepresentation, path.fileSystemRepresentation, RENAME_EXCL) == 0) {
            NSMutableSet *set = temps();
            @synchronized (set) { [set removeObject:temp]; }
            return path;
        }
        if (errno != EEXIST) return nil;
    }
    return nil;
}

#pragma mark - Jobs

static BOOL g_helper; // This copy of the program was started to do one job
static NSData *g_reply;

void cbw_kit_progress(double done) {
    static double told = -1;
    if (!g_helper || (done < 1 && done - told < 0.01)) return;
    told = done;
    fprintf(stderr, "progress %.3f\n", MAX(0, MIN(1, done)));
}

uint64_t cbw_kit_call(const uint8_t *job, uint64_t job_len, const uint8_t *args, uint64_t args_len) {
    @autoreleasepool {
        NSString *name = string_of(job, job_len), *why = nil;
        if ([name isEqualToString:@"helper"]) {
            g_helper = YES;
            g_reply = [@"{}" dataUsingEncoding:NSUTF8StringEncoding];
            return g_reply.length;
        }
        if ([name isEqualToString:@"broker"]) {
            NSData *said = cbw_ai_broker_ask([NSData dataWithBytes:args length:args_len]);
            g_reply = said ?: [@"{\"error\":\"AI tools could not start. Restart your agent and try again.\"}" dataUsingEncoding:NSUTF8StringEncoding];
            return g_reply.length;
        }
        NSUInteger dot = [name rangeOfString:@"."].location;
        NSString *kind = dot == NSNotFound ? name : [name substringToIndex:dot], *rest = dot == NSNotFound ? @"" : [name substringFromIndex:dot + 1];
        NSDictionary *given = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:args length:args_len] options:0 error:nil];
        NSDictionary *answer = nil;
        if (![given isKindOfClass:NSDictionary.class]) why = @"That request could not be read.";
        else if ([kind isEqualToString:@"images"]) answer = cbw_kit_images(rest, given, &why);
        else if ([kind isEqualToString:@"pdf"]) answer = cbw_kit_pdf(rest, given, &why);
        else if ([kind isEqualToString:@"video"]) answer = cbw_kit_video(rest, given, &why);
        else if ([kind isEqualToString:@"audio"]) answer = cbw_kit_audio(rest, given, &why);
        else if ([kind isEqualToString:@"files"]) answer = cbw_kit_files(rest, given, &why);
        else if ([kind isEqualToString:@"misc"]) answer = cbw_kit_misc(rest, given, &why);
        else if ([kind isEqualToString:@"screen"]) answer = cbw_kit_screen(rest, given, &why);
        else if ([kind isEqualToString:@"ai"]) answer = cbw_kit_ai(rest, given, &why);
        remove_temps();
        if (!answer) answer = @{@"error": why ?: @"That did not work. Please try again."};
        g_reply = [NSJSONSerialization dataWithJSONObject:answer options:0 error:nil];
        return g_reply.length;
    }
}

// Being stopped must not leave half a file behind.
static void tidy_when_stopped(int number) {
    static NSMutableArray *sources;
    if (!sources) sources = [NSMutableArray array];
    signal(number, SIG_IGN);
    dispatch_source_t source = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, (uintptr_t)number, 0, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0));
    dispatch_source_set_event_handler(source, ^{ remove_temps(); _exit(128 + number); });
    dispatch_resume(source);
    [sources addObject:source];
}

void cbw_kit_start(void) {
    tidy_when_stopped(SIGTERM);
    tidy_when_stopped(SIGINT);
    tidy_when_stopped(SIGHUP);
}

extern int sandbox_check(pid_t pid, const char *operation, int type, ...);

uint32_t cbw_kit_offline(void) {
    if (sandbox_check(getpid(), NULL, 0)) return 0; // A second sandbox is refused, with a complaint on stderr.
    char *why = NULL;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    int failed = sandbox_init("no-internet", SANDBOX_NAMED, &why);
    if (why) sandbox_free_error(why);
#pragma clang diagnostic pop
    return !failed;
}

uint64_t cbw_kit_take(uint8_t *out, uint64_t cap) {
    uint64_t len = g_reply.length;
    if (cap < len) return 0;
    if (len) memcpy(out, g_reply.bytes, len);
    g_reply = nil;
    return len;
}

#pragma mark - The second copy

static NSTask *g_task;
static uint64_t g_turn;
static double g_done;
static NSMutableArray<NSData *> *g_results;

void cbw_task_cancel(void) {
    g_turn++;
    if (g_task.running) [g_task terminate];
    g_task = nil;
    g_done = 0;
}

// On the main thread, where all of this lives.
static void ended(uint64_t token, uint64_t turn, NSData *said) {
    if (turn != g_turn) return;
    g_task = nil;
    id out = said.length ? [NSJSONSerialization JSONObjectWithData:said options:0 error:nil] : nil;
    if (!out) out = @{@"error": @"This tool stopped unexpectedly. Your files were not changed."};
    if (!g_results) g_results = [NSMutableArray array];
    [g_results addObject:[NSJSONSerialization dataWithJSONObject:@{@"token": @(token), @"reply": out} options:0 error:nil]];
    cbw_shell_send_event(CBW_EV_TASK);
}

void cbw_task_start(uint64_t token, const uint8_t *request, uint64_t len) {
    cbw_task_cancel();
    uint64_t turn = g_turn;
    NSData *asked = [NSData dataWithBytes:request length:len];
    NSTask *task = [NSTask new];
    task.executableURL = NSBundle.mainBundle.executableURL;
    task.arguments = @[@"run-json"];
    task.qualityOfService = NSQualityOfServiceUserInitiated;
    NSPipe *in = [NSPipe pipe], *out = [NSPipe pipe], *err = [NSPipe pipe];
    task.standardInput = in;
    task.standardOutput = out;
    task.standardError = err;
    err.fileHandleForReading.readabilityHandler = ^(NSFileHandle *from) {
        NSData *data = from.availableData;
        if (!data.length) { from.readabilityHandler = nil; return; }
        NSString *words = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        NSRange last = [words rangeOfString:@"progress " options:NSBackwardsSearch];
        if (last.location == NSNotFound) return;
        double done = [words substringFromIndex:NSMaxRange(last)].doubleValue;
        dispatch_async(dispatch_get_main_queue(), ^{ if (turn == g_turn) g_done = done; });
    };
    if (![task launchAndReturnError:nil]) {
        dispatch_async(dispatch_get_main_queue(), ^{ ended(token, turn, nil); });
        return;
    }
    g_task = task;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        fcntl(in.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1);
        [in.fileHandleForWriting writeData:asked error:nil];
        [in.fileHandleForWriting closeAndReturnError:nil];
        NSData *said = [out.fileHandleForReading readDataToEndOfFileAndReturnError:nil];
        [task waitUntilExit];
        dispatch_async(dispatch_get_main_queue(), ^{ ended(token, turn, task.terminationStatus == 0 ? said : nil); });
    });
}

double cbw_task_progress(void) { return g_done; }
uint64_t cbw_task_result_len(void) { return g_results.firstObject.length; }

uint64_t cbw_task_take_result(uint8_t *out, uint64_t cap) {
    NSData *first = g_results.firstObject;
    if (!first || cap < first.length) return 0;
    memcpy(out, first.bytes, first.length);
    [g_results removeObjectAtIndex:0];
    return first.length;
}

#pragma mark - Text boxes

@interface CbwBox : NSObject <NSTextViewDelegate>
@end

@implementation CbwBox {
@public
    NSScrollView *scroll;
    NSTextView *view;
}
- (void)textDidChange:(NSNotification *)note { (void)note; cbw_shell_send_event(CBW_EV_BOX); }
@end

#define BOXES 6 // Five to type in and one for the answer
static CbwBox *g_boxes[BOXES];

static CbwBox *box_at(uint32_t i) {
    if (i >= BOXES) return nil;
    if (g_boxes[i]) return g_boxes[i];
    CbwBox *box = [CbwBox new];
    NSScrollView *scroll = [NSTextView scrollableTextView];
    NSTextView *view = scroll.documentView;
    scroll.drawsBackground = view.drawsBackground = NO;
    scroll.borderType = NSNoBorder;
    scroll.autohidesScrollers = YES;
    view.richText = NO;
    view.font = [NSFont monospacedSystemFontOfSize:13 weight:NSFontWeightRegular];
    view.textContainerInset = NSMakeSize(7, 9);
    view.allowsUndo = YES;
    // Tools need the text exactly as it was typed.
    view.automaticQuoteSubstitutionEnabled = view.automaticDashSubstitutionEnabled = NO;
    view.automaticTextReplacementEnabled = view.automaticSpellingCorrectionEnabled = NO;
    view.delegate = box;
    box->scroll = scroll;
    box->view = view;
    return g_boxes[i] = box;
}

static NSWindow *main_window(void) {
    for (NSWindow *window in NSApp.windows) if ((window.styleMask & NSWindowStyleMaskTitled) && window.contentView && ![window isKindOfClass:NSPanel.class]) return window;
    return nil;
}

void cbw_box_show(uint32_t i, double x, double y, double w, double h, uint32_t can_edit, uint32_t dark) {
    CbwBox *box = box_at(i);
    NSView *root = main_window().contentView;
    if (!box || !root) return;
    if (box->scroll.superview != root) [root addSubview:box->scroll];
    NSRect frame = NSMakeRect(x, root.isFlipped ? y : root.bounds.size.height - y - h, w, h);
    if (!NSEqualRects(box->scroll.frame, frame)) box->scroll.frame = frame;
    box->scroll.appearance = [NSAppearance appearanceNamed:dark ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua];
    box->view.editable = can_edit != 0;
    box->view.textColor = NSColor.labelColor;
    box->scroll.hidden = NO;
}

void cbw_box_hide(uint32_t i) {
    if (i >= BOXES || !g_boxes[i] || g_boxes[i]->scroll.hidden) return;
    CbwBox *box = g_boxes[i];
    if (box->scroll.window.firstResponder == box->view) [box->scroll.window makeFirstResponder:box->scroll.superview];
    box->scroll.hidden = YES;
}

void cbw_box_set(uint32_t i, const uint8_t *text, uint64_t len) {
    CbwBox *box = box_at(i);
    NSString *words = string_of(text, len);
    if (!box || [box->view.string isEqualToString:words]) return;
    box->view.string = words;
    [box->view.undoManager removeAllActionsWithTarget:box->view.textStorage];
}

uint64_t cbw_box_len(uint32_t i) { return i < BOXES && g_boxes[i] ? [g_boxes[i]->view.string lengthOfBytesUsingEncoding:NSUTF8StringEncoding] : 0; }

uint64_t cbw_box_take(uint32_t i, uint8_t *out, uint64_t cap) {
    if (i >= BOXES || !g_boxes[i]) return 0;
    NSData *data = [g_boxes[i]->view.string dataUsingEncoding:NSUTF8StringEncoding];
    if (cap < data.length) return 0;
    if (data.length) memcpy(out, data.bytes, data.length);
    return data.length;
}
