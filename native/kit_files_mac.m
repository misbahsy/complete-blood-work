#include "kit_mac.h"

// Runs one of the Mac's own command line tools and waits for it.
static BOOL ran(NSString *tool, NSArray<NSString *> *args, NSString *folder) {
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:tool];
    task.arguments = args;
    if (folder) task.currentDirectoryURL = [NSURL fileURLWithPath:folder];
    task.standardOutput = task.standardError = NSFileHandle.fileHandleWithNullDevice;
    if (![task launchAndReturnError:nil]) return NO;
    [task waitUntilExit];
    return task.terminationStatus == 0;
}

static NSDictionary *zip(NSDictionary *args, NSString **why) {
    NSArray<NSString *> *files = args[@"files"];
    for (NSString *file in files) if (access(file.fileSystemRepresentation, R_OK) != 0) {
        *why = [NSString stringWithFormat:@"\"%@\" could not be opened. It may have been moved.", file.lastPathComponent];
        return nil;
    }
    NSString *folder = files.firstObject.stringByDeletingLastPathComponent;
    NSString *temp = cbw_kit_temp(folder, @"zip");
    if (!temp) { *why = @"The ZIP cannot be saved next to those files. Try copying them to another folder first."; return nil; }
    NSUInteger done = 0;
    for (NSString *file in files) {
        // -y keeps shortcuts as shortcuts; -X leaves out who owned the files.
        if (!ran(@"/usr/bin/zip", @[@"-r", @"-q", @"-y", @"-X", temp, [@"./" stringByAppendingString:file.lastPathComponent], @"-x", @"*.DS_Store"], file.stringByDeletingLastPathComponent)) {
            *why = @"The ZIP could not be made. Check that the disk is not full.";
            return nil;
        }
        cbw_kit_progress((double)++done / files.count);
    }
    NSString *made = cbw_kit_place(temp, folder, args[@"name"], @"zip");
    if (!made) { *why = @"The ZIP could not be saved."; return nil; }
    return @{@"files": @[made]};
}

NSDictionary *cbw_kit_files(NSString *job, NSDictionary *args, NSString **why) {
    if ([job isEqualToString:@"zip"]) return zip(args, why);
    *why = @"This tool is missing.";
    return nil;
}
