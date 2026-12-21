//
//  WQThemeNamingTests.m
//  WQ Files regression tests: imported theme names and their files.
//
#import <Foundation/Foundation.h>
#import "WQThemeNaming.h"

static int failures;
#define WQCheck(condition) do { \
    if (!(condition)) { fprintf(stderr, "FAIL %s:%d: %s\n", __func__, __LINE__, #condition); failures++; } \
} while (0)

static NSString *ident(NSString *name) { return WQThemeIdentifierForName(name, @[@"default", @"color"]); }

int main(void)
{
    @autoreleasepool {
        WQCheck([ident(@"Blue Sky") isEqualToString:@"blue-sky"]);
        WQCheck([ident(@"  Blue -- Sky!  ") isEqualToString:@"blue-sky"]);
        WQCheck([ident(@"Default") isEqualToString:@"default-theme"]);
        WQCheck([ident(@"color") isEqualToString:@"color-theme"]);
        // Other scripts keep their letters, so different names differ
        // (review de650ed: "夜 1" and "海 1" both became "1").
        WQCheck(![ident(@"夜 1") isEqualToString:ident(@"海 1")]);
        WQCheck([ident(@"Ночь") isEqualToString:@"ночь"]);
        WQCheck([ident(@"Café Noir") isEqualToString:@"café-noir"]);
        WQCheck([ident(@"!!!") isEqualToString:@"theme"]);

        // Two names that give one identifier: the second gets its own file.
        NSDictionary *installed = @{@"blue-sky": @"Blue Sky"};
        WQCheck([WQThemeInstallIdentifier(@"Blue-Sky", ident(@"Blue-Sky"), installed) isEqualToString:@"blue-sky-2"]);
        installed = @{@"blue-sky": @"Blue Sky", @"blue-sky-2": @"Blue-Sky"};
        WQCheck([WQThemeInstallIdentifier(@"BLUE sky", ident(@"BLUE sky"), installed) isEqualToString:@"blue-sky-3"]);
        // The same name again is an update: it replaces its own file, also
        // one saved under an older identifier.
        WQCheck([WQThemeInstallIdentifier(@"Blue-Sky", ident(@"Blue-Sky"), installed) isEqualToString:@"blue-sky-2"]);
        WQCheck([WQThemeInstallIdentifier(@"夜 1", ident(@"夜 1"), @{@"theme-1a2b": @"夜 1"}) isEqualToString:@"theme-1a2b"]);
        WQCheck([WQThemeInstallIdentifier(@"New", ident(@"New"), @{}) isEqualToString:@"new"]);
        if (failures) { fprintf(stderr, "%d theme naming check(s) failed\n", failures); return 1; }
        puts("All theme naming tests passed.");
    }
    return 0;
}
