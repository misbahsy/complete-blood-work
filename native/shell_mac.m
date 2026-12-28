#include "shell_mac.h"

#import <AppKit/AppKit.h>
#include <fcntl.h>
#include <unistd.h>
#import <IOKit/pwr_mgt/IOPMLib.h>

static int g_pipe[2] = {-1, -1};
static NSStatusItem *g_item;
static NSMenu *g_menu;
static BOOL g_recording;
static id g_target;
static NSData *g_drop;
static IOPMAssertionID g_awake = kIOPMNullAssertionID;

void cbw_shell_send_event(uint8_t byte) {
    if (g_pipe[1] >= 0) (void)write(g_pipe[1], &byte, 1);
}

// Covers a view to receive file drops, and lets every click through.
@interface CbwDropView : NSView
@end

@implementation CbwDropView
- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        [self registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
    }
    return self;
}
- (NSView *)hitTest:(NSPoint)point { (void)point; return nil; }
- (BOOL)isAccessibilityElement { return NO; }
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)info {
    (void)info;
    cbw_shell_send_event(CBW_EV_DRAG_IN);
    return NSDragOperationCopy;
}
- (void)draggingExited:(id<NSDraggingInfo>)info { (void)info; cbw_shell_send_event(CBW_EV_DRAG_OUT); }
- (void)draggingEnded:(id<NSDraggingInfo>)info { (void)info; cbw_shell_send_event(CBW_EV_DRAG_OUT); }
- (BOOL)performDragOperation:(id<NSDraggingInfo>)info {
    NSArray<NSURL *> *urls = [info.draggingPasteboard readObjectsForClasses:@[NSURL.class]
                                  options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    NSMutableData *paths = [NSMutableData data];
    for (NSURL *url in urls) {
        NSData *path = [url.path dataUsingEncoding:NSUTF8StringEncoding];
        if (path.length == 0) continue;
        if (paths.length > 0) [paths appendBytes:"" length:1];
        [paths appendData:path];
    }
    if (paths.length == 0) return NO;
    g_drop = paths;
    cbw_shell_send_event(CBW_EV_DROP);
    return YES;
}
@end

@interface CbwMenuTarget : NSObject
@end

@implementation CbwMenuTarget
- (void)iconClicked:(id)sender {
    (void)sender;
    NSEvent *event = NSApp.currentEvent;
    BOOL wants_menu = event.type == NSEventTypeRightMouseUp || (event.modifierFlags & NSEventModifierFlagControl);
    if (!wants_menu) {
        cbw_shell_send_event(CBW_EV_TOGGLE);
        return;
    }
    g_item.menu = g_menu;
    [g_item.button performClick:nil];
    g_item.menu = nil;
}
- (void)menuPicked:(NSMenuItem *)sender { cbw_shell_send_event((uint8_t)sender.tag); }
- (void)quitAsked:(NSAppleEventDescriptor *)event reply:(NSAppleEventDescriptor *)reply {
    (void)event; (void)reply;
    cbw_shell_send_event(CBW_EV_QUIT);
}
- (void)openedAgain:(NSAppleEventDescriptor *)event reply:(NSAppleEventDescriptor *)reply {
    (void)event; (void)reply;
    cbw_shell_send_event(CBW_EV_OPEN);
}
@end

// Blood 0.0.25 reports quitting the app as closing its window, and ignores opening it again.
// Remove this when `ui.app.Runner` handles `ui.QUIT_APP` and `ui.EV_REOPEN`.
static void catch_quit_and_reopen(void) {
    NSAppleEventManager *events = NSAppleEventManager.sharedAppleEventManager;
    [events setEventHandler:g_target andSelector:@selector(quitAsked:reply:)
              forEventClass:kCoreEventClass andEventID:kAEQuitApplication];
    [events setEventHandler:g_target andSelector:@selector(openedAgain:reply:)
              forEventClass:kCoreEventClass andEventID:kAEReopenApplication];
    for (NSMenuItem *top in NSApp.mainMenu.itemArray) {
        for (NSMenuItem *item in top.submenu.itemArray) {
            if (![item.keyEquivalent isEqualToString:@"q"]) continue;
            item.target = g_target;
            item.action = @selector(menuPicked:);
            item.tag = CBW_EV_QUIT;
        }
    }
}

// A recording matters more than staying awake.
static void show_icon(void) {
    BOOL awake = g_awake != kIOPMNullAssertionID;
    NSString *symbol = g_recording ? @"record.circle.fill" : awake ? @"cup.and.saucer.fill" : @"drop.fill";
    NSString *tip = g_recording ? @"Complete Blood Work: recording. Click to stop."
        : awake ? @"Complete Blood Work: keeping your Mac awake" : @"Complete Blood Work";
    NSImage *image = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:tip];
    // Other icons follow the menu bar's own color; this one stays red.
    if (g_recording) image = [image imageWithSymbolConfiguration:[NSImageSymbolConfiguration configurationWithPaletteColors:@[NSColor.whiteColor, NSColor.systemRedColor]]];
    image.template = !g_recording;
    g_item.button.image = image;
    g_item.button.toolTip = tip;
}

