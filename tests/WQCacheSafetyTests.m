#import "../WQCacheSafety.h"
#import <stdio.h>
#import <stdlib.h>

static void WQRequire(BOOL condition, NSString *message)
{
    if (!condition) {
        fprintf(stderr, "FAIL: %s\n", message.UTF8String);
        exit(1);
    }
}

int main(void)
{
    WQRequire(!WQCacheCrashLogsReachableForVersion(15) && !WQCacheCrashLogsReachableForVersion(18) &&
              !WQCacheCrashLogsReachableForVersion(26) && WQCacheCrashLogsReachableForVersion(27),
              @"Crash Logs are only attempted where iOS can open them");

    // Overlapping targets (review de650ed): inside the app's caches or tmp,
    // or inside/around another of its custom targets.
    BOOL builtIn = NO;
    WQRequire([WQCacheCustomOverlap(@"Library/Caches", @[], &builtIn) isEqualToString:@"Library/Caches"] && builtIn,
              @"Library/Caches itself is the built-in target");
    WQRequire([WQCacheCustomOverlap(@"Library/Caches/images", @[], &builtIn) isEqualToString:@"Library/Caches"] && builtIn,
              @"a folder inside the caches overlaps them");
    WQRequire([WQCacheCustomOverlap(@"tmp/x", @[], &builtIn) isEqualToString:@"tmp"] && builtIn, @"a folder inside tmp overlaps it");
    WQRequire(!WQCacheCustomOverlap(@"Library/CachesBackup", @[], &builtIn) && !builtIn, @"a name that only starts the same doesn't");
    WQRequire([WQCacheCustomOverlap(@"Library/Media/thumbs", @[@"Library/Media"], &builtIn) isEqualToString:@"Library/Media"] && !builtIn,
              @"inside another custom target");
    WQRequire([WQCacheCustomOverlap(@"Library/Media", @[@"Library/Media/thumbs"], NULL) isEqualToString:@"Library/Media/thumbs"],
              @"around another custom target");
    WQRequire(!WQCacheCustomOverlap(@"Library/Media2", @[@"Library/Media", @"Documents/x"], NULL), @"siblings don't overlap");

    // Custom targets: which paths may be added.
    WQRequire(WQCacheCustomRelativeValid(@"Library/Application Support/Instagram/VideoUpload"), @"custom: app folder allowed");
    WQRequire(WQCacheCustomRelativeValid(@"Documents/drafts.db"), @"custom: Documents file allowed");
    WQRequire(!WQCacheCustomRelativeValid(@"Library") && !WQCacheCustomRelativeValid(@"Documents"), @"custom: top folders refused");
    WQRequire(!WQCacheCustomRelativeValid(@"Library/Preferences") && !WQCacheCustomRelativeValid(@"Library/Preferences/a.plist"),
              @"custom: settings refused");
    WQRequire(!WQCacheCustomRelativeValid(@"Library/../tmp/x") && !WQCacheCustomRelativeValid(@"/Library/x") &&
              !WQCacheCustomRelativeValid(@"SystemData/x"), @"custom: escapes and other folders refused");
    NSString *customContainer = nil;
    NSString *uuid = @"68DE34E0-0D38-483C-84A5-EC2D585F7DDB";
    NSString *rel = WQCacheCustomRelativeForPath([NSString stringWithFormat:@"/var/mobile/Containers/Data/Application/%@/Library/Application Support/Instagram/VideoUpload", uuid], &customContainer);
    WQRequire([rel isEqualToString:@"Library/Application Support/Instagram/VideoUpload"] &&
              [customContainer isEqualToString:[@"/private/var/mobile/Containers/Data/Application/" stringByAppendingString:uuid]],
              @"custom: path split into container and relative path");
    WQRequire(!WQCacheCustomRelativeForPath([NSString stringWithFormat:@"/private/var/mobile/Containers/Data/Application/%@", uuid], NULL) &&
              !WQCacheCustomRelativeForPath(@"/private/var/mobile/Containers/Data/Application/not-a-uuid/Library/x/y", NULL) &&
              !WQCacheCustomRelativeForPath(@"/private/var/mobile/Containers/Shared/AppGroup/X/Library/x", NULL),
              @"custom: container itself, non-UUID and other areas refused");

    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *root = [WQCacheSafetyCanonicalPath(NSTemporaryDirectory()) stringByAppendingPathComponent:
                      [NSString stringWithFormat:@"wq-cache-safety-%u", arc4random()]];
    NSString *container = [root stringByAppendingPathComponent:@"container"];
    NSString *library = [container stringByAppendingPathComponent:@"Library"];
    NSString *caches = [library stringByAppendingPathComponent:@"Caches"];
    NSString *outside = [root stringByAppendingPathComponent:@"outside"];
    NSString *outsideCaches = [outside stringByAppendingPathComponent:@"Caches"];
    NSError *error = nil;
    WQRequire([fm createDirectoryAtPath:caches withIntermediateDirectories:YES attributes:nil error:&error],
              [NSString stringWithFormat:@"create fixture: %@", error]);
    WQRequire([fm createDirectoryAtPath:outsideCaches withIntermediateDirectories:YES attributes:nil error:&error],
              [NSString stringWithFormat:@"create outside fixture: %@", error]);

    WQRequire(WQCacheSafetyHasNoSymlinkAncestry(container, NO), @"ordinary container ancestry accepted");
    WQRequire(WQCacheSafetyTargetMatchesContainer(caches, container, @"Library/Caches"),
              @"ordinary target matches container");
    NSString *dotTarget = [container stringByAppendingPathComponent:@"Library/../Library/Caches"];
    WQRequire(!WQCacheSafetyHasNoSymlinkAncestry(dotTarget, YES), @"dot-directory traversal rejected");
    WQRequire(!WQCacheSafetyTargetMatchesContainer(dotTarget, container, @"Library/Caches"),
              @"dot-directory target rejected");

    WQRequire([fm removeItemAtPath:library error:&error], @"remove ordinary Library");
    WQRequire([fm createSymbolicLinkAtPath:library withDestinationPath:outside error:&error],
              [NSString stringWithFormat:@"create intermediate symlink: %@", error]);
    WQRequire(!WQCacheSafetyHasNoSymlinkAncestry(caches, YES), @"intermediate symlink rejected");
    WQRequire(!WQCacheSafetyTargetMatchesContainer(caches, container, @"Library/Caches"),
              @"intermediate symlink target rejected");

    WQRequire([fm removeItemAtPath:library error:&error], @"remove intermediate symlink");
    WQRequire([fm createDirectoryAtPath:library withIntermediateDirectories:YES attributes:nil error:&error],
              @"restore Library");
    WQRequire([fm createSymbolicLinkAtPath:caches withDestinationPath:outsideCaches error:&error],
              [NSString stringWithFormat:@"create final symlink: %@", error]);
    WQRequire(!WQCacheSafetyHasNoSymlinkAncestry(caches, YES), @"final symlink rejected");
    WQRequire(!WQCacheSafetyTargetMatchesContainer(caches, container, @"Library/Caches"),
              @"final symlink target rejected");

    WQRequire([fm removeItemAtPath:caches error:&error], @"remove final symlink");
    WQRequire(WQCacheSafetyHasNoSymlinkAncestry(caches, YES), @"missing final target allowed");
    WQRequire(WQCacheSafetyTargetMatchesContainer(caches, container, @"Library/Caches"),
              @"missing final target retains expected canonical shape");

    WQRequire([fm removeItemAtPath:library error:&error], @"remove missing ancestor");
    WQRequire(!WQCacheSafetyHasNoSymlinkAncestry(caches, YES), @"missing ancestor rejected");
    WQRequire(!WQCacheSafetyTargetMatchesContainer(caches, container, @"Library/Caches"),
              @"missing ancestor target rejected");

    [fm removeItemAtPath:root error:nil];
    printf("WQCacheSafetyTests: passed\n");
    return 0;
}
