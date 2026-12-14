// clang emits __isPlatformVersionAtLeast for @available checks; on Apple
// platforms it comes from compiler-rt, which a Linux toolchain does not ship
// for the iOS target. Answer it with the running system's version instead.
#import <Foundation/Foundation.h>

int __isPlatformVersionAtLeast(unsigned platform, unsigned major, unsigned minor, unsigned subminor)
{
    if (platform != 2) return 0;   // 2 = iOS
    NSOperatingSystemVersion version = NSProcessInfo.processInfo.operatingSystemVersion;
    if (version.majorVersion != (NSInteger)major) return version.majorVersion > (NSInteger)major;
    if (version.minorVersion != (NSInteger)minor) return version.minorVersion > (NSInteger)minor;
    return version.patchVersion >= (NSInteger)subminor;
}
