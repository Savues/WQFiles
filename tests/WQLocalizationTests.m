//
//  WQLocalizationTests.m
//  WQ Files regression tests
//
//  Runs against the real <lang>.lproj tables (run_localization_tests.sh copies
//  them next to the binary and passes -AppleLanguages, and -WQLanguage for the
//  language picked in the app). Checks that keys are
//  localized exactly once and that WQVerbatim text is never looked up.
//

#import <Foundation/Foundation.h>
#import "WQLocalization.h"

static int failures;

#define WQCheck(...) do { const BOOL wq_ok = (__VA_ARGS__); \
    if (!wq_ok) { \
        fprintf(stderr, "FAIL [%s] %s:%d: %s\n", language.UTF8String, __func__, __LINE__, #__VA_ARGS__); \
        failures++; \
    } \
} while (0)

static void TestVerbatimMarker(NSString *language)
{
    WQCheck(WQVerbatim(nil) == nil);
    WQCheck(WQLocalizedNullable(nil) == nil);
    for (NSString *raw in @[ @"Delete", @"Files", @"Date", @"Data", @"Cancel", @"OK" ]) {
        NSString *verbatim = WQVerbatim(raw);
        WQCheck(WQIsVerbatim(verbatim) && !WQIsVerbatim(raw));
        WQCheck([verbatim isEqualToString:raw] && [raw isEqualToString:verbatim] && verbatim.hash == raw.hash);
        WQCheck([WQLocalized(verbatim) isEqualToString:raw]);
        WQCheck([WQLocalizedNullable(verbatim) isEqualToString:raw]);
        WQCheck(WQIsVerbatim([verbatim copy]));
        WQCheck(WQVerbatim(verbatim) == verbatim);
        WQCheck([[NSString stringWithFormat:@"<%@>", verbatim] isEqualToString:[NSString stringWithFormat:@"<%@>", raw]]);
    }
    WQCheck([WQLocalizedFormat(WQVerbatim(@"Delete %@"), @"x") isEqualToString:@"Delete x"]);
}

static void TestTypeNamesLocalizeOnce(NSString *language)
{
    // The plist Add sheet passes the type key to the key-taking action helper,
    // and embeds already-localized names as WQVerbatim.
    NSString *date = WQLocalized(@"Date"), *data = WQLocalized(@"Data");
    WQCheck(![date isEqualToString:data]);
    WQCheck([WQLocalized(WQVerbatim(date)) isEqualToString:date]);
    WQCheck(![WQLocalized(WQVerbatim(date)) isEqualToString:WQLocalized(WQVerbatim(data))]);
    if ([@[ @"it", @"pl", @"pt-BR" ] containsObject:language]) {
        // The hazard WQVerbatim prevents: a second lookup turns Date into Data.
        WQCheck([date isEqualToString:@"Data"]);
        WQCheck([WQLocalized(date) isEqualToString:data]);
    }
}

static void TestRawTextIsNotTranslated(NSString *language)
{
    if (![language isEqualToString:@"en"]) WQCheck(![WQLocalized(@"Delete") isEqualToString:@"Delete"]);
    // A plist key, SQLite column or app named "Delete" stays "Delete".
    WQCheck([WQLocalized(WQVerbatim(@"Delete")) isEqualToString:@"Delete"]);
}

