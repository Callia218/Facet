#import <Foundation/Foundation.h>
#include "grabkernel.h"

int main(int argc, char **argv) {
    @autoreleasepool {
        NSString *outPath = @"/tmp/debug-kernelcache.im4p";
        [[NSFileManager defaultManager] removeItemAtPath:outPath error:nil];
        NSString *build = argc > 1 ? [NSString stringWithUTF8String:argv[1]] : @"24A437";
        bool ok = grab_kernelcache_for(@"iOS", build, @"iPhone19,7",
                                       @"V64sAP", outPath);
        NSNumber *size = nil;
        [[NSURL fileURLWithPath:outPath] getResourceValue:&size
                                                   forKey:NSURLFileSizeKey
                                                    error:nil];
        printf("debug-grab result=%d size=%llu\n", ok ? 1 : 0,
               size.unsignedLongLongValue);
        return ok ? 0 : 1;
    }
}
