#include "kit_mac.h"

NSDictionary *cbw_kit_audio(NSString *job, NSDictionary *args, NSString **why) {
    (void)job; (void)args;
    *why = @"This tool is missing.";
    return nil;
}