// Plural forms (Localizable.stringsdict, review de650ed) follow the rules of
// the language in use, also when it was picked in WQ Files and iOS launched
// the app in another one.
static void TestPluralForms(NSString *language)
{
    NSDictionary<NSString *, NSArray *> *expected = @{
        @"en": @[@1, @"%lu keys", @"1 key", @2, @"%lu keys", @"2 keys"],
        @"de": @[@1, @"%lu apps · %@ of app data", @"1 App · 5 MB App-Daten", @3, @"%lu apps · %@ of app data", @"3 Apps · 5 MB App-Daten"],
        @"fr": @[@0, @"%ld items", @"0 élément", @1, @"%lu items", @"1 élément"],
        @"ru": @[@21, @"Delete %lu items?", @"Удалить 21 элемент?", @3, @"Delete %lu items?", @"Удалить 3 элемента?",
                 @5, @"Delete %lu items?", @"Удалить 5 элементов?", @11, @"%ld items", @"11 элементов"],
        @"uk": @[@22, @"%lu items", @"22 елементи", @25, @"%lu items", @"25 елементів", @21, @"%lu items", @"21 елемент"],
        @"pl": @[@3, @"Copy %lu items", @"Kopiuj 3 elementy", @12, @"Copy %lu items", @"Kopiuj 12 elementów", @22, @"Copy %lu items", @"Kopiuj 22 elementy"],
        @"cs": @[@3, @"Copying %lu items", @"Kopírují se 3 položky", @5, @"Copying %lu items", @"Kopíruje se 5 položek"],
        @"sl": @[@102, @"%lu keys", @"102 ključa", @4, @"%lu keys", @"4 ključi", @101, @"%lu keys", @"101 ključ"],
        @"lt": @[@21, @"%lu keys", @"21 raktas", @15, @"%lu keys", @"15 raktų", @9, @"%lu keys", @"9 raktai"],
        @"lv": @[@21, @"%lu keys", @"21 atslēga", @11, @"%lu keys", @"11 atslēgas"],
        @"ro": @[@19, @"%lu keys", @"19 chei", @20, @"%lu keys", @"20 de chei", @1, @"%lu keys", @"1 cheie"],
        @"ar": @[@1, @"%lu keys", @"مفتاح واحد", @2, @"%lu keys", @"مفتاحان", @3, @"%lu keys", @"3 مفاتيح",
                 @11, @"%lu keys", @"11 مفتاحًا", @100, @"%lu keys", @"100 مفتاح"],
        @"he": @[@2, @"%lu keys", @"שני מפתחות", @7, @"%lu keys", @"7 מפתחות"],
    };
    NSArray *cases = expected[language];
    for (NSUInteger i = 0; i + 2 < cases.count; i += 3) {
        unsigned long n = [cases[i] unsignedLongValue];
        NSString *key = cases[i + 1];
        NSString *text = [key containsString:@"%ld"] ? WQLocalizedFormat(key, (long)n)
                       : [key containsString:@"%@"] ? WQLocalizedFormat(key, n, @"5 MB")
                       : WQLocalizedFormat(key, n);
        WQCheck([text isEqualToString:cases[i + 2]]);
        if (![text isEqualToString:cases[i + 2]]) fprintf(stderr, "  %s %lu: got \"%s\"\n", key.UTF8String, n, text.UTF8String);
    }
    // Every plural entry of the language gives text for every count.
    NSString *dict = [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:[language stringByAppendingString:@".lproj/Localizable.stringsdict"]];
    for (NSString *key in [NSDictionary dictionaryWithContentsOfFile:dict] ?: @{}) {
        for (unsigned long n = 0; n < 125; n++) {
            NSString *text = [key containsString:@"%ld"] ? WQLocalizedFormat(key, (long)n)
                           : [key hasPrefix:@"%@"] ? WQLocalizedFormat(key, @"5 MB", n)
                           : [key containsString:@"%@"] ? WQLocalizedFormat(key, n, @"5 MB")
                           : WQLocalizedFormat(key, n);
            WQCheck(text.length && ![text containsString:@"%"] && ![text containsString:@"(null)"]);
        }
    }
    // Other formats keep their numbers as they were (no grouping).
    WQCheck([WQLocalizedFormat(@"%lu bytes · %@", 12345ul, @"x") containsString:@"12345"]);
}

int main(int argc, const char *argv[])
{
    @autoreleasepool {
        if (argc < 2) { fprintf(stderr, "usage: %s <language> -AppleLanguages '(<language>)'\n", argv[0]); return 2; }
        NSString *language = @(argv[1]);
        // The tables are really in use: the launch language, or the one picked
        // in WQ Files (-WQLanguage) whatever the launch language is.
        WQCheck([WQLanguageInUse() isEqualToString:language]);
        NSString *picked = [NSUserDefaults.standardUserDefaults stringForKey:WQLanguageDefaultsKey];
        if ([picked isEqualToString:language])
            WQCheck(![NSBundle.mainBundle.preferredLocalizations.firstObject isEqualToString:language]);
        TestVerbatimMarker(language);
        TestTypeNamesLocalizeOnce(language);
        TestRawTextIsNotTranslated(language);
        TestPluralForms(language);
        if (failures) {
            fprintf(stderr, "%d localization runtime check(s) failed for %s\n", failures, argv[1]);
            return 1;
        }
        printf("Localization runtime checks passed for %s.\n", argv[1]);
    }
    return 0;
}