static void add_menu_item(NSString *title, uint8_t event) {
    NSMenuItem *item = [g_menu addItemWithTitle:title action:@selector(menuPicked:) keyEquivalent:@""];
    item.target = g_target;
    item.tag = event;
}

int32_t cbw_shell_start(void) {
    if (!NSThread.isMainThread || !NSApp) return -1;
    if (g_item) return g_pipe[0];
    if (pipe(g_pipe) != 0) return -1;
    for (int i = 0; i < 2; i++) {
        fcntl(g_pipe[i], F_SETFL, O_NONBLOCK);
        fcntl(g_pipe[i], F_SETFD, FD_CLOEXEC);
    }

    g_target = [CbwMenuTarget new];
    g_menu = [NSMenu new];
    add_menu_item(@"Stop recording", CBW_EV_STOP_RECORDING);
    [g_menu addItem:NSMenuItem.separatorItem];
    add_menu_item(@"Open Complete Blood Work", CBW_EV_OPEN);
    add_menu_item(@"Settings…", CBW_EV_SETTINGS);
    [g_menu addItem:NSMenuItem.separatorItem];
    add_menu_item(@"Quit Complete Blood Work", CBW_EV_QUIT);

    g_item = [NSStatusBar.systemStatusBar statusItemWithLength:NSSquareStatusItemLength];
    NSStatusBarButton *button = g_item.button;
    cbw_shell_recording(g_recording);
    button.target = g_target;
    button.action = @selector(iconClicked:);
    [button sendActionOn:NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp];
    [button addSubview:[[CbwDropView alloc] initWithFrame:button.bounds]];
    catch_quit_and_reopen();
    return g_pipe[0];
}

void cbw_shell_recording(uint32_t on) {
    g_recording = on != 0;
    for (int i = 0; i < 2 && i < g_menu.numberOfItems; i++) [g_menu itemAtIndex:i].hidden = !g_recording;
    show_icon();
}

uint64_t cbw_shell_accept_drops(void) {
    uint64_t count = 0;
    for (NSWindow *window in NSApp.windows) {
        if (!(window.styleMask & NSWindowStyleMaskTitled) || !window.contentView) continue;
        BOOL has_view = NO;
        for (NSView *view in window.contentView.subviews) has_view |= [view isKindOfClass:CbwDropView.class];
        if (!has_view) [window.contentView addSubview:[[CbwDropView alloc] initWithFrame:window.contentView.bounds]];
        count++;
    }
    return count;
}

uint32_t cbw_shell_next_event(void) {
    uint8_t byte = 0;
    return g_pipe[0] >= 0 && read(g_pipe[0], &byte, 1) == 1 ? byte : 0;
}

uint64_t cbw_shell_drop_len(void) { return g_drop.length; }

uint64_t cbw_shell_take_drop(uint8_t *out, uint64_t cap) {
    uint64_t len = g_drop.length;
    if (len == 0 || cap < len) return 0;
    memcpy(out, g_drop.bytes, len);
    g_drop = nil;
    return len;
}

uint32_t cbw_shell_stay_awake(uint64_t seconds) {
    IOPMAssertionID next = kIOPMNullAssertionID;
    IOReturn result = IOPMAssertionCreateWithDescription(kIOPMAssertPreventUserIdleDisplaySleep,
        CFSTR("Complete Blood Work: Keep awake"), NULL, NULL, NULL, (CFTimeInterval)seconds,
        kIOPMAssertionTimeoutActionRelease, &next);
    if (result != kIOReturnSuccess) return 0;
    cbw_shell_allow_sleep();
    g_awake = next;
    show_icon();
    return 1;
}

void cbw_shell_allow_sleep(void) {
    if (g_awake != kIOPMNullAssertionID) IOPMAssertionRelease(g_awake);
    g_awake = kIOPMNullAssertionID;
    show_icon();
}

static BOOL copy_secret_to(NSPasteboard *board, NSString *string) {
    [board prepareForNewContentsWithOptions:NSPasteboardContentsCurrentHostOnly];
    return [board setString:@"" forType:@"org.nspasteboard.ConcealedType"]
        && [board setString:string forType:NSPasteboardTypeString];
}

uint32_t cbw_shell_copy_secret(const uint8_t *text, uint64_t len) {
    NSString *string = [[NSString alloc] initWithBytes:text length:len encoding:NSUTF8StringEncoding];
    return string && copy_secret_to(NSPasteboard.generalPasteboard, string);
}

uint64_t cbw_shell_program(uint8_t *out, uint64_t cap) {
    NSData *path = [NSBundle.mainBundle.executablePath dataUsingEncoding:NSUTF8StringEncoding];
    if (cap < path.length) return 0;
    if (path.length) memcpy(out, path.bytes, path.length);
    return path.length;
}
