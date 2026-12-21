//
//  WQThemeNaming.h
//  WQ Files
//
//  How an imported theme's name becomes its file name (identifier). Portable:
//  shared by WQTheme.m and its regression tests.
//
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Letters and digits of any script, lowercased; runs of anything else
// become one "-". `reserved` are the built-in choices' ids ("default",
// "color"): a theme of that name gets "-theme" added, or it could never be
// the active one.
static inline NSString *WQThemeIdentifierForName(NSString *name, NSArray<NSString *> *reserved)
{
    NSMutableString *identifier = [NSMutableString new];
    NSCharacterSet *keep = NSCharacterSet.alphanumericCharacterSet;
    __block BOOL gap = NO;
    [name.lowercaseString enumerateSubstringsInRange:NSMakeRange(0, name.lowercaseString.length)
                                             options:NSStringEnumerationByComposedCharacterSequences
                                          usingBlock:^(NSString *ch, NSRange r, NSRange e, BOOL *stop) {
        (void)r; (void)e; (void)stop;
        if ([ch rangeOfCharacterFromSet:keep.invertedSet].location == NSNotFound) {
            if (gap && identifier.length) [identifier appendString:@"-"];
            [identifier appendString:ch];
            gap = NO;
        } else {
            gap = YES;
        }
    }];
    if ([reserved containsObject:identifier]) [identifier appendString:@"-theme"];
    return identifier.length ? identifier : @"theme";
}

// The identifier an import is saved under (review de650ed). A theme of the
// same name that is installed already (imported or built in) is replaced:
// its identifier is used. Any other theme keeps its file: "-2", "-3", …
// is added until the identifier is free. `installedNames` maps the
// installed identifiers to their names.
static inline NSString *WQThemeInstallIdentifier(NSString *name, NSString *identifier,
                                                 NSDictionary<NSString *, NSString *> *installedNames)
{
    for (NSString *existing in installedNames)
        if ([installedNames[existing] isEqualToString:name]) return existing;
    NSString *candidate = identifier;
    for (NSUInteger n = 2; installedNames[candidate]; n++)
        candidate = [NSString stringWithFormat:@"%@-%lu", identifier, (unsigned long)n];
    return candidate;
}

NS_ASSUME_NONNULL_END
