#include <stdatomic.h>
// Real process interruption and recovery with disposable filesystem fixtures.
#define WQ_ACCESS_TESTING 1
#import "../WQAccess.m"
#import "../WQScanTask.h"
#include <stdlib.h>
SecTaskRef SecTaskCreateFromSelf(CFAllocatorRef allocator) { (void)allocator; return NULL; }
CFTypeRef SecTaskCopyValueForEntitlement(SecTaskRef task, CFStringRef entitlement, CFErrorRef *error)
{ (void)task; (void)entitlement; (void)error; return NULL; }
static void check(BOOL ok, NSString *name)
{
    if (!ok) { fprintf(stderr, "FAIL: %s\n", name.UTF8String); exit(1); }
    printf("PASS: %s\n", name.UTF8String);
}
static void child(NSString *mode, NSString *base, int expected)
{
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:NSProcessInfo.processInfo.arguments[0]];
    task.arguments = @[mode, base];
    check([task launchAndReturnError:nil], @"launch isolated recovery process");
    [task waitUntilExit];
    check(task.terminationStatus == expected, [@"child exit: " stringByAppendingString:mode]);
}
int main(int argc, const char *argv[])
{
    @autoreleasepool {
        if (argc > 2) {
            NSString *mode = @(argv[1]), *base = @(argv[2]);
            if ([mode isEqual:@"measure-crash"]) {
                __block NSUInteger steps = 0;
                wq_measure_tree_resumable(base, @"recovery", @"job1", nil, NULL, ^(void (^work)(void)) {
                    if (++steps == 3) _exit(23); // root committed; first child has not been measured
                    work();
                });
                return 1;
            }
            if ([mode isEqual:@"measure-resume"]) {
                unsigned long long size = 0;
                check(wq_measure_tree_resumable(base, @"recovery", @"job1", nil, &size, ^(void (^work)(void)) { work(); }) == WQMeasureResultKnown,
                      @"resume after process termination");
                // Space on disk since #110. "one" was as small as "two" when the
                // root was measured (one block each); it has grown since, and
                // reusing the root's bytes means the growth isn't counted.
                struct stat two;
                check(lstat([base stringByAppendingPathComponent:@"nested/two"].fileSystemRepresentation, &two) == 0, @"stat fixture");
                check(size == 2 * wq_allocated_size(&two), @"completed root bytes reused, child counted once");
                return 0;
            }
            if ([mode isEqual:@"task-crash"]) {
                WQScanTask *task = [WQScanTask taskNamed:base];
                NSUInteger generation = [task beginFresh:YES cancel:^{}];
                [task finish:@{@"rows": @[@"old"]} generation:generation];
                [task beginFresh:YES cancel:^{}];
                _exit(24); // no termination callback: unfinished task is already durable
            }
            WQScanTask *task = [WQScanTask taskNamed:base];
            if ([mode isEqual:@"task-pause"]) {
                [task beginFresh:YES cancel:^{}];
                [task pause];
                return 0;
            }
            if ([mode isEqual:@"task-paused-reopen"]) {
                check(task.userPaused && !task.running && !task.interrupted, @"user pause survives restart without auto-resume");
                NSString *identifier = task.identifier;
                [task beginFresh:NO cancel:^{}];
                check([identifier isEqual:task.identifier], @"explicit resume retains paused task checkpoints");
                return 0;
            }
            if ([mode isEqual:@"task-resume"]) {
                check(task.interrupted && !task.running, @"new process distinguishes interrupted from running");
                NSString *identifier = task.identifier;
                check([task.result[@"rows"] isEqual:@[@"old"]], @"refresh interruption retains previous result");
                NSUInteger generation = [task beginFresh:NO cancel:^{}];
                check([identifier isEqual:task.identifier], @"resume retains task identity");
                [task finish:@{@"rows": @[@"new"]} generation:generation];
            } else {
                check(!task.interrupted && !task.running && [task.result[@"rows"] isEqual:@[@"new"]],
                      @"completed result survives another process launch without a new scan");
            }
            return 0;
        }
        NSString *base = [NSTemporaryDirectory().stringByResolvingSymlinksInPath stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        NSFileManager *fm = NSFileManager.defaultManager;
        [fm createDirectoryAtPath:[base stringByAppendingPathComponent:@"nested"] withIntermediateDirectories:YES attributes:nil error:nil];
        [@"12345" writeToFile:[base stringByAppendingPathComponent:@"one"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
        [@"1234567" writeToFile:[base stringByAppendingPathComponent:@"nested/two"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
        child(@"measure-crash", base, 23);
        // Existing measured bytes may be historical; resume must not secretly redo them.
        // Several blocks, so the change shows in the space on disk too.
        [[@"" stringByPaddingToLength:100000 withString:@"1234567890" startingAtIndex:0]
            writeToFile:[base stringByAppendingPathComponent:@"one"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
        child(@"measure-resume", base, 0);
        struct stat grown, two;
        lstat([base stringByAppendingPathComponent:@"one"].fileSystemRepresentation, &grown);
        lstat([base stringByAppendingPathComponent:@"nested/two"].fileSystemRepresentation, &two);
        check(wq_allocated_size(&grown) > wq_allocated_size(&two), @"the grown file takes more space");
        unsigned long long size = 0;
        check(wq_measure_tree_resumable(base, @"recovery", @"job2", nil, &size, ^(void (^work)(void)) { work(); }) == WQMeasureResultKnown &&
              size == wq_allocated_size(&grown) + wq_allocated_size(&two),
              @"explicit fresh task recomputes changed bytes");
        NSString *old = [base stringByAppendingString:@"-old"];
        [fm moveItemAtPath:base toPath:old error:nil];
        [fm createDirectoryAtPath:base withIntermediateDirectories:YES attributes:nil error:nil];
        [@"x" writeToFile:[base stringByAppendingPathComponent:@"replacement"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
        struct stat replacement;
        lstat([base stringByAppendingPathComponent:@"replacement"].fileSystemRepresentation, &replacement);
        check(wq_measure_tree_resumable(base, @"recovery", @"job2", nil, &size, ^(void (^work)(void)) { work(); }) == WQMeasureResultKnown &&
              size == wq_allocated_size(&replacement),
              @"replaced root rejects saved identity and byte count");
        // A checkpoint from before sizes counted space on disk (no units): its
        // subtotal is in file lengths and must not be resumed (review Dec 19).
        NSString *upgrade = [base stringByAppendingString:@"-upgrade"];
        [fm createDirectoryAtPath:[upgrade stringByAppendingPathComponent:@"sub"] withIntermediateDirectories:YES attributes:nil error:nil];
        [@"a" writeToFile:[upgrade stringByAppendingPathComponent:@"top"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
        [@"b" writeToFile:[upgrade stringByAppendingPathComponent:@"sub/inner"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
        struct stat upgradeRoot, top, inner;
        lstat(upgrade.fileSystemRepresentation, &upgradeRoot);
        lstat([upgrade stringByAppendingPathComponent:@"top"].fileSystemRepresentation, &top);
        lstat([upgrade stringByAppendingPathComponent:@"sub/inner"].fileSystemRepresentation, &inner);
        check(WQScanJournalSave([NSString stringWithFormat:@"measure:upgrade:%@", upgrade],
                                @{@"task": @"job3", @"identity": wq_measure_identity(&upgradeRoot),
                                  @"pending": @[[upgrade stringByAppendingPathComponent:@"sub"]],
                                  @"bytes": @1, @"limited": @NO}), @"seed an old-format checkpoint");
        size = 0;
        check(wq_measure_tree_resumable(upgrade, @"upgrade", @"job3", nil, &size, ^(void (^work)(void)) { work(); }) == WQMeasureResultKnown &&
              size == wq_allocated_size(&top) + wq_allocated_size(&inner),
              @"an old-format checkpoint is measured again, not mixed with space on disk");
        // Journal saves from many threads at once all land; a journal
        // folder removed under a running app is set up again (review Dec 19).
        __block _Atomic int saved = 0;
        dispatch_apply(16, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^(size_t i) {
            if (WQScanJournalSave([NSString stringWithFormat:@"concurrent:%zu", i], @{@"i": @(i)})) atomic_fetch_add(&saved, 1);
        });
        check(atomic_load(&saved) == 16, @"concurrent journal saves all land");
        check([fm removeItemAtPath:WQScanJournalDirectory() error:nil], @"remove the journal folder");
        check(WQScanJournalSave(@"after-removal", @{@"x": @1}) && [WQScanJournalLoad(@"after-removal")[@"x"] isEqual:@1],
              @"a removed journal folder is set up again on the next save");
        for (size_t i = 0; i < 16; i++) WQScanJournalRemove([NSString stringWithFormat:@"concurrent:%zu", i]);
        WQScanJournalRemove(@"after-removal");
        child(@"task-crash", base, 24);
        child(@"task-resume", base, 0);
        child(@"task-completed", base, 0);
        child(@"task-pause", base, 0);
        child(@"task-paused-reopen", base, 0);
        // Review de650ed: start and pause save only the small state; the
        // result is written when a scan finishes.
        NSString *splitName = [base stringByAppendingString:@"-split"];
        WQScanTask *split = [WQScanTask taskNamed:splitName];
        NSUInteger splitGeneration = [split beginFresh:YES cancel:^{}];
        [split finish:@{@"rows": @[@"kept"]} generation:splitGeneration];
        NSString *resultPath = WQScanJournalPath([@"task-result:" stringByAppendingString:splitName]);
        NSDictionary *resultFile = [fm attributesOfItemAtPath:resultPath error:nil];
        NSData *resultBytes = [NSData dataWithContentsOfFile:resultPath];
        usleep(20000);
        [split beginFresh:YES cancel:^{}];
        [split pause];
        check([[NSData dataWithContentsOfFile:resultPath] isEqualToData:resultBytes] &&
              [[fm attributesOfItemAtPath:resultPath error:nil].fileModificationDate isEqualToDate:resultFile.fileModificationDate],
              @"start and pause leave the saved result alone");
        NSDictionary *state = WQScanJournalLoad([@"task:" stringByAppendingString:splitName]);
        check(state && !state[@"result"] && [state[@"userPaused"] isEqual:@YES], @"the state entry holds no rows");
        // A result saved inside the state (before the split) is still read,
        // and moved to its own entry.
        NSString *legacyName = [base stringByAppendingString:@"-legacy"];
        check(WQScanJournalSave([@"task:" stringByAppendingString:legacyName],
                                @{@"identifier": @"legacy", @"unfinished": @NO, @"userPaused": @NO, @"status": @"", @"units": @2,
                                  @"result": @{@"rows": @[@"old format"]}, @"finishedAt": NSDate.date}), @"legacy fixture");
        WQScanTask *legacy = [WQScanTask taskNamed:legacyName];
        check([legacy.result[@"rows"] isEqual:@[@"old format"]] && legacy.finishedAt, @"a result in the old format is read");
        check([WQScanJournalLoad([@"task-result:" stringByAppendingString:legacyName])[@"result"][@"rows"] isEqual:@[@"old format"]],
              @"and kept in the new entry, so the next save doesn't drop it");
        WQScanTask *task = [WQScanTask taskNamed:[base stringByAppendingString:@"-generation"]];
        __block BOOL cancelled = NO;
        NSUInteger first = [task beginFresh:YES cancel:^{ cancelled = YES; }];
        check([task beginFresh:NO cancel:^{}] == 0, @"second screen joins existing work");
        NSUInteger second = [task beginFresh:YES cancel:^{}];
        check(cancelled, @"explicit refresh cancels old generation");
        [task finish:@{@"rows": @[@"obsolete"]} generation:first];
        check(task.running && !task.result, @"obsolete worker cannot replace active results");
        [task finish:@{@"rows": @[@"current"]} generation:second];
        NSUInteger failed = [task beginFresh:YES cancel:^{}];
        [task finish:@{@"rows": @[], @"complete": @NO, @"note": @"failed"} generation:failed];
        check([task.result[@"rows"] isEqual:@[@"current"]] && [task.status isEqual:@"failed"], @"failed refresh preserves successful results");
        NSString *failureName = [base stringByAppendingString:@"-write-failure"];
        NSString *failureKey = [@"task:" stringByAppendingString:failureName];
        NSString *failurePath = WQScanJournalPath(failureKey);
        [fm createDirectoryAtPath:failurePath withIntermediateDirectories:YES attributes:nil error:nil];
        WQScanTask *unsaved = [WQScanTask taskNamed:failureName];
        NSUInteger unsavedGeneration = [unsaved beginFresh:YES cancel:^{}];
        check(unsaved.persistenceFailed && unsaved.running, @"write failure is visible while the in-memory task is retained");
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
        [fm removeItemAtPath:failurePath error:nil];
        [unsaved finish:@{@"rows": @[@"saved"]} generation:unsavedGeneration];
        check(!unsaved.persistenceFailed && WQScanJournalLoad(failureKey) != nil, @"successful final snapshot clears storage warning");
        wq_scan_set_paused(YES);
        WQScanCancellation *cancel = [WQScanCancellation new];
        [cancel cancel];
        check(!wq_scan_wait(cancel), @"cancel can release a paused worker");
        wq_scan_set_paused(NO);
        check(wq_scan_wait(nil), @"foreground releases scan gate");
        [fm removeItemAtPath:base error:nil];
        [fm removeItemAtPath:old error:nil];
        puts("All scan recovery tests passed.");
    }
    return 0;
}
