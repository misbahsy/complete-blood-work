// Run: clang -fobjc-arc -framework AppKit -framework IOKit native/shell_mac_tests.m -o build/native_tests && build/native_tests
#include "shell_mac.m"

#define CHECK(ok) do { if (!(ok)) { fprintf(stderr, "failed: %s (line %d)\n", #ok, __LINE__); exit(1); } } while (0)

@interface FakeDrag : NSObject
@property NSPasteboard *draggingPasteboard;
@end
@implementation FakeDrag
@end

static BOOL drop(CbwDropView *view, NSArray<id<NSPasteboardWriting>> *items) {
    FakeDrag *drag = [FakeDrag new];
    drag.draggingPasteboard = [NSPasteboard pasteboardWithUniqueName];
    [drag.draggingPasteboard clearContents];
    [drag.draggingPasteboard writeObjects:items];
    BOOL ok = [view performDragOperation:(id<NSDraggingInfo>)drag];
    [drag.draggingPasteboard releaseGlobally];
    return ok;
}

int main(void) {
    @autoreleasepool {
        CHECK(cbw_shell_start() == -1);
        [NSApplication sharedApplication];
        int32_t fd = cbw_shell_start();
        CHECK(fd >= 0 && cbw_shell_start() == fd);
        CHECK(cbw_shell_next_event() == 0);

        NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 200, 200)
            styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:YES];
        window.releasedWhenClosed = NO;
        CHECK(cbw_shell_accept_drops() == 1 && cbw_shell_accept_drops() == 1);
        CHECK(window.contentView.subviews.count == 1);
        CbwDropView *view = window.contentView.subviews[0];
        CHECK([view.registeredDraggedTypes containsObject:NSPasteboardTypeFileURL]);
        CHECK([view hitTest:NSMakePoint(50, 50)] == nil);

        CHECK(drop(view, @[[NSURL fileURLWithPath:@"/tmp/Résumé 1.pdf"], [NSURL fileURLWithPath:@"/tmp/b.png"]]));
        CHECK(cbw_shell_next_event() == CBW_EV_DROP && cbw_shell_next_event() == 0);
        uint8_t out[64];
        uint64_t len = cbw_shell_drop_len();
        CHECK(cbw_shell_take_drop(out, len - 1) == 0);
        CHECK(cbw_shell_take_drop(out, sizeof(out)) == len);
        CHECK(cbw_shell_take_drop(out, sizeof(out)) == 0);
        // macOS stores the accents as separate characters, so compare the text and not the bytes.
        NSString *paths = [[NSString alloc] initWithBytes:out length:len encoding:NSUTF8StringEncoding];
        CHECK([paths.precomposedStringWithCanonicalMapping isEqualToString:@"/tmp/Résumé 1.pdf\0/tmp/b.png"]);

        CHECK(!drop(view, @[[NSURL URLWithString:@"https://example.com"], @"text"]));
        CHECK(cbw_shell_next_event() == 0);
        CHECK(cbw_shell_stay_awake(600) == 1 && g_awake != kIOPMNullAssertionID);
        IOPMAssertionID first = g_awake;
        CHECK(cbw_shell_stay_awake(0) == 1 && g_awake != first);
        CFDictionaryRef gone = IOPMAssertionCopyProperties(first);
        CHECK(gone == NULL);
        CFDictionaryRef held = IOPMAssertionCopyProperties(g_awake);
        CHECK(held != NULL);
        CFRelease(held);
        cbw_shell_allow_sleep();
        cbw_shell_allow_sleep();
        CHECK(g_awake == kIOPMNullAssertionID);

        // The menu offers to stop only while recording, and the icon says which of the two states wins.
        NSMenuItem *stop = [g_menu itemAtIndex:0];
        CHECK([stop.title isEqualToString:@"Stop recording"] && stop.hidden && [g_menu itemAtIndex:1].hidden);
        CHECK(![g_menu itemAtIndex:2].hidden && g_item.button.image.template);
        cbw_shell_recording(1);
        CHECK(!stop.hidden && ![g_menu itemAtIndex:1].hidden && !g_item.button.image.template);
        CHECK([g_item.button.toolTip containsString:@"recording"]);
        CHECK(cbw_shell_stay_awake(0) == 1 && [g_item.button.toolTip containsString:@"recording"]);
        cbw_shell_recording(0);
        CHECK(stop.hidden && g_item.button.image.template && [g_item.button.toolTip containsString:@"awake"]);
        cbw_shell_recording(1);
        cbw_shell_allow_sleep();
        CHECK([g_item.button.toolTip containsString:@"recording"]);
        cbw_shell_recording(0);
        CHECK([g_item.button.toolTip isEqualToString:@"Complete Blood Work"] && g_item.button.image != nil);
        [g_menu performActionForItemAtIndex:0];
        CHECK(cbw_shell_next_event() == CBW_EV_STOP_RECORDING);

        NSPasteboard *board = [NSPasteboard pasteboardWithUniqueName];
        [board setString:@"old" forType:NSPasteboardTypeString];
        CHECK(copy_secret_to(board, @"s3cret"));
        CHECK([[board stringForType:NSPasteboardTypeString] isEqualToString:@"s3cret"]);
        CHECK([board.types containsObject:@"org.nspasteboard.ConcealedType"]);
        [board releaseGlobally];

        puts("native tests passed");
    }
    return 0;
}
