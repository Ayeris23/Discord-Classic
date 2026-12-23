//
//  main.m
//  Discord Classic
//
//  Created by bag.xml on 3/2/18.
//  Copyright (c) 2018 bag.xml. All rights reserved.
//

#import <UIKit/UIKit.h>
#import "DCAppDelegate.h"

#import <mach/mach_time.h>
#import <stdarg.h>

extern void DCSetConsoleLoggingEnabled(BOOL enabled);

static uint64_t DCPerfOrigin;
static double DCPerfSecondsPerTick;
static BOOL DCLaunchPerfActive;

CFTimeInterval DCPerfNow(void) {
    return (mach_absolute_time() - DCPerfOrigin) * DCPerfSecondsPerTick;
}

void DCPerfLog(NSString *category, NSString *format, ...) {
    if (!DCConsoleLoggingEnabled()) return;
    CFTimeInterval elapsed = DCPerfNow();
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSLog(@"[%@] +%.3fs %@", category, elapsed, message);
}

BOOL DCLaunchPerfIsActive(void) {
    return [NSThread isMainThread] && DCLaunchPerfActive;
}

DCLaunchPerfScope DCLaunchPerfBegin(const char *name) {
    DCLaunchPerfScope scope = { NULL, 0 };
    if (DCConsoleLoggingEnabled() && DCLaunchPerfIsActive()) {
        scope.name = name;
        scope.started = DCPerfNow();
        DCPerfLog(@"LaunchPerf", @"%s begin", name);
    }
    return scope;
}

void DCLaunchPerfEnd(DCLaunchPerfScope *scope) {
    if (scope->name) {
        DCPerfLog(@"LaunchPerf", @"%s end (%.3fs)", scope->name,
                  DCPerfNow() - scope->started);
    }
}

void DCLaunchPerfFinish(void) {
    if (!DCLaunchPerfIsActive()) return;
    DCPerfLog(@"LaunchPerf", @"first main run-loop idle after didBecomeActive (presentation proxy)");
    DCLaunchPerfActive = NO;
}

int main(int argc, char *argv[]) {
    DCPerfOrigin = mach_absolute_time();
    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    DCPerfSecondsPerTick = ((double)timebase.numer / timebase.denom) / 1e9;
    DCLaunchPerfActive = YES;
    @autoreleasepool {
        DCSetConsoleLoggingEnabled([[NSUserDefaults standardUserDefaults] boolForKey:@"developerConsoleLogging"]);
        if (DCConsoleLoggingEnabled()) {
            setenv("CA_DEBUG_TRANSACTIONS", "1", 1);
#ifdef DEBUG
            setenv("NSZombieEnabled", "YES", 1);
            setenv("NSDeallocateZombies", "YES", 1);
            setenv("MallocStackLogging", "1", 1);
            setenv("MallocStackLoggingNoCompact", "1", 1);
            setenv("NSAutoreleaseFreedObjectCheckEnabled", "YES", 1);
#endif
        }
#ifdef DEBUG
        DCPerfLog(@"LaunchPerf", @"main entered (DEBUG; memory diagnostics requested)");
#else
        DCPerfLog(@"LaunchPerf", @"main entered (Release/non-DEBUG)");
#endif
        CFTimeInterval defaultsStarted = DCPerfNow();
        [[NSUserDefaults standardUserDefaults] setBool:YES forKey:@"UIUseLegacyUI"];
        [[NSUserDefaults standardUserDefaults] synchronize];

        DCPerfLog(@"LaunchPerf", @"UIApplicationMain entry (defaults %.3fs)", DCPerfNow() - defaultsStarted);
        return UIApplicationMain(
            argc,
            argv,
            nil,
            NSStringFromClass([DCAppDelegate class])
        );
    }
}
