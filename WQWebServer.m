//
//  WQWebServer.m
//  WQ Files
//
//  One request per connection (Connection: close), GET, HEAD and PUT, HTTP
//  Basic auth on every request. Routes:
//    /browse/<path>/   folder page        /file/<path>[?dl=1]  open or download
//    /zip/<path>       folder as ZIP      /                    → /browse/
//  <path> is relative to the shared folder; "..", "." and symbolic links are
//  refused, so nothing outside the folder can be reached.
//

#import "WQWebServer.h"
#import "WQHotdog.h"
#include <dirent.h>
#include <string.h>
#include <limits.h>
#include <stdatomic.h>
#include <errno.h>
#include <unistd.h>
#include <stdlib.h>
#include <netinet/in.h>
#include <arpa/inet.h>

NSNotificationName const WQServerStateChangedNotification = @"WQServerStateChangedNotification";
static NSDate *gWQAutostartStartedAt;
static _Atomic NSUInteger gWQRequestCount;

static void WQPostServerStateChanged(void)
{
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:WQServerStateChangedNotification object:nil];
    });
}


#import <AVFoundation/AVFoundation.h>
#import <dlfcn.h>
#import <zlib.h>
#import <JavaScriptCore/JavaScriptCore.h>
// CoreLocation is loaded at runtime (see below); linking it against an iOS 26
// SDK adds _LocationEssentials, which iOS 18 does not have.
#import "WQWebSupport.h"
#import "WQAccess.h"
#import "WQArchive.h"
#import "WQLaunchServices.h"
#import "WQLocalization.h"
#import "WQUI.h"
#import "WQTheme.h"
#import <UIKit/UIKit.h>
#import <CoreImage/CoreImage.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <Security/Security.h>
#import <arpa/inet.h>
#import <dlfcn.h>
#import <fcntl.h>
#import <ifaddrs.h>
#import <net/if.h>
#import <netinet/in.h>
#import <sys/socket.h>
#import <stdatomic.h>
#import <sys/mount.h>
#import <sys/stat.h>
#import <unistd.h>

@implementation WQWebEntry
@end

#pragma mark Sharing password

static NSDictionary *WQSharingPasswordQuery(void)
{
    return @{(__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
             (__bridge id)kSecAttrService: @"WQFiles.WiFiSharing",
             (__bridge id)kSecAttrAccount: @"wq"};
}

// Fallback for signers that leave out the keychain entitlement (SecItemAdd
// fails with -34018): the app's own preferences, inside its sandbox.
static NSString *const kWQSharingPasswordPref = @"WQSharingPassword";
static NSString *const kWQSharingReplacePref = @"WQSharingReplaceExisting";

NSString *wq_sharing_password(void)
{
    NSString *stored = [NSUserDefaults.standardUserDefaults stringForKey:kWQSharingPasswordPref];
    if (stored.length) return stored;
    NSMutableDictionary *query = [WQSharingPasswordQuery() mutableCopy];
    query[(__bridge id)kSecReturnData] = @YES;
    query[(__bridge id)kSecMatchLimit] = (__bridge id)kSecMatchLimitOne;
    CFTypeRef result = NULL;
    if (SecItemCopyMatching((__bridge CFDictionaryRef)query, &result) != errSecSuccess || !result) return nil;
    NSData *data = (__bridge_transfer NSData *)result;
    NSString *password = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    return password.length ? password : nil;
}

BOOL wq_set_sharing_password(NSString *password)
{
    SecItemDelete((__bridge CFDictionaryRef)WQSharingPasswordQuery());
    [NSUserDefaults.standardUserDefaults removeObjectForKey:kWQSharingPasswordPref];
    if (!password.length) return YES;
    NSMutableDictionary *item = [WQSharingPasswordQuery() mutableCopy];
    item[(__bridge id)kSecValueData] = [password dataUsingEncoding:NSUTF8StringEncoding];
    item[(__bridge id)kSecAttrAccessible] = (__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly;
    OSStatus status = SecItemAdd((__bridge CFDictionaryRef)item, NULL);
    if (status == errSecSuccess) return YES;
    wq_log(@"wifi sharing: keychain refused the password (%d); kept in the app's preferences instead", (int)status);
    [NSUserDefaults.standardUserDefaults setObject:password forKey:kWQSharingPasswordPref];
    return YES;
}

void wq_edit_sharing_password(UIViewController *host, void (^done)(void))
{
    NSString *current = wq_sharing_password();
    UIAlertController *alert = wq_alert_controller(@"Sharing Password",
        @"A fixed password for Wi-Fi Sharing. The user is always “wq”.", UIAlertControllerStyleAlert);
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.text = current;
        field.placeholder = WQLocalized(@"At least 6 characters.");
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
        field.autocorrectionType = UITextAutocorrectionTypeNo;
        field.spellCheckingType = UITextSpellCheckingTypeNo;
        field.clearButtonMode = UITextFieldViewModeAlways;
    }];
    [alert addAction:wq_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
    if (current) {
        [alert addAction:wq_alert_action(@"Use Random Password", UIAlertActionStyleDestructive, ^(UIAlertAction *__unused a) {
            wq_set_sharing_password(nil);
            if (done) done();
        })];
    }
    __weak UIViewController *weakHost = host;
    [alert addAction:wq_alert_action(@"Save", UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
        NSString *text = alert.textFields.firstObject.text ?: @"";
        if (text.length < 6) {
            wq_alert(weakHost, @"Sharing Password", @"At least 6 characters.");
            return;
        }
        if (!wq_set_sharing_password(text)) {
            wq_alert(weakHost, @"Sharing Password", @"The password could not be saved in the keychain.");
            return;
        }
        if (done) done();
    })];
    [host presentViewController:alert animated:YES completion:nil];
}

static const NSUInteger kWQWebMaxHeader = 16384;
static const NSUInteger kWQWebMaxConnections = 1;   // one request at a time: the sandbox-token path is not reentrant
static const CFTimeInterval kWQWebHeaderSeconds = 20;
static const size_t kWQWebChunk = 256 * 1024;

// Whether the other end has closed the connection. Looks without taking
// anything: a request has been read in full when this is asked.
static BOOL WQWebClientGone(int fd)
{
    char byte;
    ssize_t n = recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT);
    return n == 0 || (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR);
}

// The address a connection comes from, as text; "?" when it can't be read.
static NSString *WQWebPeerAddress(const struct sockaddr_storage *peer)
{
    char text[INET6_ADDRSTRLEN] = "";
    if (peer->ss_family == AF_INET)
        inet_ntop(AF_INET, &((const struct sockaddr_in *)peer)->sin_addr, text, sizeof text);
    else if (peer->ss_family == AF_INET6)
        inet_ntop(AF_INET6, &((const struct sockaddr_in6 *)peer)->sin6_addr, text, sizeof text);
    return text[0] ? @(text) : @"?";
}

static NSString *WQWebEncode(NSString *component)
{
    static NSCharacterSet *allowed;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableCharacterSet *set = [NSMutableCharacterSet alphanumericCharacterSet];
        [set addCharactersInString:@"-._~"];
        allowed = [set copy];
    });
    return [component stringByAddingPercentEncodingWithAllowedCharacters:allowed] ?: @"";
}

static NSString *WQWebEncodePath(NSArray<NSString *> *components)
{
    NSMutableArray *parts = [NSMutableArray new];
    for (NSString *c in components) [parts addObject:WQWebEncode(c)];
    return [parts componentsJoinedByString:@"/"];
}

static BOOL WQWebLooksLikeUUID(NSString *name)
{
    return name.length == 36 && [[NSUUID alloc] initWithUUIDString:name] != nil;
}

static NSString *WQWebCSSColor(UIColor *color)
{
    CGFloat r = 0, g = 0, b = 0, a = 0;
    [color getRed:&r green:&g blue:&b alpha:&a];
    return [NSString stringWithFormat:@"rgba(%d,%d,%d,%.2f)", (int)lround(MIN(1, MAX(0, r)) * 255),
            (int)lround(MIN(1, MAX(0, g)) * 255), (int)lround(MIN(1, MAX(0, b)) * 255), a];
}

static BOOL WQWebSend(int fd, const void *bytes, size_t length)
{
    const char *p = bytes;
    while (length > 0) {
        ssize_t n = send(fd, p, length, 0);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return NO;
        p += n;
        length -= (size_t)n;
    }
    return YES;
}

@interface WQWebItem : NSObject
@property (nonatomic, copy) NSString *name, *path;
@property (nonatomic, copy, nullable) NSString *label;
@property (nonatomic) BOOL isDir, isLink, readable;
@property (nonatomic) unsigned long long size;
@property (nonatomic, strong, nullable) NSDate *modified;
@end
@implementation WQWebItem
@end

@interface WQWebServer ()
@property (nonatomic, copy) NSString *lastRequestPath;
@end

@protocol WQJSBridgeExport <JSExport>
- (NSString *)listJSON:(NSString *)path;
- (NSDictionary *)stat:(NSString *)path;
- (NSString *)readText:(NSString *)path max:(NSNumber *)maxBytes;
- (void)logMessage:(NSString *)message;
@end

@interface WQJSBridge : NSObject <WQJSBridgeExport>
@end

@implementation WQJSBridge
- (NSString *)listJSON:(NSString *)path
{
    NSMutableArray *out = [NSMutableArray new];
    for (NSDictionary *entry in wq_list_typed(path, NULL)) {
        [out addObject:@{@"name": entry[@"name"] ?: @"", @"kind": entry[@"kind"] ?: @"file"}];
    }
    NSData *data = [NSJSONSerialization dataWithJSONObject:out options:0 error:NULL];
    return data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"[]";
}
- (NSDictionary *)stat:(NSString *)path
{
    struct stat st;
    if (!wq_stat(path, &st)) return nil;
    return @{@"kind": S_ISDIR(st.st_mode) ? @"dir" : @"file",
             @"size": @((unsigned long long)st.st_size),
             @"mtime": @((long long)st.st_mtimespec.tv_sec)};
}
- (NSString *)readText:(NSString *)path max:(NSNumber *)maxBytes
{
    NSData *data = wq_read(path, maxBytes.unsignedIntegerValue ?: (1 << 20), NULL);
    return data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
}
- (void)logMessage:(NSString *)message { wq_log(@"js: %@", message); }
@end

// Bytes promised to uploads in progress, across all servers.
static unsigned long long gWQWebReserved;
static NSLock *WQWebSpaceLock(void)
{
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    return lock;
}

static BOOL WQWebReserveSpace(unsigned long long length, unsigned long long reservation, unsigned long long available)
{
    NSLock *lock = WQWebSpaceLock();
    [lock lock];
    unsigned long long unreserved = available > gWQWebReserved ? available - gWQWebReserved : 0;
    BOOL fits = WQWebUploadFits(length, unreserved) && gWQWebReserved <= ULLONG_MAX - reservation;
    if (fits) gWQWebReserved += reservation;
    [lock unlock];
    return fits;
}

@interface WQWebReservation : NSObject
- (instancetype)initWithBytes:(unsigned long long)bytes;
@end

@implementation WQWebReservation {
    unsigned long long _bytes;
}
- (instancetype)initWithBytes:(unsigned long long)bytes
{
    if ((self = [super init])) _bytes = bytes;
    return self;
}
- (void)dealloc
{
    if (!_bytes) return;
    NSLock *lock = WQWebSpaceLock();
    [lock lock];
    gWQWebReserved -= MIN(_bytes, gWQWebReserved);
    [lock unlock];
}
@end

@implementation WQWebServer {
    NSString *_root, *_title;
    NSDictionary<NSString *, WQWebEntry *> *_entries;
    int _listenFD;
    dispatch_source_t _source;
    dispatch_semaphore_t _slots;
    NSData *_expectedAuth;
    atomic_bool _stopped;
    atomic_uint _uploadsInFlight;
    NSLock *_publishLock;
    NSMutableSet<NSNumber *> *_clients;
    NSMutableDictionary<NSString *, NSNumber *> *_peerFailures, *_peerBlockedUntil;
    NSUInteger _authFailures;
    CFAbsoluteTime _authBlockedUntil;
}

- (instancetype)initWithRoot:(NSString *)root title:(NSString *)title rootEntries:(NSArray<WQWebEntry *> *)entries
{
    if ((self = [super init])) {
        _root = [root copy];
        _title = [title copy];
        if (entries.count) {
            NSMutableDictionary *byName = [NSMutableDictionary new];
            for (WQWebEntry *e in entries) if (e.path.lastPathComponent.length) byName[e.path.lastPathComponent] = e;
            _entries = byName;
        }
        _listenFD = -1;
        atomic_init(&_stopped, false);
        _publishLock = [NSLock new];
        _clients = [NSMutableSet new];
        _user = @"wq";
        _password = wq_sharing_password() ?: @"112233";   // fixed default for this fork
        _slots = dispatch_semaphore_create(kWQWebMaxConnections);
        NSString *pair = [NSString stringWithFormat:@"%@:%@", _user, _password];
        _expectedAuth = [pair dataUsingEncoding:NSUTF8StringEncoding];
    }
    return self;
}

- (void)dealloc
{
    [self stop];
}

- (NSUInteger)activeUploads
{
    return atomic_load(&_uploadsInFlight);
}

+ (NSString *)randomPassword
{
    // No 0/O, 1/l/I: it is read off the screen and typed.
    static const char alphabet[] = "abcdefghjkmnpqrstuvwxyz23456789";
    uint8_t bytes[8];
    if (SecRandomCopyBytes(kSecRandomDefault, sizeof bytes, bytes) != errSecSuccess) arc4random_buf(bytes, sizeof bytes);
    char out[sizeof bytes + 1];
    for (size_t i = 0; i < sizeof bytes; i++) out[i] = alphabet[bytes[i] % (sizeof alphabet - 1)];
    out[sizeof bytes] = 0;
    return @(out);
}

// The Wi-Fi IPv4 address (en0), another network port (en*), or a Personal
// Hotspot one (bridge*).
+ (nullable NSString *)wifiAddress
{
    struct ifaddrs *list = NULL;
    if (getifaddrs(&list) != 0) return nil;
    NSString *wifi = nil, *wired = nil, *hotspot = nil;
    for (struct ifaddrs *i = list; i; i = i->ifa_next) {
        if (!i->ifa_addr || i->ifa_addr->sa_family != AF_INET) continue;
        if (!(i->ifa_flags & IFF_UP) || !(i->ifa_flags & IFF_RUNNING) || (i->ifa_flags & IFF_LOOPBACK)) continue;
        char text[INET_ADDRSTRLEN] = {0};
        inet_ntop(AF_INET, &((struct sockaddr_in *)i->ifa_addr)->sin_addr, text, sizeof text);
        NSString *name = @(i->ifa_name), *address = @(text);
        if ([address hasPrefix:@"169.254."]) continue;   // link-local, no DHCP
        if ([name isEqualToString:@"en0"]) wifi = address;
        else if ([name hasPrefix:@"en"] && !wired) wired = address;   // e.g. an iPad's USB Ethernet
        else if ([name hasPrefix:@"bridge"] && !hotspot) hotspot = address;
    }
    freeifaddrs(list);
    return wifi ?: wired ?: hotspot;
}

- (BOOL)start:(NSString **)errorText
{
    if (_running) return YES;
    NSString *ip = [WQWebServer wifiAddress];
    if (!ip) {
        if (errorText) *errorText = WQLocalized(@"Not connected to Wi-Fi. Connect to a Wi-Fi network (or turn on Personal Hotspot) and try again.");
        return NO;
    }
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        if (errorText) *errorText = @(strerror(errno));
        return NO;
    }
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
    struct sockaddr_in addr = {0};
    addr.sin_len = sizeof addr;
    addr.sin_family = AF_INET;
    inet_pton(AF_INET, ip.UTF8String, &addr.sin_addr);
    BOOL bound = NO;
    for (int port = 8080; port <= 8099 && !bound; port++) {
        addr.sin_port = htons((uint16_t)port);
        bound = bind(fd, (struct sockaddr *)&addr, sizeof addr) == 0;
    }
    if (!bound) {
        addr.sin_port = 0;
        bound = bind(fd, (struct sockaddr *)&addr, sizeof addr) == 0;
    }
    socklen_t len = sizeof addr;
    if (!bound || listen(fd, 16) != 0 || getsockname(fd, (struct sockaddr *)&addr, &len) != 0) {
        if (errorText) *errorText = @(strerror(errno));
        close(fd);
        return NO;
    }
    fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
    _listenFD = fd;
    _stopped = NO;
    _address = [NSString stringWithFormat:@"http://%@:%d/", ip, ntohs(addr.sin_port)];
    dispatch_queue_t queue = dispatch_queue_create("wq.web.accept", DISPATCH_QUEUE_SERIAL);
    _source = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)fd, 0, queue);
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(_source, ^{ [weakSelf acceptConnections]; });
    dispatch_source_set_cancel_handler(_source, ^{ close(fd); });
    dispatch_resume(_source);
    _running = YES;
    wq_log(@"wifi sharing: serving %@ at %@", _root, _address);
    return YES;
}

- (NSUInteger)entryCount
{
    return _entries.count;
}

- (void)stop
{
    if (!_running) return;
    _running = NO;
    [_publishLock lock];
    _stopped = YES;
    // Requests already accepted end now too: their sockets are shut down, so
    // a listing or download in progress fails instead of finishing after Stop.
    for (NSNumber *client in _clients) shutdown(client.intValue, SHUT_RDWR);
    [_publishLock unlock];
    if (_source) dispatch_source_cancel(_source);
    _source = nil;
    _listenFD = -1;
    wq_log(@"wifi sharing: stopped");
}

- (void)acceptConnections
{
    for (;;) {
        struct sockaddr_storage peer = {0};
        socklen_t peerLength = sizeof peer;
        int client = accept(_listenFD, (struct sockaddr *)&peer, &peerLength);
        if (client < 0) return;
        NSString *address = WQWebPeerAddress(&peer);
        int one = 1, flags = fcntl(client, F_GETFL);
        if (flags >= 0) fcntl(client, F_SETFL, flags & ~O_NONBLOCK);
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
        struct timeval timeout = {.tv_sec = 30};
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof timeout);
        setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof timeout);
        if (dispatch_semaphore_wait(_slots, dispatch_time(DISPATCH_TIME_NOW, 60LL * NSEC_PER_SEC)) != 0) {   // queue up instead of failing
            static const char busy[] = "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
            WQWebSend(client, busy, sizeof busy - 1);
            close(client);
            continue;
        }
        [_publishLock lock];
        BOOL stopped = _stopped;
        if (!stopped) [_clients addObject:@(client)];
        [_publishLock unlock];
        if (stopped) {
            close(client);
            dispatch_semaphore_signal(_slots);
            continue;
        }
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool { [self handleConnection:client from:address]; }
            // Out of the set before close: Stop never shuts down a reused number.
            [self->_publishLock lock];
            [self->_clients removeObject:@(client)];
            [self->_publishLock unlock];
            close(client);
            dispatch_semaphore_signal(self->_slots);
        });
    }
}

#pragma mark Requests

- (void)handleConnection:(int)fd from:(NSString *)peer
{
    NSMutableData *buffer = [NSMutableData new];
    char chunk[4096];
    NSRange end = {NSNotFound, 0};
    // The whole header within this time: the 30 s receive timeout alone lets
    // a client that sends a byte now and then keep one of the few
    // connection slots for good.
    CFAbsoluteTime headerDeadline = CFAbsoluteTimeGetCurrent() + kWQWebHeaderSeconds;
    while (end.location == NSNotFound) {
        if (CFAbsoluteTimeGetCurrent() > headerDeadline) return;
        ssize_t n = recv(fd, chunk, sizeof chunk, 0);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return;
        [buffer appendBytes:chunk length:(NSUInteger)n];
        if (buffer.length > kWQWebMaxHeader) {
            [self respond:fd status:431 type:@"text/plain" body:[@"Request too large" dataUsingEncoding:NSUTF8StringEncoding] head:NO extra:nil];
            return;
        }
        end = [buffer rangeOfData:[NSData dataWithBytes:"\r\n\r\n" length:4] options:0 range:NSMakeRange(0, buffer.length)];
    }
    NSString *head = [[NSString alloc] initWithData:[buffer subdataWithRange:NSMakeRange(0, end.location)] encoding:NSISOLatin1StringEncoding];
    NSArray<NSString *> *lines = [head componentsSeparatedByString:@"\r\n"];
    NSArray<NSString *> *requestLine = [lines.firstObject componentsSeparatedByString:@" "];
    if (requestLine.count != 3) return;
    atomic_fetch_add_explicit(&gWQRequestCount, 1, memory_order_relaxed);
    tWQRequestStart = CFAbsoluteTimeGetCurrent();
    tWQTimed = NO;
    NSString *method = requestLine[0], *target = requestLine[1];
    self.lastRequestPath = target;
    {
        NSString *ep = target;
        NSRange qq = [ep rangeOfString:@"?"];
        if (qq.location != NSNotFound) ep = [ep substringToIndex:qq.location];
        NSMutableArray *parts = [NSMutableArray array];
        for (NSString *c in [ep componentsSeparatedByString:@"/"]) if (c.length) [parts addObject:c];
        NSString *key = parts.count ? [NSString stringWithFormat:@"/%@", parts[0]] : @"/";
        if (parts.count > 1) key = [key stringByAppendingFormat:@"/%@", parts[1]];
        static dispatch_once_t once;
        dispatch_once(&once, ^{ gWQEndpointCounts = [NSMutableDictionary new]; gWQStatsLock = [NSLock new]; });
        [gWQStatsLock lock];
        gWQEndpointCounts[key] = @([gWQEndpointCounts[key] unsignedLongLongValue] + 1);
        [gWQStatsLock unlock];
    }
    NSMutableDictionary<NSString *, NSString *> *headers = [NSMutableDictionary new];
    for (NSUInteger i = 1; i < lines.count; i++) {
        NSRange colon = [lines[i] rangeOfString:@":"];
        if (colon.location == NSNotFound) continue;
        headers[[lines[i] substringToIndex:colon.location].lowercaseString] =
            [[lines[i] substringFromIndex:colon.location + 1] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    }
    BOOL isHead = [method isEqualToString:@"HEAD"];
    NSTimeInterval blockedFor = 0;
    BOOL attempt = headers[@"authorization"] != nil;
    @synchronized (self) {
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        blockedFor = MAX(_authBlockedUntil, _peerBlockedUntil[peer].doubleValue) - now;
    }
    if (attempt && blockedFor > 0) {
        // Not even looked at: a guess made now must not learn whether it was right.
        NSDictionary *extra = @{@"Retry-After": [NSString stringWithFormat:@"%.0f", ceil(blockedFor)]};
        if ([target hasPrefix:@"/api"]) {
            NSDictionary *body = @{@"ok": @NO, @"error": @"locked", @"retryAfter": @((NSUInteger)ceil(blockedFor))};
            [self respond:fd status:429 type:@"application/json; charset=utf-8"
                     body:[NSJSONSerialization dataWithJSONObject:body options:0 error:nil] head:isHead extra:extra];
        } else {
            [self respond:fd status:429 type:@"text/plain; charset=utf-8"
                     body:[WQLocalized(@"WQ Files: password required.") dataUsingEncoding:NSUTF8StringEncoding]
                     head:isHead extra:extra];
        }
        return;
    }
    BOOL authorized = [self authorized:headers[@"authorization"]];
    if (attempt) {
        @synchronized (self) {
            if (!_peerFailures) { _peerFailures = [NSMutableDictionary new]; _peerBlockedUntil = [NSMutableDictionary new]; }
            if (authorized) {
                _authFailures = 0;
                [_peerFailures removeObjectForKey:peer];
                [_peerBlockedUntil removeObjectForKey:peer];
            } else {
                // The guessing address is the one that waits: one device on
                // the network can no longer lock everyone else out. All
                // addresses together still have a limit, far higher, for a
                // device that keeps changing its address.
                if (_peerFailures.count >= 256 && !_peerFailures[peer]) { [_peerFailures removeAllObjects]; [_peerBlockedUntil removeAllObjects]; }
                NSUInteger failures = _peerFailures[peer].unsignedIntegerValue + 1;
                _peerFailures[peer] = @(failures);
                NSTimeInterval lockout = WQWebAuthLockout(failures);
                if (lockout > 0) {
                    _peerBlockedUntil[peer] = @(CFAbsoluteTimeGetCurrent() + lockout);
                    wq_log(@"wifi sharing: %lu wrong passwords in a row from %@; refusing its sign-ins for %.0f s",
                           (unsigned long)failures, peer, lockout);
                }
                NSTimeInterval everyone = WQWebAuthLockoutForAll(++_authFailures);
                if (everyone > 0) {
                    _authBlockedUntil = CFAbsoluteTimeGetCurrent() + everyone;
                    wq_log(@"wifi sharing: %lu wrong passwords in a row from all addresses; refusing sign-ins for %.0f s",
                           (unsigned long)_authFailures, everyone);
                }
            }
        }
    }
    if (!authorized) {
        if (attempt) usleep(800000);   // slows down guessing
        if ([target hasPrefix:@"/api"] || [target isEqualToString:@"/llms.txt"]) {
            NSDictionary *body = @{@"ok": @NO, @"error": @"unauthorized",
                                   @"help": @"/api/help",
                                   @"message": @"Basic auth: user wq, password from the app"};
            NSData *data = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
            [self respond:fd status:401 type:@"application/json; charset=utf-8" body:data head:isHead
                    extra:@{@"WWW-Authenticate": @"Basic realm=\"WQ Files\", charset=\"UTF-8\"",
                            @"Link": @"</api/help>; rel=\"help\"",
                            @"X-WQ-Help": @"/api/help"}];
            return;
        }
        [self respond:fd status:401 type:@"text/plain; charset=utf-8"
                 body:[WQLocalized(@"WQ Files: password required.") dataUsingEncoding:NSUTF8StringEncoding]
                 head:isHead extra:@{@"WWW-Authenticate": @"Basic realm=\"WQ Files\", charset=\"UTF-8\"",
                                     @"X-WQ-Help": @"/api/help"}];
        return;
    }
    tWQGzipAccepted = [[headers[@"accept-encoding"] lowercaseString] containsString:@"gzip"];
    if ([method isEqualToString:@"PUT"]) {
        NSUInteger bodyStart = end.location + 4;
        NSData *early = [buffer subdataWithRange:NSMakeRange(bodyStart, buffer.length - bodyStart)];
        // Editing PUTs go to /browse/<path>; the upload form keeps /upload/.
        if ([target hasPrefix:@"/api/"]) {
            [self handleAPI:@"PUT" fd:fd target:target headers:headers early:early];
        } else if (!WQForceReadOnly() && self.allowEdits && [target hasPrefix:@"/browse/"]) {
            [self handleWrite:fd target:target headers:headers early:early];
        } else {
            [self handleUpload:fd target:target headers:headers early:early];
        }
        return;
    }
    if ([method isEqualToString:@"POST"] && [target hasPrefix:@"/api/batch"]) {
        NSUInteger bodyStart = end.location + 4;
        NSData *earlyBody = buffer.length > bodyStart
            ? [buffer subdataWithRange:NSMakeRange(bodyStart, buffer.length - bodyStart)] : [NSData data];
        [self handleAPI:method fd:fd target:target headers:headers early:earlyBody];
        return;
    }
    if ([target hasPrefix:@"/api/"]) {
        [self handleAPI:method fd:fd target:target headers:headers early:[NSData data]];
        return;
    }
    if (!WQForceReadOnly() && self.allowEdits && ([method isEqualToString:@"DELETE"] || [method isEqualToString:@"MKCOL"] ||
                            [method isEqualToString:@"MOVE"] || [method isEqualToString:@"COPY"])) {
        [self handleEditMethod:method fd:fd target:target headers:headers];
        return;
    }
    if ([method isEqualToString:@"GET"] && [target hasPrefix:@"/upload/"]) {
        [self answerUploadCheck:fd target:target headers:headers];
        return;
    }
    if (!isHead && ![method isEqualToString:@"GET"]) {
        [self respond:fd status:405 type:@"text/plain" body:[@"Not allowed" dataUsingEncoding:NSUTF8StringEncoding]
                 head:NO extra:@{@"Allow": @"GET, HEAD, PUT"}];
        return;
    }
    NSString *query = @"";
    NSRange q = [target rangeOfString:@"?"];
    if (q.location != NSNotFound) {
        query = [target substringFromIndex:q.location + 1];
        target = [target substringToIndex:q.location];
    }
    NSString *line = [NSString stringWithFormat:@"%@ %@", method, target.stringByRemovingPercentEncoding ?: target];
    void (^log)(NSString *) = self.requestHandler;
    if (log) dispatch_async(dispatch_get_main_queue(), ^{ log(line); });

    if ([target isEqualToString:@"/app.js"]) {
        [self respond:fd status:200 type:@"text/javascript; charset=utf-8" body:[kWQWebScript dataUsingEncoding:NSUTF8StringEncoding]
                 head:isHead extra:nil];
        return;
    }
    if ([target isEqualToString:@"/"] || [target isEqualToString:@"/browse"]) {
        NSString *accept = [headers[@"accept"] lowercaseString] ?: @"";
        NSString *agent = [headers[@"user-agent"] lowercaseString] ?: @"";
        BOOL wantsGuide = [accept containsString:@"text/markdown"] ||
            [agent containsString:@"curl"] || [agent containsString:@"python"] ||
            [agent containsString:@"wget"] || [agent containsString:@"okhttp"] ||
            [query containsString:@"format=md"];
        if (wantsGuide) {
            NSString *guide = WQAPIGuide(wq_wifi_autostart_address(), wq_wifi_autostart_password(),
                                         wq_wifi_autostart_entry_count());
            [self respond:fd status:200 type:@"text/markdown; charset=utf-8"
                     body:[guide dataUsingEncoding:NSUTF8StringEncoding] head:isHead extra:nil];
            return;
        }
        [self respond:fd status:302 type:@"text/plain" body:[NSData data] head:isHead extra:@{@"Location": @"/browse/"}];
        return;
    }
    NSString *route = nil;
    for (NSString *r in @[@"/browse/", @"/file/", @"/zip/"]) if ([target hasPrefix:r]) { route = r; break; }
    NSArray<NSString *> *components = route ? WQWebPathComponents([target substringFromIndex:route.length]) : nil;
    if (!components) {
        [self respondError:fd status:404 message:WQLocalized(@"Not found.") head:isHead];
        return;
    }
    struct stat st;
    NSString *path = [self resolve:components stat:&st];
    if (!path) {
        [self respondError:fd status:404 message:WQLocalized(@"Not found.") head:isHead];
        return;
    }
    if ([route isEqualToString:@"/browse/"]) {
        if (!S_ISDIR(st.st_mode)) {
            [self respond:fd status:302 type:@"text/plain" body:[NSData data] head:isHead
                    extra:@{@"Location": [@"/file/" stringByAppendingString:WQWebEncodePath(components)]}];
            return;
        }
        [self respond:fd status:200 type:@"text/html; charset=utf-8"
                 body:[[self pageFor:path components:components] dataUsingEncoding:NSUTF8StringEncoding] head:isHead
                extra:@{@"Content-Security-Policy": @"default-src 'none'; style-src 'unsafe-inline'; img-src data:; script-src 'self'; connect-src 'self'"}];
    } else if ([route isEqualToString:@"/file/"]) {
        if (!S_ISREG(st.st_mode)) {
            [self respondError:fd status:404 message:WQLocalized(@"Not found.") head:isHead];
            return;
        }
        BOOL download = [[query componentsSeparatedByString:@"&"] containsObject:@"dl=1"];
        // ?version=1: the token an editing PUT sends back as If-Match.
        if ([[query componentsSeparatedByString:@"&"] containsObject:@"version=1"]) {
            [self replyJSON:fd status:200 object:@{@"version": [NSString stringWithFormat:@"%lld-%lld",
                (long long)st.st_mtimespec.tv_sec, (long long)st.st_size]} head:isHead];
            return;
        }
        [self sendFile:fd path:path download:download range:headers[@"range"] head:isHead];
    } else {
        if (!S_ISDIR(st.st_mode)) {
            [self respondError:fd status:404 message:WQLocalized(@"Not found.") head:isHead];
            return;
        }
        [self sendZip:fd path:path components:components head:isHead];
    }
}

#pragma mark Uploads

// Whether an upload of `declared` bytes to `target` (/upload/<folder>/<name>)
// may start: 0 with the folder, its components and the name, or the HTTP
// status to refuse it with and the reason. Shared by the page's check before
// it sends a file and by the upload itself, so a refusal reaches the browser
// as text before gigabytes are sent for nothing.
- (int)checkUpload:(NSString *)target length:(unsigned long long)declared headers:(NSDictionary<NSString *, NSString *> *)headers
               dir:(NSString **)dirOut components:(NSArray<NSString *> **)componentsOut name:(NSString **)nameOut
           message:(NSString **)message
{
    NSRange q = [target rangeOfString:@"?"];
    if (q.location != NSNotFound) target = [target substringToIndex:q.location];
    if (!self.allowUploads) { *message = WQLocalized(@"Uploads are off."); return 403; }
    if (![headers[@"x-wq-upload"] isEqualToString:@"1"] || ![target hasPrefix:@"/upload/"]) { *message = @"Forbidden"; return 403; }
    NSArray<NSString *> *components = WQWebPathComponents([target substringFromIndex:8]);
    NSString *name = components.lastObject;
    if (!name.length || strlen(name.fileSystemRepresentation) > 255) { *message = WQLocalized(@"Not found."); return 400; }
    NSArray<NSString *> *dirComponents = [components subarrayWithRange:NSMakeRange(0, components.count - 1)];
    struct stat st;
    NSString *dir = (!dirComponents.count && _entries) ? nil : [self resolve:dirComponents stat:&st];   // not into a container root
    if (!dir || !S_ISDIR(st.st_mode)) { *message = WQLocalized(@"Not found."); return 404; }
    if (declared > (unsigned long long)LLONG_MAX) { *message = @"Bad Request"; return 400; }
    // Room for the upload twice (temporary copy, then next to its
    // destination) and a reserve, beside what uploads in progress hold.
    struct statfs fs;
    if (statfs(NSTemporaryDirectory().fileSystemRepresentation, &fs) == 0) {
        unsigned long long available = (unsigned long long)fs.f_bavail * fs.f_bsize;
        NSLock *lock = WQWebSpaceLock();
        [lock lock];
        unsigned long long unreserved = available > gWQWebReserved ? available - gWQWebReserved : 0;
        [lock unlock];
        if (!WQWebUploadFits(declared, unreserved)) { *message = WQLocalized(@"Not enough space on this device."); return 507; }
    }
    if ([headers[@"x-wq-replace"] isEqualToString:@"1"] && !self.replaceExisting) {
        *message = WQLocalized(@"Replace Existing Files is off. Reload the page.");
        return 403;
    }
    // Only a check: a file that would be replaced leaves the guard to the
    // replace path, as the upload itself does.
    if (![headers[@"x-wq-replace"] isEqualToString:@"1"]) {
        NSString *sqliteRefusal = wq_sqlite_import_refusal([dir stringByAppendingPathComponent:name], [NSSet set]);
        if (sqliteRefusal) { *message = sqliteRefusal; return 409; }
    }
    if (dirOut) *dirOut = dir;
    if (componentsOut) *componentsOut = dirComponents;
    if (nameOut) *nameOut = name;
    return 0;
}

// GET /upload/<folder>/<name> with X-WQ-Upload and X-WQ-Size: the page asks
// before each file, so "Not enough space" and the other refusals show as
// their reason instead of a dropped connection halfway through a big file.
- (void)answerUploadCheck:(int)fd target:(NSString *)target headers:(NSDictionary<NSString *, NSString *> *)headers
{
    unsigned long long size = 0;
    NSString *message = nil;
    int status = WQWebParseUnsigned(headers[@"x-wq-size"] ?: @"", &size)
        ? [self checkUpload:target length:size headers:headers dir:NULL components:NULL name:NULL message:&message]
        : 400;
    if (status == 400 && !message) message = @"Bad Request";
    [self respond:fd status:status ?: 200 type:@"text/plain; charset=utf-8"
             body:[(status ? message : @"OK") dataUsingEncoding:NSUTF8StringEncoding] head:NO extra:nil];
}

// Reads and drops the rest of a refused upload's body. Closing with bytes
// still coming makes the connection reset, and the browser then reports
// "network" instead of the answer it was sent.
- (void)discardBody:(int)fd remaining:(unsigned long long)remaining
{
    char *chunk = malloc(kWQWebChunk);
    while (chunk && remaining > 0 && !_stopped) {
        ssize_t n = recv(fd, chunk, (size_t)MIN((unsigned long long)kWQWebChunk, remaining), 0);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) break;
        remaining -= (unsigned long long)n;
    }
    free(chunk);
}

// PUT /upload/<folder>/<name>, raw file bytes as the body. The page sends an
// X-WQ-Upload header: a custom header makes browsers ask first (CORS
// preflight, which this server never allows), so other web sites can't upload.
- (void)handleUpload:(int)fd target:(NSString *)target headers:(NSDictionary<NSString *, NSString *> *)headers early:(NSData *)early
{
    atomic_fetch_add(&_uploadsInFlight, 1);
    [self receiveUpload:fd target:target headers:headers early:early];
    atomic_fetch_sub(&_uploadsInFlight, 1);
}

- (void)receiveUpload:(int)fd target:(NSString *)target headers:(NSDictionary<NSString *, NSString *> *)headers early:(NSData *)early
{
    void (^reply)(int, NSString *) = ^(int status, NSString *text) {
        [self respond:fd status:status type:@"text/plain; charset=utf-8" body:[text dataUsingEncoding:NSUTF8StringEncoding] head:NO extra:nil];
    };
    NSString *lengthText = headers[@"content-length"];
    if (!lengthText.length || headers[@"transfer-encoding"]) { reply(411, @"Length Required"); return; }
    // Digits only, all of them: "12abc" or "-1" is not a length.
    unsigned long long declared = 0;
    if (!WQWebParseUnsigned(lengthText, &declared) || declared > (unsigned long long)LLONG_MAX) { reply(400, @"Bad Request"); return; }
    long long length = (long long)declared;
    unsigned long long unread = declared - MIN((unsigned long long)early.length, declared);
    // A refusal is answered, then the rest of the body is read, so the
    // browser shows the reason.
    void (^refuse)(int, NSString *) = ^(int status, NSString *text) {
        reply(status, text);
        [self discardBody:fd remaining:unread];
    };
    NSString *dir = nil, *name = nil, *refusal = nil;
    NSArray<NSString *> *dirComponents = nil;
    int refused = [self checkUpload:target length:declared headers:headers dir:&dir components:&dirComponents name:&name message:&refusal];
    if (refused) { refuse(refused, refusal); return; }
    // An upload is written to temporary storage and then copied next to its
    // destination: room for both, and a reserve, before a byte is read.
    struct statfs fs;
    BOOL spaceKnown = statfs(NSTemporaryDirectory().fileSystemRepresentation, &fs) == 0;
    unsigned long long available = spaceKnown ? (unsigned long long)fs.f_bavail * fs.f_bsize : 0;
    unsigned long long reservation = declared > ULLONG_MAX / 2 ? ULLONG_MAX : declared * 2;
    if (spaceKnown && !WQWebReserveSpace(declared, reservation, available)) {
        refuse(507, WQLocalized(@"Not enough space on this device."));
        return;
    }
    if (!spaceKnown) reservation = 0;
    // Released however this request ends; by then the bytes are on disk (or gone).
    __attribute__((objc_precise_lifetime)) WQWebReservation *held = [[WQWebReservation alloc] initWithBytes:reservation];
    if ([headers[@"expect"].lowercaseString isEqualToString:@"100-continue"]) {
        static const char cont[] = "HTTP/1.1 100 Continue\r\n\r\n";
        WQWebSend(fd, cont, sizeof cont - 1);
    }
    NSString *temp = [NSTemporaryDirectory() stringByAppendingPathComponent:[@"WQUpload-" stringByAppendingString:NSUUID.UUID.UUIDString]];
    int out = open(temp.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL, 0600);
    if (out < 0) { refuse(500, @(strerror(errno))); return; }
    unsigned long long remaining = (unsigned long long)length;
    BOOL ok = YES;
    int writeError = 0;
    NSUInteger first = (NSUInteger)MIN((unsigned long long)early.length, remaining);
    if (first && write(out, early.bytes, first) != (ssize_t)first) { ok = NO; writeError = errno; }
    remaining -= first;
    char *chunk = malloc(kWQWebChunk);
    while (ok && remaining > 0 && !_stopped) {
        ssize_t n = recv(fd, chunk, (size_t)MIN((unsigned long long)kWQWebChunk, remaining), 0);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) { ok = NO; break; }
        if (write(out, chunk, (size_t)n) != n) { ok = NO; writeError = errno; break; }
        remaining -= (unsigned long long)n;
    }
    free(chunk);
    close(out);
    if (!ok || remaining > 0 || _stopped) {
        unlink(temp.fileSystemRepresentation);
        if (writeError == ENOSPC) reply(507, WQLocalized(@"Not enough space on this device."));
        else if (writeError) reply(500, @(strerror(writeError)));
        if (writeError && !_stopped) [self discardBody:fd remaining:remaining];
        return;   // otherwise the browser went away
    }
    // A -wal or -journal beside a database that is already here would be
    // read as part of it, as the app's own Import refuses.
    NSString *sqliteRefusal = wq_sqlite_import_refusal([dir stringByAppendingPathComponent:name], [NSSet set]);
    if (sqliteRefusal) {
        unlink(temp.fileSystemRepresentation);
        if (!_stopped) reply(409, sqliteRefusal);
        return;
    }
    // What an upload left behind when the app was killed in the middle of
    // it: such a file is hidden from every list, so nobody else removes it.
    // An hour old is no upload still being written.
    for (NSString *left in wq_list(dir, NULL) ?: @[]) {
        if (![left.lowercaseString hasPrefix:kWQUploadStagePrefix]) continue;
        NSString *stale = [dir stringByAppendingPathComponent:left];
        struct stat ls;
        if (lstat(stale.fileSystemRepresentation, &ls) == 0 && S_ISREG(ls.st_mode) && time(NULL) - ls.st_mtime > 3600 &&
            unlink(stale.fileSystemRepresentation) == 0)
            wq_log(@"wifi sharing: removed a leftover of an interrupted upload (%lld bytes)", (long long)ls.st_size);
    }
    // Stage the bytes on the destination volume outside the publish lock.
    // Only the final no-replace rename is serialized with Stop.
    NSString *stageName = [kWQUploadStagePrefix stringByAppendingString:NSUUID.UUID.UUIDString];
    NSString *stage = [dir stringByAppendingPathComponent:stageName];
    NSString *error = nil;
    BOOL staged = !_stopped && wq_create_file_from(stage, temp, &error);
    unlink(temp.fileSystemRepresentation);
    if (!staged) {
        if (!_stopped) reply(500, WQLocalizedFormat(@"Upload failed: %@", error ?: @"?"));
        return;
    }

    NSString *base = name.stringByDeletingPathExtension, *ext = name.pathExtension;
    NSString *finalName = nil;
    NSDictionary *identity = wq_item_identity(stage);
    // "name 2", "name 3"… up to 999, then a random suffix; the name part is
    // shortened when a suffix would make it longer than 255 bytes (DR-28).
    for (NSUInteger i = 1; identity && i <= 1000 && !finalName && !_stopped; i++) {
        NSString *candidate = i == 1 ? name
            : WQUploadCandidate(base, ext, i < 1000 ? [NSString stringWithFormat:@" %lu", (unsigned long)i]
                                                    : [@" " stringByAppendingString:[NSUUID.UUID.UUIDString substringToIndex:8]]);
        [_publishLock lock];
        BOOL permitted = !_stopped && self.allowUploads;
        BOOL published = permitted && wq_rename_expecting(stage, candidate, identity, &error);
        int publishError = errno;
        [_publishLock unlock];
        if (published) finalName = candidate;
        else if (!permitted || publishError != EEXIST) break;
    }
    // The stage name is our own random one; without an identity (it couldn't
    // be read) it is still removed rather than left behind.
    if (!finalName && (!identity || [identity isEqualToDictionary:wq_item_identity(stage)])) {
        if (unlink(stage.fileSystemRepresentation) != 0 && wq_grant(dir))
            unlink(stage.fileSystemRepresentation);
    }
    if (!finalName && _stopped) return;
    if (!finalName) { reply(500, WQLocalizedFormat(@"Upload failed: %@", error ?: @"?")); return; }
    wq_log(@"wifi sharing: uploaded %@ (%lld bytes) to %@", finalName, length, dir);
    NSString *line = [NSString stringWithFormat:@"PUT %@", [[@"/" stringByAppendingString:[dirComponents componentsJoinedByString:@"/"]] stringByAppendingPathComponent:finalName]];
    void (^log)(NSString *) = self.requestHandler;
    if (log) dispatch_async(dispatch_get_main_queue(), ^{ log(line); });
    NSData *json = [NSJSONSerialization dataWithJSONObject:@{@"name": finalName} options:0 error:nil];
    [self respond:fd status:201 type:@"application/json" body:json head:NO extra:nil];
}

- (BOOL)authorized:(NSString *)header
{
    if (![header.lowercaseString hasPrefix:@"basic "]) return NO;
    NSData *given = [[NSData alloc] initWithBase64EncodedString:[header substringFromIndex:6]
                                                        options:NSDataBase64DecodingIgnoreUnknownCharacters];
    if (given.length != _expectedAuth.length) return NO;
    const uint8_t *a = given.bytes, *b = _expectedAuth.bytes;
    uint8_t diff = 0;
    for (NSUInteger i = 0; i < given.length; i++) diff |= a[i] ^ b[i];   // constant time
    return diff == 0;
}

// Full path for components below the shared folder, or nil when something on
// the way is missing, a symbolic link, or (at the top of an enumerated
// container root) not one of the listed containers.
- (nullable NSString *)resolve:(NSArray<NSString *> *)components stat:(struct stat *)st
{
    NSString *current = _root;
    if (!wq_stat(current, st)) return nil;
    for (NSUInteger i = 0; i < components.count; i++) {
        if (!S_ISDIR(st->st_mode)) return nil;
        if (i == 0 && _entries) {
            WQWebEntry *entry = _entries[components[0]];
            if (!entry) return nil;
            current = entry.path;
            (void)wq_grant(current);
        } else {
            current = [current stringByAppendingPathComponent:components[i]];
        }
        if (!wq_stat(current, st) || S_ISLNK(st->st_mode)) return nil;
    }
    return current;
}

#pragma mark Editing over HTTP

static BOOL WQEditDeletePermanently(NSString *path, NSString **errorText);
static void WQAutostartSaveSnapshot(NSString *root, NSString *title, NSArray<WQWebEntry *> *entries,
                                    BOOL allowEdits, BOOL allowUploads);
static NSDictionary *_Nullable WQAutostartLoadSnapshot(void);
static NSArray<WQWebEntry *> *WQAllContainerEntries(NSString *_Nullable *_Nullable summary);
static NSArray<NSString *> *WQAppGroupCachedPaths(void);
static NSString *WQMediaRoot(void);
static NSString *WQLibraryRoot(void);
static BOOL WQRootReachable(NSString *path);
static NSDictionary<NSString *, NSNumber *> *WQRootCapabilities(void);

static long long WQRawCountPath(const char *cpath, int depth)
{
    DIR *d = opendir(cpath);
    if (!d) {
        NSString *p = @(cpath);
        if (wq_grant(p)) d = opendir(cpath);
    }
    if (!d) return 0;
    long long n = 0;
    struct dirent *e;
    while ((e = readdir(d))) {
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        n++;
        if (e->d_type == DT_DIR && depth > 1) {
            char child[4096];
            int len = snprintf(child, sizeof child, "%s/%s", cpath, e->d_name);
            if (len > 0 && (size_t)len < sizeof child) n += WQRawCountPath(child, depth - 1);
        }
    }
    closedir(d);
    return n;
}

static BOOL WQForceReadOnly(void);

// Every editing request must carry "X-WQ-Edit: 1". A cross-site HTML form
// cannot set a custom header, so another page in the browser cannot drive these
// methods with a password the browser has already filled in.
- (BOOL)editingAllowed:(NSDictionary<NSString *, NSString *> *)headers
{
    return !WQForceReadOnly() && self.allowEdits && [headers[@"x-wq-edit"] isEqualToString:@"1"];
}

static NSString *WQEditPath(NSString *target, NSDictionary<NSString *, NSString *> **queryOut)
{
    NSRange q = [target rangeOfString:@"?"];
    NSString *path = q.location == NSNotFound ? target : [target substringToIndex:q.location];
    NSMutableDictionary<NSString *, NSString *> *query = [NSMutableDictionary new];
    if (q.location != NSNotFound) {
        NSString *tail = [target substringFromIndex:q.location + 1];
        for (NSString *pair in [tail componentsSeparatedByString:@"&"]) {
            NSRange eq = [pair rangeOfString:@"="];
            if (eq.location == NSNotFound) query[pair] = @"";
            else query[[pair substringToIndex:eq.location]] = [pair substringFromIndex:eq.location + 1];
        }
    }
    if (queryOut) *queryOut = query;
    return path;
}

// Same body handling as handleUpload (length checks, disk-space check,
// 100-continue, streaming into a temporary file), but the caller decides where
// the bytes end up afterwards.
- (nullable NSString *)receiveBody:(int)fd headers:(NSDictionary<NSString *, NSString *> *)headers
                             early:(NSData *)early length:(long long *)outLength error:(NSString **)errorText
{
    NSString *lengthText = headers[@"content-length"];
    if (!lengthText.length || headers[@"transfer-encoding"]) {
        if (errorText) *errorText = @"Length Required";
        return nil;
    }
    unsigned long long declared = 0;
    if (!WQWebParseUnsigned(lengthText, &declared) || declared > (unsigned long long)LLONG_MAX) {
        if (errorText) *errorText = @"Bad Request";
        return nil;
    }
    long long length = (long long)declared;
    struct statfs fs;
    BOOL spaceKnown = statfs(NSTemporaryDirectory().fileSystemRepresentation, &fs) == 0;
    unsigned long long available = spaceKnown ? (unsigned long long)fs.f_bavail * fs.f_bsize : 0;
    if (spaceKnown && !WQWebUploadFits(declared, available)) {
        if (errorText) *errorText = WQLocalized(@"Not enough space on this device.");
        return nil;
    }
    if ([headers[@"expect"].lowercaseString isEqualToString:@"100-continue"]) {
        static const char cont[] = "HTTP/1.1 100 Continue\r\n\r\n";
        WQWebSend(fd, cont, sizeof cont - 1);
    }
    NSString *temp = [NSTemporaryDirectory() stringByAppendingPathComponent:
                      [@"WQEdit-" stringByAppendingString:NSUUID.UUID.UUIDString]];
    int out = open(temp.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL, 0600);
    if (out < 0) {
        if (errorText) *errorText = @(strerror(errno));
        return nil;
    }
    unsigned long long remaining = (unsigned long long)length;
    BOOL ok = YES;
    int writeError = 0;
    NSUInteger first = (NSUInteger)MIN((unsigned long long)early.length, remaining);
    if (first && write(out, early.bytes, first) != (ssize_t)first) { ok = NO; writeError = errno; }
    remaining -= first;
    char *chunk = malloc(kWQWebChunk);
    while (ok && remaining > 0 && !_stopped) {
        ssize_t n = recv(fd, chunk, (size_t)MIN((unsigned long long)kWQWebChunk, remaining), 0);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) { ok = NO; break; }
        if (write(out, chunk, (size_t)n) != n) { ok = NO; writeError = errno; break; }
        remaining -= (unsigned long long)n;
    }
    free(chunk);
    close(out);
    if (!ok || remaining > 0) {
        unlink(temp.fileSystemRepresentation);
        if (errorText) *errorText = writeError ? @(strerror(writeError)) : @"Bad Request";
        return nil;
    }
    if (outLength) *outLength = length;
    return temp;
}

// PUT /browse/<path>: creates a file, or overwrites one in place. An If-Match
// header holding the version from a previous GET (X-WQ-Version) refuses to
// overwrite when the file changed meanwhile (409), so a stale edit cannot
// silently win.
- (void)handleWrite:(int)fd target:(NSString *)target headers:(NSDictionary<NSString *, NSString *> *)headers early:(NSData *)early
{
    void (^reply)(int, NSString *) = ^(int status, NSString *text) {
        [self respond:fd status:status type:@"text/plain; charset=utf-8"
                 body:[text dataUsingEncoding:NSUTF8StringEncoding] head:NO extra:nil];
    };
    if (![self editingAllowed:headers]) { reply(403, @"Forbidden"); return; }
    NSString *path = WQEditPath(target, NULL);
    NSArray<NSString *> *components = WQWebPathComponents([path substringFromIndex:8]);
    if (!components.count) { reply(400, @"Bad Request"); return; }
    NSString *name = components.lastObject;
    if (!name.length || strlen(name.fileSystemRepresentation) > 255) { reply(400, @"Bad Request"); return; }
    NSArray<NSString *> *parentComponents = [components subarrayWithRange:NSMakeRange(0, components.count - 1)];
    struct stat st;
    NSString *parent = [self resolve:parentComponents stat:&st];
    if (!parent || !S_ISDIR(st.st_mode)) { reply(404, WQLocalized(@"Not found.")); return; }
    if (!wq_grant(parent)) { reply(403, WQLocalized(@"No permission.")); return; }
    NSString *dest = [parent stringByAppendingPathComponent:name];
    struct stat dst;
    BOOL exists = wq_stat(dest, &dst);
    if (exists && !S_ISREG(dst.st_mode)) { reply(409, @"Not a regular file"); return; }
    NSString *currentVersion = exists ? [NSString stringWithFormat:@"%lld-%lld",
        (long long)dst.st_mtimespec.tv_sec, (long long)dst.st_size] : nil;
    NSString *ifMatch = headers[@"if-match"];
    if (ifMatch.length && exists && ![ifMatch isEqualToString:currentVersion]) {
        [self replyJSON:fd status:409 object:@{@"error": @"conflict", @"version": currentVersion} head:NO];
        return;
    }
    long long length = 0;
    NSString *error = nil;
    NSString *temp = [self receiveBody:fd headers:headers early:early length:&length error:&error];
    if (!temp) { reply(400, error ?: @"Bad Request"); return; }
    BOOL ok;
    if (exists) {
        // wq_file_version, not wq_item_identity: the mutation API compares the
        // version it is given against the descriptor it opens.
        ok = ifMatch.length ? wq_write_from_file_if_unchanged(dest, temp, wq_file_version(dest), &error)
                            : wq_write_from_file(dest, temp, &error);
    } else {
        ok = wq_create_file_from(dest, temp, &error);
    }
    unlink(temp.fileSystemRepresentation);
    if (!ok) {
        struct stat now;
        NSString *nowVersion = wq_stat(dest, &now) ? [NSString stringWithFormat:@"%lld-%lld",
            (long long)now.st_mtimespec.tv_sec, (long long)now.st_size] : nil;
        if (ifMatch.length && nowVersion && ![nowVersion isEqualToString:currentVersion]) {
            [self replyJSON:fd status:409 object:@{@"error": @"conflict", @"version": nowVersion} head:NO];
            return;
        }
        reply(500, error ?: @"Write failed");
        return;
    }
    struct stat after;
    NSString *version = wq_stat(dest, &after)
        ? [NSString stringWithFormat:@"%lld-%lld", (long long)after.st_mtimespec.tv_sec, (long long)after.st_size] : @"";
    wq_log(@"wifi sharing: wrote %@ (%lld bytes)", dest, length);
    [self replyJSON:fd status:exists ? 200 : 201 object:@{@"path": dest, @"size": @(length), @"version": version} head:NO];
}

// DELETE / MKCOL / MOVE / COPY on /browse/<path>.
- (void)handleEditMethod:(NSString *)method fd:(int)fd target:(NSString *)target
                 headers:(NSDictionary<NSString *, NSString *> *)headers
{
    void (^reply)(int, NSString *) = ^(int status, NSString *text) {
        [self respond:fd status:status type:@"text/plain; charset=utf-8"
                 body:[text dataUsingEncoding:NSUTF8StringEncoding] head:NO extra:nil];
    };
    if (![self editingAllowed:headers]) { reply(403, @"Forbidden"); return; }
    NSDictionary<NSString *, NSString *> *query = nil;
    NSString *pathOnly = WQEditPath(target, &query);
    NSArray<NSString *> *components = [pathOnly hasPrefix:@"/browse/"]
        ? WQWebPathComponents([pathOnly substringFromIndex:8]) : nil;
    if (!components.count) { reply(400, @"Bad Request"); return; }
    if ([method isEqualToString:@"MKCOL"]) {
        NSString *name = components.lastObject;
        NSArray<NSString *> *parentComponents = [components subarrayWithRange:NSMakeRange(0, components.count - 1)];
        struct stat pst;
        NSString *parent = [self resolve:parentComponents stat:&pst];
        if (!parent || !S_ISDIR(pst.st_mode)) { reply(404, WQLocalized(@"Not found.")); return; }
        if (!wq_grant(parent)) { reply(403, WQLocalized(@"No permission.")); return; }
        NSString *dir = [parent stringByAppendingPathComponent:name];
        struct stat exists;
        if (wq_stat(dir, &exists)) { reply(405, @"Already exists"); return; }
        NSString *error = nil;
        if (!wq_create_dir(dir, &error)) { reply(500, error ?: @"Create failed"); return; }
        wq_log(@"wifi sharing: created folder %@", dir);
        [self replyJSON:fd status:201 object:@{@"path": dir} head:NO];
        return;
    }
    struct stat st;
    NSString *path = [self resolve:components stat:&st];
    if (!path) { reply(404, WQLocalized(@"Not found.")); return; }
    if (!wq_grant(path.stringByDeletingLastPathComponent)) { reply(403, WQLocalized(@"No permission.")); return; }

    if ([method isEqualToString:@"DELETE"]) {
        BOOL permanent = [query[@"permanent"] isEqualToString:@"1"];
        NSString *error = nil;
        if (S_ISDIR(st.st_mode)) {
            if (![query[@"recursive"] isEqualToString:@"1"]) { reply(409, @"Folder: add recursive=1"); return; }
            NSUInteger deleted = 0;
            NSString *unit = nil;
            BOOL ok = permanent
                ? WQEditDeletePermanently(path, &error)
                : wq_delete_tree_expecting(path, nil, nil, nil, &deleted, &unit, &error);
            if (!ok) { reply(500, error ?: @"Delete failed"); return; }
            wq_log(@"wifi sharing: deleted folder %@ (%lu items, permanent=%d)", path, (unsigned long)deleted, permanent);
            [self replyJSON:fd status:200 object:@{@"deleted": @(deleted), @"permanent": @(permanent)} head:NO];
            return;
        }
        BOOL ok = permanent ? WQEditDeletePermanently(path, &error) : wq_delete_expecting(path, nil, &error);
        if (!ok) { reply(500, error ?: @"Delete failed"); return; }
        wq_log(@"wifi sharing: deleted %@ (permanent=%d)", path, permanent);
        [self replyJSON:fd status:200 object:@{@"deleted": @1, @"permanent": @(permanent)} head:NO];
        return;
    }

    // MOVE / COPY: Destination: /browse/<new path> (a full URL is accepted too).
    NSString *destination = headers[@"destination"] ?: headers[@"x-wq-destination"];
    if ([destination containsString:@"://"]) {
        NSRange scheme = [destination rangeOfString:@"://"];
        NSString *rest = [destination substringFromIndex:NSMaxRange(scheme)];
        NSRange slash = [rest rangeOfString:@"/"];
        destination = slash.location == NSNotFound ? @"/" : [rest substringFromIndex:slash.location];
    }
    NSArray<NSString *> *dstComponents = [destination hasPrefix:@"/browse/"]
        ? WQWebPathComponents([destination substringFromIndex:8]) : nil;
    if (!dstComponents.count) { reply(400, @"Bad Destination"); return; }
    NSString *dstName = dstComponents.lastObject;
    NSArray<NSString *> *dstParentComponents = [dstComponents subarrayWithRange:NSMakeRange(0, dstComponents.count - 1)];
    struct stat pst;
    NSString *dstParent = [self resolve:dstParentComponents stat:&pst];
    if (!dstParent || !S_ISDIR(pst.st_mode)) { reply(404, WQLocalized(@"Not found.")); return; }
    if (!wq_grant(dstParent)) { reply(403, WQLocalized(@"No permission.")); return; }
    NSString *dst = [dstParent stringByAppendingPathComponent:dstName];
    struct stat existing;
    if (wq_stat(dst, &existing)) { reply(409, @"Destination exists"); return; }
    NSString *error = nil;
    if ([method isEqualToString:@"COPY"]) {
        if (S_ISDIR(st.st_mode)) { reply(501, @"Folders: use the page"); return; }
        if (!wq_copy_to_local(path, dst, &error)) { reply(500, error ?: @"Copy failed"); return; }
        [self replyJSON:fd status:201 object:@{@"path": dst} head:NO];
        return;
    }
    BOOL sameName = [dstName isEqualToString:components.lastObject];
    BOOL ok;
    if ([dstParent isEqualToString:path.stringByDeletingLastPathComponent]) {
        ok = wq_rename_expecting(path, dstName, nil, &error);
    } else if (sameName) {
        ok = wq_move_expecting(path, dstParent, nil, &error);
    } else {
        ok = wq_move_expecting(path, dstParent, nil, &error) &&
             wq_rename_expecting([dstParent stringByAppendingPathComponent:components.lastObject], dstName, nil, &error);
    }
    if (!ok) { reply(500, error ?: @"Move failed"); return; }
    wq_log(@"wifi sharing: moved %@ to %@", path, dst);
    [self replyJSON:fd status:200 object:@{@"path": dst} head:NO];
}

static _Thread_local BOOL tWQGzipAccepted;
static _Thread_local BOOL tWQApiResponse;
static _Thread_local CFAbsoluteTime tWQRequestStart;
static _Thread_local BOOL tWQTimed;
static NSMutableDictionary<NSString *, NSNumber *> *gWQEndpointCounts;
static NSLock *gWQStatsLock;
static double gWQSlowestSeconds;
static NSString *gWQSlowestPath;
static NSString *WQAPIGuide(NSString *address, NSString *password, NSUInteger containers);


static NSString *WQAPIGuide(NSString *address, NSString *password, NSUInteger containers)
{
    return [NSString stringWithFormat:@
"# WQ Files API\n\n"
"HTTP file access to every app container this device can reach. JSON in, JSON out; a few endpoints also stream NDJSON.\n\n"
"## Connect\n\n"
"- Base URL: `http://%@`\n"
"- Auth: HTTP Basic, user `wq`, password `%@`\n"
"- Containers: %lu\n"
"- Always send `Accept-Encoding: gzip`; listings compress about 9x.\n\n"
"## Discover\n\n"
"    GET /api/containers?q=wechat\n"
"    -> {count, containers:[{key,label,category,path}]}\n\n"
"`key` is the container UUID. Every other call takes it as the first path component,\n"
"or an absolute path under /private/var/mobile.\n\n"
"## Read\n\n"
"    GET /api/ls?p=<key>/Documents&format=text\n"
"    GET /api/ls?p=<key>&depth=2&kind=dir          two levels, folders only\n"
"    GET /api/ls?...&stat=0                        name/kind only: no stat, no token, fast\n"
"    GET /api/stat?p=<key>/Library/Preferences/x.plist\n"
"    GET /api/flags?p=<path>                        st_flags: uchg, schg, hidden, …\n"
"    GET /api/read?p=<key>/Documents/db.sqlite          (<= 64 MB, supports Range)\n"
"    GET /file/<key>/Documents/file.mp4                 (streamed, any size)\n\n"
"## Search without downloading everything\n\n"
"    GET /api/walk?p=<key>/Library&depth=4&files=1&max=20000\n"
"    GET /api/walk?...&since=<unix-seconds>     only files changed after that\n"
"    GET /api/walk?...&format=ndjson            one JSON object per line, streamed\n"
"    GET /api/find?p=<key>&name=splash&depth=8  name search, no full tree\n"
"    GET /api/find?p=<key>&match=^Ads?$&kind=dir  regex over names\n"
"    POST /api/batch {\"paths\":[...],\"kind\":\"dir\",\"depth\":2}  many folders at once\n"
"    GET /api/stats                     requests, per-endpoint counts, slowest call\n"
"    GET /api/grep?p=&pattern=&ext=      content search, served by Documents/wq-api.js\n\n"
"## Write (off by default)\n\n"
"    PUT    /api/write?p=<path>      body = bytes, optional If-Match: <version> (409 on conflict)\n"
"    POST   /api/flags?p=<path>&set=uchg,hidden   add flags (also clear=, flags=0x…)\n"
"    POST   /api/mkdir?p=<path>\n"
"    POST   /api/mv?from=<path>&to=<path>\n"
"    DELETE /api/rm?p=<path>&recursive=1[&permanent=1]\n\n"
"Every write needs `X-WQ-Edit: 1` and the read-only latch switched off in the app.\n\n"
"## Notes\n\n"
"- `version` from /api/stat is `<mtime>-<size>`; send it as If-Match when overwriting.\n"
"- Paths are canonical `/private/var/...`; `/var/...` is accepted.\n"
"- Errors: {ok:false, error:<code>, message:<text>} with a matching HTTP status.\n"
"- The service runs only while WQ Files is alive; keep-alive keeps it reachable in the background.\n"
"- Heavy scans: pass stat=0 and keep concurrency <= 4; stat on many paths in parallel can crash the app (docs/bug-concurrency-crash.md).\n",
    address ?: @"<device-ip>:8080", password ?: @"112233", (unsigned long)containers];
}


#pragma mark JS routes

// A small plugin host: Documents/wq-api.js may register a handle(req) that
// answers /api/* paths the native code does not know. Editing the file and
// restarting the server is enough — no rebuild.
static NSString *WQJSAPIPath(void)
{
    return [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject
            stringByAppendingPathComponent:@"wq-api.js"];
}

static NSString *WQJSDefaultScript(void)
{
    return @"// wq-api.js — custom /api routes. Edit, then restart the server.\n"
            "function handle(req) {\n"
            "  var p = req.path, q = req.params || {};\n"
            "  if (p !== \"/api/grep\") return null;\n"
            "  var root = q.p || q.under;\n"
            "  if (!root) return {status:400, type:\"application/json\", body:JSON.stringify({ok:false,error:\"p required\"})};\n"
            "  var re; try { re = new RegExp(q.pattern || \"\", \"i\"); } catch (e) { return {status:400, type:\"application/json\", body:JSON.stringify({ok:false,error:String(e)})}; }\n"
            "  var exts = (q.ext || \"json,js,plist,html,txt\").split(\",\");\n"
            "  var maxHits = parseInt(q.max || \"200\", 10), depth = parseInt(q.depth || \"6\", 10), hits = [], scanned = 0;\n"
            "  function walk(path, level) {\n"
            "    if (level > depth || hits.length >= maxHits) return;\n"
            "    var items = JSON.parse(wq.listJSON(path));\n"
            "    for (var i = 0; i < items.length; i++) {\n"
            "      var it = items[i], child = path + \"/\" + it.name;\n"
            "      if (it.kind === \"dir\") { walk(child, level + 1); continue; }\n"
            "      var ext = it.name.split(\".\").pop().toLowerCase();\n"
            "      if (exts.indexOf(ext) < 0) continue;\n"
            "      var st = wq.stat(child); if (!st || st.size > 524288) continue;\n"
            "      scanned++;\n"
            "      var text = wq.readText(child, 524288); if (!text) continue;\n"
            "      var m = text.match(re);\n"
            "      if (m) hits.push({path: child, match: m[0].slice(0, 120)});\n"
            "      if (hits.length >= maxHits) return;\n"
            "    }\n"
            "  }\n"
            "  walk(root, 0);\n"
            "  return {status:200, type:\"application/json\", body:JSON.stringify({ok:true, scanned:scanned, count:hits.length, hits:hits})};\n"
            "}\n";
}

static NSDictionary *WQJSDispatch(NSString *path, NSDictionary *params)
{
    NSString *scriptPath = WQJSAPIPath();
    static NSString *cachedScript;
    static NSDate *cachedDate;
    NSDate *modified = [NSFileManager.defaultManager attributesOfItemAtPath:scriptPath error:NULL][NSFileModificationDate];
    if (!cachedScript || ![modified isEqualToDate:cachedDate]) {
        NSString *script = [NSString stringWithContentsOfFile:scriptPath encoding:NSUTF8StringEncoding error:NULL];
        if (script.length && [script containsString:@"wq.list("]) {
            script = WQJSDefaultScript();   // older default bridge API
            [script writeToFile:scriptPath atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        }
        if (!script.length) {
            [[WQJSDefaultScript() dataUsingEncoding:NSUTF8StringEncoding] writeToFile:scriptPath atomically:YES];
            script = WQJSDefaultScript();
        }
        cachedScript = script;
        cachedDate = modified ?: NSDate.date;
    }
    JSContext *context = [JSContext new];
    context[@"wq"] = [WQJSBridge new];
    [context evaluateScript:cachedScript];
    JSValue *handle = context[@"handle"];
    if (!handle.isObject) return nil;
    JSValue *result = [handle callWithArguments:@[@{@"path": path, @"params": params}]];
    if (!result.isObject) return nil;
    NSDictionary *out = result.toDictionary;
    return [out[@"body"] isKindOfClass:NSString.class] ? out : nil;
}

#pragma mark API

// Small JSON API for scripts: the same server, auth and path model as the
// pages, but answers that are cheap to parse. Reads need nothing extra; writes
// still need allowEdits and X-WQ-Edit: 1, exactly like the page's edits.
static NSDictionary *WQAPIError(NSString *code, NSString *message)
{
    return @{@"ok": @NO, @"error": code, @"message": message ?: @""};
}

static NSString *WQAPIParam(NSString *target, NSString *name)
{
    NSRange q = [target rangeOfString:@"?"];
    if (q.location == NSNotFound) return nil;
    for (NSString *pair in [[target substringFromIndex:q.location + 1] componentsSeparatedByString:@"&"]) {
        NSRange eq = [pair rangeOfString:@"="];
        if (eq.location == NSNotFound) continue;
        if (![[pair substringToIndex:eq.location] isEqualToString:name]) continue;
        return [[pair substringFromIndex:eq.location + 1] stringByRemovingPercentEncoding];
    }
    return nil;
}

#pragma mark File flags

// st_flags names as ls -lO prints them (BSD). Aliases are accepted on input.
static NSArray<NSDictionary *> *WQFlagSpecs(void)
{
    static NSArray<NSDictionary *> *specs;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableArray *list = [NSMutableArray new];
#define WQ_FLAG_SPEC(name, value) [list addObject:@{@"name": name, @"bit": @((uint32_t)(value))}]
#ifdef UF_NODUMP
        WQ_FLAG_SPEC(@"nodump", UF_NODUMP);
#endif
#ifdef UF_IMMUTABLE
        WQ_FLAG_SPEC(@"uchg", UF_IMMUTABLE);
#endif
#ifdef UF_APPEND
        WQ_FLAG_SPEC(@"uappnd", UF_APPEND);
#endif
#ifdef UF_OPAQUE
        WQ_FLAG_SPEC(@"opaque", UF_OPAQUE);
#endif
#ifdef UF_COMPRESSED
        WQ_FLAG_SPEC(@"compressed", UF_COMPRESSED);
#endif
#ifdef UF_TRACKED
        WQ_FLAG_SPEC(@"tracked", UF_TRACKED);
#endif
#ifdef UF_DATAVAULT
        WQ_FLAG_SPEC(@"datavault", UF_DATAVAULT);
#endif
#ifdef UF_HIDDEN
        WQ_FLAG_SPEC(@"hidden", UF_HIDDEN);
#endif
#ifdef SF_ARCHIVED
        WQ_FLAG_SPEC(@"archived", SF_ARCHIVED);
#endif
#ifdef SF_IMMUTABLE
        WQ_FLAG_SPEC(@"schg", SF_IMMUTABLE);
#endif
#ifdef SF_APPEND
        WQ_FLAG_SPEC(@"sappnd", SF_APPEND);
#endif
#ifdef SF_RESTRICTED
        WQ_FLAG_SPEC(@"restricted", SF_RESTRICTED);
#endif
#ifdef SF_NOUNLINK
        WQ_FLAG_SPEC(@"nounlink", SF_NOUNLINK);
#endif
#ifdef SF_FIRMLINK
        WQ_FLAG_SPEC(@"firmlink", SF_FIRMLINK);
#endif
#ifdef SF_DATALESS
        WQ_FLAG_SPEC(@"dataless", SF_DATALESS);
#endif
#undef WQ_FLAG_SPEC
        specs = list.copy;
    });
    return specs;
}

static NSDictionary<NSString *, NSNumber *> *WQFlagLookup(void)
{
    static NSDictionary<NSString *, NSNumber *> *lookup;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableDictionary *map = [NSMutableDictionary new];
        for (NSDictionary *spec in WQFlagSpecs()) map[spec[@"name"]] = spec[@"bit"];
        map[@"immutable"] = map[@"uchg"];
        map[@"user-immutable"] = map[@"uchg"];
        map[@"append"] = map[@"uappnd"];
        map[@"user-append"] = map[@"uappnd"];
        map[@"system-immutable"] = map[@"schg"];
        map[@"system-append"] = map[@"sappnd"];
        lookup = map.copy;
    });
    return lookup;
}

static NSArray<NSString *> *WQFlagNamesFor(uint32_t flags)
{
    NSMutableArray<NSString *> *names = [NSMutableArray new];
    for (NSDictionary *spec in WQFlagSpecs())
        if (flags & [spec[@"bit"] unsignedIntValue]) [names addObject:spec[@"name"]];
    return names;
}

static BOOL WQFlagBitsFromList(NSString *list, uint32_t *bits)
{
    NSCharacterSet *separators = [NSCharacterSet characterSetWithCharactersInString:@", +"];
    for (NSString *raw in [list componentsSeparatedByCharactersInSet:separators]) {
        NSString *name = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet].lowercaseString;
        if (!name.length) continue;
        NSNumber *bit = WQFlagLookup()[name];
        if (!bit) return NO;
        *bits |= bit.unsignedIntValue;
    }
    return YES;
}

static BOOL WQFlagBitsFromNumber(NSString *text, uint32_t *bits)
{
    if (!text.length) return NO;
    const char *text8 = text.UTF8String;
    char *end = NULL;
    errno = 0;
    unsigned long long value = strtoull(text8, &end, 0);   // base 0: 0x2 and 2 both work
    if (errno || end == text8 || *end) return NO;
    *bits = (uint32_t)value;
    return YES;
}

static NSDictionary *WQFlagInfo(NSString *path, const struct stat *st)
{
    uint32_t flags = (uint32_t)st->st_flags;
    uint32_t known = 0;
    for (NSDictionary *spec in WQFlagSpecs()) known |= [spec[@"bit"] unsignedIntValue];
    NSMutableDictionary *out = [@{@"ok": @YES, @"path": path,
                                  @"flags": @(flags),
                                  @"hex": [NSString stringWithFormat:@"0x%x", flags],
                                  @"names": WQFlagNamesFor(flags),
                                  @"locked": @((flags & (UF_IMMUTABLE | SF_IMMUTABLE)) != 0)} mutableCopy];
    if (flags & ~known) out[@"unknown"] = [NSString stringWithFormat:@"0x%x", flags & ~known];
    return out;
}


- (NSString *)apiPathFrom:(NSString *)raw error:(NSString **)error
{
    if (!raw.length) { if (error) *error = @"missing p"; return nil; }
    NSString *p = raw;
    if ([p hasPrefix:@"/browse/"]) p = [p substringFromIndex:8];
    if ([p hasPrefix:@"/"]) {
        NSString *parent = p.stringByDeletingLastPathComponent;
        if (!wq_grant(parent) && !wq_grant(p)) { if (error) *error = @"no permission"; return nil; }
        struct stat st;
        if (!wq_stat(p, &st)) {
            if (error) *error = @"not found";
            return nil;
        }
        return p;
    }
    NSMutableArray<NSString *> *components = [NSMutableArray new];
    for (NSString *c in [p componentsSeparatedByString:@"/"]) if (c.length) [components addObject:c];
    struct stat st;
    NSString *path = components.count ? [self resolve:components stat:&st] : nil;
    if (!path && error) *error = @"not found";
    return path;
}

- (NSDictionary *)apiInfoFor:(NSString *)path
{
    struct stat st;
    if (!wq_stat(path, &st)) return nil;
    NSDictionary *full = @{@"path": path,
             @"name": path.lastPathComponent ?: @"",
             @"kind": S_ISDIR(st.st_mode) ? @"dir" : (S_ISLNK(st.st_mode) ? @"link" : @"file"),
             @"size": @((unsigned long long)st.st_size),
             @"mtime": @((long long)st.st_mtimespec.tv_sec),
             @"version": [NSString stringWithFormat:@"%lld-%lld", (long long)st.st_mtimespec.tv_sec, (long long)st.st_size],
             @"mode": @(st.st_mode & 07777)};
    NSString *wanted = [NSUserDefaults.standardUserDefaults stringForKey:@"WQInfoFields"];
    if (!wanted.length) return full;
    NSArray *keys = [wanted componentsSeparatedByString:@","];
    NSMutableDictionary *filtered = [NSMutableDictionary new];
    for (NSString *key in keys) {
        NSString *k = [key stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (full[k]) filtered[k] = full[k];
    }
    return filtered;
}

- (void)handleAPI:(NSString *)method fd:(int)fd target:(NSString *)target
          headers:(NSDictionary<NSString *, NSString *> *)headers early:(NSData *)early
{
    tWQApiResponse = YES;
    void (^send)(int, id) = ^(int status, id object) {
        [self replyJSON:fd status:status object:object head:NO];
    };
    NSString *path = target;
    NSRange q = [path rangeOfString:@"?"];
    if (q.location != NSNotFound) path = [path substringToIndex:q.location];

    if ([path isEqualToString:@"/api"] || [path isEqualToString:@"/api/help"] ||
        [path isEqualToString:@"/llms.txt"] || [path isEqualToString:@"/api/llms.txt"]) {
        NSString *guide = nil;
        NSString *customPath = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject
                                stringByAppendingPathComponent:@"wq-help.md"];
        if (customPath.length) guide = [NSString stringWithContentsOfFile:customPath encoding:NSUTF8StringEncoding error:NULL];
        if (!guide.length) {
            guide = WQAPIGuide(wq_wifi_autostart_address(), wq_wifi_autostart_password(),
                               wq_wifi_autostart_entry_count());
        }
        [self respond:fd status:200 type:@"text/markdown; charset=utf-8"
                 body:[guide dataUsingEncoding:NSUTF8StringEncoding] head:NO extra:nil];
        return;
    }

    if ([path isEqualToString:@"/api/containers"]) {
        NSString *needle = WQAPIParam(target, @"q");
        NSMutableArray *list = [NSMutableArray new];
        for (NSString *key in [_entries.allKeys sortedArrayUsingSelector:@selector(localizedStandardCompare:)]) {
            WQWebEntry *entry = _entries[key];
            NSString *label = WQContainerName(entry.path) ?: entry.label ?: key;
            NSString *bundleID = wq_bundle_id_for_container(entry.path) ?: @"";
            if (needle.length && ![label localizedCaseInsensitiveContainsString:needle] &&
                ![key localizedCaseInsensitiveContainsString:needle] &&
                ![bundleID localizedCaseInsensitiveContainsString:needle]) continue;
            NSString *category = [label componentsSeparatedByString:@" · "].firstObject ?: @"";
            [list addObject:@{@"key": key, @"label": label, @"category": category,
                              @"bundleID": bundleID, @"path": entry.path}];
        }
        send(200, @{@"ok": @YES, @"count": @(list.count), @"containers": list});
        return;
    }

    if ([path isEqualToString:@"/api/flags"]) {
        BOOL writing = [method isEqualToString:@"POST"];
        if (!writing && ![method isEqualToString:@"GET"] && ![method isEqualToString:@"HEAD"]) {
            send(405, WQAPIError(@"method", @"use GET or POST"));
            return;
        }
        NSString *error = nil;
        NSString *resolved = [self apiPathFrom:WQAPIParam(target, @"p") error:&error];
        if (!resolved) { send(404, WQAPIError(@"not_found", error ?: @"p required")); return; }
        struct stat st;
        if (!wq_stat(resolved, &st)) { send(404, WQAPIError(@"not_found", @"stat failed")); return; }
        if (writing) {
            if (![self editingAllowed:headers]) { send(403, WQAPIError(@"forbidden", @"edits are off")); return; }
            // set= / clear= touch only the named bits; flags= replaces the whole
            // word, which is the only way to clear a flag this build does not
            // know by name (SF_* on a jailbroken device, for example).
            uint32_t wanted = (uint32_t)st.st_flags;
            uint32_t bits = 0;
            BOOL any = NO;
            NSString *rawFlags = WQAPIParam(target, @"flags");
            NSString *rawSet = WQAPIParam(target, @"set");
            NSString *rawClear = WQAPIParam(target, @"clear");
            if (rawFlags.length) {
                if (!WQFlagBitsFromNumber(rawFlags, &wanted)) {
                    send(400, WQAPIError(@"bad_flags", @"flags= takes 0x… or a decimal number"));
                    return;
                }
                any = YES;
            }
            if (rawSet.length) {
                bits = 0;
                if (!WQFlagBitsFromList(rawSet, &bits)) { send(400, WQAPIError(@"bad_flags", @"unknown name in set=")); return; }
                wanted |= bits;
                any = YES;
            }
            if (rawClear.length) {
                bits = 0;
                if (!WQFlagBitsFromList(rawClear, &bits)) { send(400, WQAPIError(@"bad_flags", @"unknown name in clear=")); return; }
                wanted &= ~bits;
                any = YES;
            }
            if (!any) { send(400, WQAPIError(@"bad_flags", @"pass set=, clear= or flags=")); return; }
            int rc = lchflags(resolved.fileSystemRepresentation, wanted);
            if (rc != 0 && (errno == EACCES || errno == EPERM) && wq_grant(resolved)) {
                rc = lchflags(resolved.fileSystemRepresentation, wanted);
            }
            if (rc != 0) {
                int code = errno;
                send(500, @{@"ok": @NO, @"error": @"chflags_failed", @"errno": @(code),
                            @"message": [NSString stringWithFormat:@"chflags: %s", strerror(code)]});
                return;
            }
            if (!wq_stat(resolved, &st)) { send(500, WQAPIError(@"chflags_failed", @"stat after chflags failed")); return; }
        }
        send(200, WQFlagInfo(resolved, &st));
        return;
    }

    if ([path isEqualToString:@"/api/rawcount"]) {
        NSString *err = nil;
        NSString *resolved = [self apiPathFrom:WQAPIParam(target, @"p") error:&err];
        if (!resolved) { send(400, WQAPIError(@"bad_path", err ?: @"p required")); return; }
        NSInteger depth = MAX(1, MIN(8, [WQAPIParam(target, @"depth") integerValue] ?: 1));
        long long n = WQRawCountPath(resolved.fileSystemRepresentation, (int)depth);
        send(200, @{@"ok": @YES, @"count": @(n), @"depth": @(depth)});
        return;
    }
    if ([path isEqualToString:@"/api/lsmini"]) {
        NSString *error = nil;
        NSString *resolved = [self apiPathFrom:WQAPIParam(target, @"p") error:&error];
        if (!resolved) { send(404, WQAPIError(@"not_found", error)); return; }
        NSInteger depth = MAX(1, MIN(6, [WQAPIParam(target, @"depth") integerValue] ?: 1));
        NSMutableArray *items = [NSMutableArray new];
        NSMutableArray *queue = [NSMutableArray arrayWithObject:@[resolved, @0]];
        NSUInteger head = 0;
        while (head < queue.count) {
            @autoreleasepool {
                NSArray *entry = queue[head++];
                NSString *dir = entry[0];
                NSInteger level = [entry[1] integerValue];
                for (NSDictionary *child in wq_list_typed(dir, NULL)) {
                    NSString *name = child[@"name"];
                    [items addObject:@{@"name": name}];
                    if ([child[@"kind"] isEqualToString:@"dir"] && level + 1 < depth) {
                        [queue addObject:@[[dir stringByAppendingPathComponent:name], @(level + 1)]];
                    }
                }
            }
        }
        send(200, @{@"ok": @YES, @"count": @(items.count), @"items": items});
        return;
    }

    if ([path isEqualToString:@"/api/ls"] || [path isEqualToString:@"/api/stat"]) {
        NSString *error = nil;
        NSString *resolved = [self apiPathFrom:WQAPIParam(target, @"p") error:&error];
        if (!resolved) { send(404, WQAPIError(@"not_found", error)); return; }
        NSDictionary *info = [self apiInfoFor:resolved];
        if (!info) { send(404, WQAPIError(@"not_found", @"stat failed")); return; }
        if ([path isEqualToString:@"/api/stat"]) { send(200, @{@"ok": @YES, @"item": info}); return; }
        if (![info[@"kind"] isEqualToString:@"dir"]) { send(400, WQAPIError(@"not_a_folder", @"p is not a folder")); return; }
        NSInteger depth = MAX(1, MIN(6, [WQAPIParam(target, @"depth") integerValue] ?: 1));
        NSString *kindFilter = WQAPIParam(target, @"kind") ?: @"all";
        BOOL text = [WQAPIParam(target, @"format") isEqualToString:@"text"];
        // Directory traversal does not need sizes; stat (and its grant fallback)
        // is opt-in so a deep scan does not hammer the sandbox-token path.
        // Full info by default; a deep scan passes stat=0 to skip sizes (and the
        // grant fallback behind them), which is much faster and avoids the
        // sandbox-token path under heavy concurrency.
        BOOL wantStat = ![WQAPIParam(target, @"stat") isEqualToString:@"0"] || depth == 1;
        NSMutableArray *items = [NSMutableArray new];
        NSMutableString *lines = [NSMutableString new];
        NSMutableArray *queue = [NSMutableArray arrayWithObject:@[resolved, @0]];
        NSUInteger head = 0;
        while (head < queue.count) {
            @autoreleasepool {
                NSArray *entry = queue[head++];
                NSString *dir = entry[0];
                NSInteger level = [entry[1] integerValue];
                for (NSDictionary<NSString *, NSString *> *child in wq_list_typed(dir, NULL)) {
                    NSString *name = child[@"name"];
                    if ([name.lowercaseString hasPrefix:kWQUploadStagePrefix]) continue;
                    NSString *childPath = [dir stringByAppendingPathComponent:name];
                    BOOL isDir = [child[@"kind"] isEqualToString:@"dir"];
                    BOOL keep = [kindFilter isEqualToString:@"all"] ||
                                (isDir && [kindFilter isEqualToString:@"dir"]) ||
                                (!isDir && [kindFilter isEqualToString:@"file"]);
                    if (keep) {
                        NSDictionary *ci = wantStat ? [self apiInfoFor:childPath]
                            : @{@"name": name, @"kind": child[@"kind"] ?: @"file", @"path": childPath};
                        if (ci) {
                            if (text && depth == 1) {
                                [lines appendFormat:@"%@ %10llu %@ %@\n",
                                 isDir ? @"d" : ([child[@"kind"] isEqualToString:@"link"] ? @"l" : @"-"),
                                 [ci[@"size"] unsignedLongLongValue], ci[@"version"], name];
                            } else {
                                [items addObject:ci];
                            }
                        }
                    }
                    if (isDir && level + 1 < depth) [queue addObject:@[childPath, @(level + 1)]];
                }
            }
        }
        if (text && depth == 1) {
            [self respond:fd status:200 type:@"text/plain; charset=utf-8"
                     body:[lines dataUsingEncoding:NSUTF8StringEncoding] head:NO extra:nil];
        } else {
            send(200, @{@"ok": @YES, @"path": resolved, @"depth": @(depth), @"count": @(items.count), @"items": items});
        }
        return;
    }

    if ([path isEqualToString:@"/api/chmod"]) {
        if (![self editingAllowed:headers]) { send(403, WQAPIError(@"forbidden", @"edits are off")); return; }
        NSString *error = nil;
        NSString *resolved = [self apiPathFrom:WQAPIParam(target, @"p") error:&error];
        if (!resolved) { send(404, WQAPIError(@"not_found", error)); return; }
        NSString *modeText = WQAPIParam(target, @"mode") ?: @"0555";
        unsigned int mode = 0;
        sscanf(modeText.UTF8String, "%o", &mode);
        if (mode > 07777) { send(400, WQAPIError(@"bad_mode", @"mode must be octal")); return; }
        if (!wq_grant(resolved.stringByDeletingLastPathComponent) && !wq_grant(resolved)) {
            send(403, WQAPIError(@"no_permission", @"no sandbox grant")); return;
        }
        if (chmod(resolved.fileSystemRepresentation, (mode_t)mode) != 0) {
            send(500, WQAPIError(@"chmod_failed", [NSString stringWithUTF8String:strerror(errno)]));
            return;
        }
        send(200, @{@"ok": @YES, @"path": resolved, @"mode": modeText});
        return;
    }

    if ([path isEqualToString:@"/api/mkdir"]) {
        if (![self editingAllowed:headers]) { send(403, WQAPIError(@"forbidden", @"edits are off")); return; }
        NSString *raw = WQAPIParam(target, @"p");
        NSString *error = nil;
        NSString *name = raw.lastPathComponent;
        NSString *parent = [self apiPathFrom:raw.stringByDeletingLastPathComponent error:&error];
        if (!parent || !name.length) { send(404, WQAPIError(@"not_found", error ?: @"parent")); return; }
        NSString *dir = [parent stringByAppendingPathComponent:name];
        struct stat st;
        if (wq_stat(dir, &st)) { send(405, WQAPIError(@"exists", @"already exists")); return; }
        if (!wq_create_dir(dir, &error)) { send(500, WQAPIError(@"mkdir_failed", error)); return; }
        send(201, @{@"ok": @YES, @"path": dir});
        return;
    }

    if ([path isEqualToString:@"/api/walk"] || [path isEqualToString:@"/api/changes"]) {
        NSString *raw = WQAPIParam(target, @"p");
        NSString *error = nil;
        NSString *root = [self apiPathFrom:raw error:&error];
        if (!root) { send(404, WQAPIError(@"not_found", error)); return; }
        NSInteger depth = MAX(0, MIN(12, [WQAPIParam(target, @"depth") integerValue] ?: 3));
        NSInteger limit = MAX(1, MIN(200000, [WQAPIParam(target, @"max") integerValue] ?: 20000));
        BOOL filesOnly = [WQAPIParam(target, @"files") isEqualToString:@"1"];
        double since = [WQAPIParam(target, @"since") doubleValue];
        BOOL ndjson = [WQAPIParam(target, @"format") isEqualToString:@"ndjson"];
        NSMutableArray *items = [NSMutableArray new];
        NSMutableArray *queue = [NSMutableArray arrayWithObject:@[root, @0]];
        NSUInteger head = 0;
        BOOL truncated = NO;
        NSInteger emitted = 0;

        if (ndjson) {
            NSString *headText = [NSString stringWithFormat:
                @"HTTP/1.1 200 OK\r\nContent-Type: application/x-ndjson; charset=utf-8\r\n"
                 "Transfer-Encoding: chunked\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n"];
            NSData *headData = [headText dataUsingEncoding:NSUTF8StringEncoding];
            if (!WQWebSend(fd, headData.bytes, headData.length)) return;
        }

        while (head < queue.count) {
            @autoreleasepool {
                NSArray *item = queue[head++];
                NSString *dir = item[0];
                NSInteger level = [item[1] integerValue];
                for (NSDictionary<NSString *, NSString *> *entry in wq_list_typed(dir, NULL)) {
                    NSString *name = entry[@"name"];
                    NSString *kind = entry[@"kind"];
                    if ([name.lowercaseString hasPrefix:kWQUploadStagePrefix]) continue;
                    NSString *child = [dir stringByAppendingPathComponent:name];
                    BOOL isDir = [kind isEqualToString:@"dir"];
                    if (isDir) {
                        if (level < depth) [queue addObject:@[child, @(level + 1)]];
                        if (!filesOnly && !ndjson) {
                            [items addObject:@{@"path": child, @"kind": @"dir", @"size": @0, @"mtime": @0}];
                        }
                        continue;
                    }
                    NSDictionary *info = [self apiInfoFor:child];
                    if (!info) continue;
                    if (since > 0 && [info[@"mtime"] doubleValue] <= since) continue;
                    if (ndjson) {
                        NSData *line = [NSJSONSerialization dataWithJSONObject:info options:0 error:nil];
                        if (!WQWebChunk(fd, line)) return;
                        if (!WQWebChunk(fd, [NSData dataWithBytes:"\n" length:1])) return;
                        if (++emitted >= limit) { truncated = YES; break; }
                    } else {
                        [items addObject:info];
                        if (items.count >= (NSUInteger)limit) { truncated = YES; break; }
                    }
                }
            }
            if (!ndjson && items.count >= (NSUInteger)limit) { truncated = YES; break; }
        }
        if (ndjson) {
            WQWebSend(fd, "0\r\n\r\n", 5);
            return;
        }
        send(200, @{@"ok": @YES, @"root": root, @"depth": @(depth), @"count": @(items.count),
                    @"truncated": @(truncated), @"items": items});
        return;
    }

    if ([path isEqualToString:@"/api/find"]) {
        NSString *error = nil;
        NSString *root = [self apiPathFrom:WQAPIParam(target, @"p") ?: WQAPIParam(target, @"under") error:&error];
        if (!root) { send(404, WQAPIError(@"not_found", error)); return; }
        NSString *needle = [WQAPIParam(target, @"name") lowercaseString];
        NSString *pattern = WQAPIParam(target, @"match");
        NSString *kindFilter = WQAPIParam(target, @"kind") ?: @"file";
        NSRegularExpression *regex = pattern.length
            ? [NSRegularExpression regularExpressionWithPattern:pattern options:NSRegularExpressionCaseInsensitive error:NULL] : nil;
        NSInteger depth = MAX(0, MIN(16, [WQAPIParam(target, @"depth") integerValue] ?: 8));
        NSInteger limit = MAX(1, MIN(20000, [WQAPIParam(target, @"max") integerValue] ?: 2000));
        NSMutableArray *items = [NSMutableArray new];
        NSMutableArray *queue = [NSMutableArray arrayWithObject:@[root, @0]];
        NSUInteger head = 0;
        while (head < queue.count && items.count < (NSUInteger)limit) {
            @autoreleasepool {
                NSArray *entry = queue[head++];
                NSString *dir = entry[0];
                NSInteger level = [entry[1] integerValue];
                for (NSDictionary<NSString *, NSString *> *child in wq_list_typed(dir, NULL)) {
                    NSString *name = child[@"name"];
                    if ([name.lowercaseString hasPrefix:kWQUploadStagePrefix]) continue;
                    NSString *childPath = [dir stringByAppendingPathComponent:name];
                    BOOL isDir = [child[@"kind"] isEqualToString:@"dir"];
                    BOOL matched = NO;
                    if (regex) matched = [regex firstMatchInString:name options:0 range:NSMakeRange(0, name.length)] != nil;
                    else if (needle.length) matched = [name.lowercaseString containsString:needle];
                    else matched = YES;
                    BOOL keepKind = [kindFilter isEqualToString:@"all"] ||
                                    (isDir && [kindFilter isEqualToString:@"dir"]) ||
                                    (!isDir && [kindFilter isEqualToString:@"file"]);
                    if (matched && keepKind) {
                        NSDictionary *ci = [self apiInfoFor:childPath];
                        if (ci) [items addObject:ci];
                    }
                    if (isDir && level < depth) [queue addObject:@[childPath, @(level + 1)]];
                    if (items.count >= (NSUInteger)limit) break;
                }
            }
        }
        send(200, @{@"ok": @YES, @"root": root, @"count": @(items.count), @"items": items});
        return;
    }

    if ([path isEqualToString:@"/api/read"]) {
        NSString *error = nil;
        NSString *resolved = [self apiPathFrom:WQAPIParam(target, @"p") error:&error];
        if (!resolved) { send(404, WQAPIError(@"not_found", error)); return; }
        NSDictionary *info = [self apiInfoFor:resolved];
        if (!info || ![info[@"kind"] isEqualToString:@"file"]) { send(400, WQAPIError(@"not_a_file", @"p is not a file")); return; }
        if ([info[@"size"] unsignedLongLongValue] > (64ULL << 20)) {
            send(413, WQAPIError(@"too_large", @"use /file/ for files over 64 MB")); return;
        }
        unsigned long long size = [info[@"size"] unsignedLongLongValue];
        NSString *readError = nil;
        NSString *range = headers[@"range"];
        if ([range hasPrefix:@"bytes="]) {
            NSString *spec = [range substringFromIndex:6];
            NSArray *parts = [spec componentsSeparatedByString:@"-"];
            unsigned long long start = [parts.firstObject longLongValue];
            unsigned long long end = parts.count > 1 && [parts[1] length] ? [parts[1] longLongValue] : size - 1;
            if (end >= size) end = size ? size - 1 : 0;
            if (start > end) { send(416, WQAPIError(@"range", @"unsatisfiable")); return; }
            NSUInteger length = (NSUInteger)(end - start + 1);
            NSData *chunk = wq_read_range(resolved, start, length, &readError);
            if (!chunk) { send(500, WQAPIError(@"read_failed", readError)); return; }
            [self respond:fd status:206 type:@"application/octet-stream" body:chunk head:NO
                    extra:@{@"Content-Range": [NSString stringWithFormat:@"bytes %llu-%llu/%llu", start, end, size]}];
            return;
        }
        NSData *data = wq_read(resolved, 64 << 20, &readError);
        if (!data) { send(500, WQAPIError(@"read_failed", readError)); return; }
        [self respond:fd status:200 type:@"application/octet-stream" body:data head:NO extra:nil];
        return;
    }

    if ([path isEqualToString:@"/api/write"]) {
        if (![self editingAllowed:headers]) { send(403, WQAPIError(@"forbidden", @"edits are off")); return; }
        NSString *raw = WQAPIParam(target, @"p");
        NSString *error = nil;
        NSString *resolved = [self apiPathFrom:raw error:&error];
        struct stat dst;
        BOOL exists = resolved ? wq_stat(resolved, &dst) : NO;
        if (!resolved) {
            // create: resolve the parent, then add the last component
            NSString *p = [raw hasPrefix:@"/browse/"] ? [raw substringFromIndex:8] : raw;
            NSString *name = p.lastPathComponent;
            NSString *parentRaw = p.stringByDeletingLastPathComponent;
            NSString *parent = [self apiPathFrom:parentRaw error:&error];
            if (!parent || !name.length) { send(404, WQAPIError(@"not_found", error ?: @"parent missing")); return; }
            if (!wq_grant(parent)) { send(403, WQAPIError(@"no_permission", @"no permission")); return; }
            resolved = [parent stringByAppendingPathComponent:name];
        }
        NSString *currentVersion = exists ? [NSString stringWithFormat:@"%lld-%lld",
            (long long)dst.st_mtimespec.tv_sec, (long long)dst.st_size] : nil;
        NSString *ifMatch = headers[@"if-match"];
        if (ifMatch.length && exists && ![ifMatch isEqualToString:currentVersion]) {
            send(409, @{@"ok": @NO, @"error": @"conflict", @"version": currentVersion});
            return;
        }
        long long length = 0;
        NSString *temp = [self receiveBody:fd headers:headers early:early length:&length error:&error];
        if (!temp) { send(400, WQAPIError(@"bad_body", error)); return; }
        BOOL ok;
        if (exists) {
            ok = ifMatch.length ? wq_write_from_file_if_unchanged(resolved, temp, wq_file_version(resolved), &error)
                                : wq_write_from_file(resolved, temp, &error);
        } else {
            ok = wq_create_file_from(resolved, temp, &error);
        }
        unlink(temp.fileSystemRepresentation);
        if (!ok) { send(500, WQAPIError(@"write_failed", error)); return; }
        NSDictionary *info = [self apiInfoFor:resolved];
        send(exists ? 200 : 201, @{@"ok": @YES, @"path": resolved, @"size": @(length), @"version": info[@"version"] ?: @""});
        return;
    }

    if ([path isEqualToString:@"/api/rm"]) {
        if (![self editingAllowed:headers]) { send(403, WQAPIError(@"forbidden", @"edits are off")); return; }
        NSString *error = nil;
        NSString *resolved = [self apiPathFrom:WQAPIParam(target, @"p") error:&error];
        if (!resolved) { send(404, WQAPIError(@"not_found", error)); return; }
        struct stat st;
        wq_stat(resolved, &st);
        BOOL permanent = [WQAPIParam(target, @"permanent") isEqualToString:@"1"];
        NSString *deleteError = nil;
        if (S_ISDIR(st.st_mode)) {
            if (![WQAPIParam(target, @"recursive") isEqualToString:@"1"]) {
                send(409, WQAPIError(@"folder", @"add recursive=1")); return;
            }
            NSUInteger deleted = 0; NSString *unit = nil;
            BOOL ok = permanent ? WQEditDeletePermanently(resolved, &deleteError)
                                : wq_delete_tree_expecting(resolved, nil, nil, nil, &deleted, &unit, &deleteError);
            if (!ok) { send(500, WQAPIError(@"delete_failed", deleteError)); return; }
            send(200, @{@"ok": @YES, @"deleted": @(deleted), @"permanent": @(permanent)});
            return;
        }
        BOOL ok = permanent ? WQEditDeletePermanently(resolved, &deleteError)
                            : wq_delete_expecting(resolved, nil, &deleteError);
        if (!ok) { send(500, WQAPIError(@"delete_failed", deleteError)); return; }
        send(200, @{@"ok": @YES, @"deleted": @1, @"permanent": @(permanent)});
        return;
    }

    if ([path isEqualToString:@"/api/mv"]) {
        if (![self editingAllowed:headers]) { send(403, WQAPIError(@"forbidden", @"edits are off")); return; }
        NSString *error = nil;
        NSString *from = [self apiPathFrom:WQAPIParam(target, @"from") error:&error];
        if (!from) { send(404, WQAPIError(@"not_found", error ?: @"from")); return; }
        // The destination usually does not exist yet: resolve its parent.
        NSString *toRaw = WQAPIParam(target, @"to");
        NSString *to = [self apiPathFrom:toRaw error:&error];
        if (!to) {
            NSString *toName = toRaw.lastPathComponent;
            NSString *toParent = [self apiPathFrom:toRaw.stringByDeletingLastPathComponent error:&error];
            if (!toParent || !toName.length) { send(404, WQAPIError(@"not_found", error ?: @"to")); return; }
            to = [toParent stringByAppendingPathComponent:toName];
        }
        BOOL ok;
        if ([to.stringByDeletingLastPathComponent isEqualToString:from.stringByDeletingLastPathComponent]) {
            ok = wq_rename_expecting(from, to.lastPathComponent, nil, &error);
        } else if ([to.lastPathComponent isEqualToString:from.lastPathComponent]) {
            ok = wq_move_expecting(from, to.stringByDeletingLastPathComponent, nil, &error);
        } else {
            ok = wq_move_expecting(from, to.stringByDeletingLastPathComponent, nil, &error) &&
                 wq_rename_expecting([to.stringByDeletingLastPathComponent stringByAppendingPathComponent:from.lastPathComponent],
                                     to.lastPathComponent, nil, &error);
        }
        if (!ok) { send(500, WQAPIError(@"move_failed", error)); return; }
        send(200, @{@"ok": @YES, @"path": to});
        return;
    }

    if ([path isEqualToString:@"/api/capabilities"]) {
        NSMutableArray *rows = [NSMutableArray new];
        NSDictionary<NSString *, NSNumber *> *snapshot = WQRootCapabilities();
        for (NSString *root in @[WQMediaRoot(), WQLibraryRoot()]) {
            BOOL reachable = snapshot[root] ? snapshot[root].boolValue : WQRootReachable(root);
            [rows addObject:@{@"path": root, @"reachable": @(reachable)}];
        }
        send(200, @{@"ok": @YES, @"readOnly": @(WQForceReadOnly()),
                    @"help": @"/api/help",
                    @"version": [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"",
                    @"address": wq_wifi_autostart_address() ?: @"",
                    @"containers": @(wq_wifi_autostart_entry_count()),
                    @"uptime": @((NSUInteger)wq_wifi_autostart_uptime()),
                    @"roots": rows});
        return;
    }

    if ([path isEqualToString:@"/api/batch"] && [method isEqualToString:@"POST"]) {
        long long length = 0;
        NSString *bodyError = nil;
        NSString *temp = [self receiveBody:fd headers:headers early:early length:&length error:&bodyError];
        if (!temp) { send(400, WQAPIError(@"bad_body", bodyError)); return; }
        NSData *body = [NSData dataWithContentsOfFile:temp];
        unlink(temp.fileSystemRepresentation);
        id json = body ? [NSJSONSerialization JSONObjectWithData:body options:0 error:NULL] : nil;
        NSArray *paths = [json isKindOfClass:[NSDictionary class]] ? json[@"paths"] : nil;
        if (![paths isKindOfClass:[NSArray class]]) { send(400, WQAPIError(@"bad_request", @"paths[] required")); return; }
        NSInteger depth = [json[@"depth"] integerValue];
        if (depth < 1) depth = 1;
        if (depth > 6) depth = 6;
        NSString *kindFilter = json[@"kind"] ?: @"dir";
        NSMutableArray *results = [NSMutableArray new];
        for (NSString *raw in paths) {
            if (![raw isKindOfClass:[NSString class]]) continue;
            NSString *error = nil;
            NSString *resolved = [self apiPathFrom:raw error:&error];
            if (!resolved) { [results addObject:@{@"p": raw, @"ok": @NO, @"error": error ?: @"not found"}]; continue; }
            NSMutableArray *items = [NSMutableArray new];
            NSMutableArray *queue = [NSMutableArray arrayWithObject:@[resolved, @0]];
            NSUInteger head = 0;
            while (head < queue.count && items.count < 2000) {
                @autoreleasepool {
                    NSArray *entry = queue[head++];
                    NSString *dir = entry[0];
                    NSInteger level = [entry[1] integerValue];
                    for (NSDictionary<NSString *, NSString *> *child in wq_list_typed(dir, NULL)) {
                        NSString *name = child[@"name"];
                        if ([name.lowercaseString hasPrefix:kWQUploadStagePrefix]) continue;
                        NSString *childPath = [dir stringByAppendingPathComponent:name];
                        BOOL isDir = [child[@"kind"] isEqualToString:@"dir"];
                        if ([kindFilter isEqualToString:@"all"] || (isDir && [kindFilter isEqualToString:@"dir"]) ||
                            (!isDir && [kindFilter isEqualToString:@"file"])) {
                            NSDictionary *ci = [self apiInfoFor:childPath];
                            if (ci) [items addObject:ci];
                        }
                        if (isDir && level + 1 < depth) [queue addObject:@[childPath, @(level + 1)]];
                    }
                }
            }
            [results addObject:@{@"p": raw, @"ok": @YES, @"count": @(items.count), @"items": items}];
        }
        send(200, @{@"ok": @YES, @"results": results});
        return;
    }

    if ([path isEqualToString:@"/api/tune"]) {
        NSMutableDictionary *applied = [NSMutableDictionary new];
        NSString *hotdog = WQAPIParam(target, @"hotdog");
        if (hotdog) {
            [NSUserDefaults.standardUserDefaults setObject:@(hotdog.doubleValue) forKey:@"WQHotdogThrottleMs"];
            applied[@"hotdogThrottleMs"] = @(hotdog.doubleValue);
        }
        NSString *fields = WQAPIParam(target, @"fields");
        if (fields) {
            [NSUserDefaults.standardUserDefaults setObject:fields forKey:@"WQInfoFields"];
            applied[@"fields"] = fields;
        }
        NSString *clear = WQAPIParam(target, @"clear");
        if ([clear isEqualToString:@"fields"]) {
            [NSUserDefaults.standardUserDefaults removeObjectForKey:@"WQInfoFields"];
            applied[@"fields"] = @"all";
        }
        NSString *nogrant = WQAPIParam(target, @"nogrant");
        if (nogrant) {
            [NSUserDefaults.standardUserDefaults setBool:nogrant.integerValue != 0 forKey:@"WQStatNoGrant"];
            applied[@"statNoGrant"] = @(nogrant.integerValue != 0);
        }
        NSString *route = WQAPIParam(target, @"route");
        if (route) {
            [NSUserDefaults.standardUserDefaults setInteger:route.integerValue forKey:@"WQAccessRoute"];
            applied[@"route"] = @(route.integerValue);
        }
        send(200, @{@"ok": @YES, @"applied": applied});
        return;
    }

    if ([path isEqualToString:@"/api/stats"]) {
        static dispatch_once_t once;
        dispatch_once(&once, ^{ gWQEndpointCounts = [NSMutableDictionary new]; gWQStatsLock = [NSLock new]; });
        [gWQStatsLock lock];
        NSDictionary *endpoints = gWQEndpointCounts.copy;
        double slowest = gWQSlowestSeconds;
        NSString *slowestPath = gWQSlowestPath ?: @"";
        [gWQStatsLock unlock];
        send(200, @{@"ok": @YES,
                    @"uptime": @((NSUInteger)wq_wifi_autostart_uptime()),
                    @"hotd0gCalls": @(wq_hotdog_calls()),
                    @"requests": @(atomic_load(&gWQRequestCount)),
                    @"endpoints": endpoints,
                    @"slowest": @{@"path": slowestPath, @"seconds": @(slowest)}});
        return;
    }

    if ([path isEqualToString:@"/api/refresh"]) {
        NSDictionary *snapshot = WQAutostartLoadSnapshot();
        send(200, @{@"ok": @YES, @"scanCache": @(WQAllContainerEntries(nil).count),
                    @"appGroups": @(WQAppGroupCachedPaths().count),
                    @"lastShared": snapshot[@"root"] ?: @"",
                    @"note": @"lists reload automatically when the app rescans"});
        return;
    }

    {
        NSMutableDictionary *params = [NSMutableDictionary new];
        NSRange q = [target rangeOfString:@"?"];
        if (q.location != NSNotFound) {
            for (NSString *pair in [[target substringFromIndex:q.location + 1] componentsSeparatedByString:@"&"]) {
                NSRange eq = [pair rangeOfString:@"="];
                if (eq.location == NSNotFound) continue;
                NSString *key = [pair substringToIndex:eq.location];
                NSString *value = [[pair substringFromIndex:eq.location + 1] stringByRemovingPercentEncoding];
                params[key] = value ?: @"";
            }
        }
        NSString *rawP = params[@"p"] ?: params[@"under"];
        if (rawP.length) {
            NSString *resolved = [self apiPathFrom:rawP error:NULL];
            if (resolved.length) params[@"p"] = resolved;
        }
        NSDictionary *js = WQJSDispatch(path, params);
        if (js) {
            NSInteger status = [js[@"status"] integerValue] ?: 200;
            NSString *type = js[@"type"] ?: @"application/json";
            NSData *body = [js[@"body"] dataUsingEncoding:NSUTF8StringEncoding];
            [self respond:fd status:status type:type body:body head:NO extra:nil];
            return;
        }
    }
    send(404, WQAPIError(@"no_route", path));
}

#pragma mark Responses

static BOOL WQWebChunk(int fd, NSData *data)
{
    char head[32];
    int n = snprintf(head, sizeof head, "%lx\r\n", (unsigned long)data.length);
    if (!WQWebSend(fd, head, (size_t)n)) return NO;
    if (data.length && !WQWebSend(fd, data.bytes, data.length)) return NO;
    return WQWebSend(fd, "\r\n", 2);
}

static NSData *WQWebGzip(NSData *data)
{
    z_stream stream; memset(&stream, 0, sizeof stream);
    if (deflateInit2(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, 15 + 16, 8, Z_DEFAULT_STRATEGY) != Z_OK) return nil;
    stream.next_in = (Bytef *)data.bytes;
    stream.avail_in = (uInt)data.length;
    NSMutableData *out = [NSMutableData dataWithLength:compressBound(data.length) + 64];
    stream.next_out = out.mutableBytes;
    stream.avail_out = (uInt)out.length;
    int rc = deflate(&stream, Z_FINISH);
    if (rc != Z_STREAM_END) { deflateEnd(&stream); return nil; }
    out.length = stream.total_out;
    deflateEnd(&stream);
    return out;
}

- (void)respond:(int)fd status:(int)status type:(NSString *)type body:(NSData *)body head:(BOOL)head
          extra:(nullable NSDictionary<NSString *, NSString *> *)extra
{
    if (!tWQTimed && tWQRequestStart > 0) {
        tWQTimed = YES;
        double spent = CFAbsoluteTimeGetCurrent() - tWQRequestStart;
        static dispatch_once_t statsOnce;
        dispatch_once(&statsOnce, ^{ gWQEndpointCounts = [NSMutableDictionary new]; gWQStatsLock = [NSLock new]; });
        [gWQStatsLock lock];
        if (spent > gWQSlowestSeconds) { gWQSlowestSeconds = spent; gWQSlowestPath = self.lastRequestPath ?: @"?"; }
        [gWQStatsLock unlock];
    }
    NSMutableDictionary<NSString *, NSString *> *allExtra = [extra mutableCopy] ?: [NSMutableDictionary new];
    if (tWQApiResponse) {
        allExtra[@"X-WQ-Help"] = @"/api/help";
        allExtra[@"Link"] = @"</api/help>; rel=\"help\"";
    }
    if (tWQGzipAccepted && body.length > 2048 &&
        ([type hasPrefix:@"application/json"] || [type hasPrefix:@"text/"]) &&
        !allExtra[@"Content-Range"]) {
        NSData *packed = WQWebGzip(body);
        if (packed.length && packed.length < body.length) {
            body = packed;
            allExtra[@"Content-Encoding"] = @"gzip";
            allExtra[@"Vary"] = @"Accept-Encoding";
        }
    }
    extra = allExtra;
    NSDictionary *reasons = @{@200: @"OK", @201: @"Created", @206: @"Partial Content", @411: @"Length Required", @507: @"Insufficient Storage", @409: @"Conflict", @302: @"Found", @400: @"Bad Request", @401: @"Unauthorized", @429: @"Too Many Requests", @503: @"Service Unavailable",
                              @403: @"Forbidden", @404: @"Not Found", @405: @"Method Not Allowed", @416: @"Range Not Satisfiable",
                              @431: @"Request Header Fields Too Large", @500: @"Internal Server Error"};
    NSMutableString *h = [NSMutableString stringWithFormat:@"HTTP/1.1 %d %@\r\nContent-Type: %@\r\nContent-Length: %lu\r\n"
                          "Connection: close\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n"
                          "Referrer-Policy: no-referrer\r\nX-Frame-Options: DENY\r\n",
                          status, reasons[@(status)] ?: @"OK", type, (unsigned long)body.length];
    [extra enumerateKeysAndObjectsUsingBlock:^(NSString *k, NSString *v, BOOL * __unused stop) { [h appendFormat:@"%@: %@\r\n", k, v]; }];
    [h appendString:@"\r\n"];
    NSData *headData = [h dataUsingEncoding:NSUTF8StringEncoding];
    if (!WQWebSend(fd, headData.bytes, headData.length)) return;
    if (!head && body.length) WQWebSend(fd, body.bytes, body.length);
}

- (void)respondError:(int)fd status:(int)status message:(NSString *)message head:(BOOL)head
{
    NSString *page = [self pageShellWithTitle:_title body:[NSString stringWithFormat:@"<p class=\"empty\">%@</p>"
                                                           "<p><a class=\"pill\" href=\"/browse/\">%@</a></p>",
                                                           WQWebHTMLEscape(message), WQWebHTMLEscape(_title)]];
    [self respond:fd status:status type:@"text/html; charset=utf-8" body:[page dataUsingEncoding:NSUTF8StringEncoding] head:head
            extra:@{@"Content-Security-Policy": @"default-src 'none'; style-src 'unsafe-inline'"}];
}

static NSString *WQWebDisposition(NSString *kind, NSString *name)
{
    NSMutableString *ascii = [NSMutableString new];
    for (NSUInteger i = 0; i < name.length; i++) {
        unichar c = [name characterAtIndex:i];
        [ascii appendString:(c >= 0x20 && c < 0x7f && c != '"' && c != '\\') ? [NSString stringWithCharacters:&c length:1] : @"_"];
    }
    return [NSString stringWithFormat:@"%@; filename=\"%@\"; filename*=UTF-8''%@", kind, ascii, WQWebEncode(name)];
}

- (void)sendFile:(int)fd path:(NSString *)path download:(BOOL)download range:(nullable NSString *)range head:(BOOL)head
{
    int file = wq_open_for_reading(path);
    struct stat st;
    if (file < 0 || fstat(file, &st) != 0 || !S_ISREG(st.st_mode)) {
        if (file >= 0) close(file);
        [self respondError:fd status:403 message:WQLocalized(@"WQ Files can't open this file.") head:head];
        return;
    }
    unsigned long long size = (unsigned long long)st.st_size, start = 0, last = size ? size - 1 : 0;
    BOOL partial = NO;
    // One range, strictly parsed; anything malformed is ignored (the whole
    // file is sent), as HTTP allows.
    if (range && size > 0) {
        switch (WQWebParseRange(range, size, &start, &last)) {
            case WQWebRangeNone: start = 0; last = size - 1; break;
            case WQWebRangeUnsatisfiable:
                close(file);
                [self respond:fd status:416 type:@"text/plain" body:[NSData data] head:head
                        extra:@{@"Content-Range": [NSString stringWithFormat:@"bytes */%llu", size]}];
                return;
            case WQWebRangePartial: partial = YES; break;
        }
    }
    NSString *name = path.lastPathComponent;
    UTType *type = [UTType typeWithFilenameExtension:name.pathExtension];
    NSString *mime = type.preferredMIMEType ?: @"application/octet-stream";
    // Only types a browser shows without running anything open in the tab;
    // other text is shown as plain text, everything else downloads.
    BOOL media = [mime hasPrefix:@"image/"] || [mime hasPrefix:@"video/"] || [mime hasPrefix:@"audio/"] ||
                 [mime isEqualToString:@"application/pdf"];
    if ([mime isEqualToString:@"image/svg+xml"]) media = NO;
    BOOL text = !media && type && [type conformsToType:UTTypeText];
    BOOL inlineView = !download && (media || text);
    if (text) mime = @"text/plain; charset=utf-8";
    if (!inlineView && !text && !media) mime = @"application/octet-stream";
    unsigned long long length = size ? last - start + 1 : 0;
    NSMutableDictionary *extra = [@{@"Accept-Ranges": @"bytes",
                                    @"Content-Disposition": WQWebDisposition(inlineView ? @"inline" : @"attachment", name)} mutableCopy];
    if (![mime isEqualToString:@"application/pdf"]) extra[@"Content-Security-Policy"] = @"sandbox; default-src 'none'; img-src 'self'; media-src 'self'";
    if (partial) extra[@"Content-Range"] = [NSString stringWithFormat:@"bytes %llu-%llu/%llu", start, last, size];
    NSMutableString *h = [NSMutableString stringWithFormat:@"HTTP/1.1 %@\r\nContent-Type: %@\r\nContent-Length: %llu\r\n"
                          "Connection: close\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n"
                          "Referrer-Policy: no-referrer\r\n", partial ? @"206 Partial Content" : @"200 OK", mime, length];
    [extra enumerateKeysAndObjectsUsingBlock:^(NSString *k, NSString *v, BOOL * __unused stop) { [h appendFormat:@"%@: %@\r\n", k, v]; }];
    [h appendString:@"\r\n"];
    NSData *headData = [h dataUsingEncoding:NSUTF8StringEncoding];
    if (!WQWebSend(fd, headData.bytes, headData.length) || head) { close(file); return; }
    char *buffer = malloc(kWQWebChunk);
    unsigned long long offset = start, remaining = length;
    while (remaining > 0 && !_stopped) {
        size_t want = (size_t)MIN((unsigned long long)kWQWebChunk, remaining);
        ssize_t n = pread(file, buffer, want, (off_t)offset);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0 || !WQWebSend(fd, buffer, (size_t)n)) break;
        offset += (unsigned long long)n;
        remaining -= (unsigned long long)n;
    }
    free(buffer);
    close(file);
}

- (void)sendZip:(int)fd path:(NSString *)path components:(NSArray<NSString *> *)components head:(BOOL)head
{
    // HEAD: the headers only, without a length. Building the whole archive
    // (up to 4 GB of temporary storage) just to learn its size and drop it
    // is not worth it.
    if (head) {
        static const char reply[] = "HTTP/1.1 200 OK\r\nContent-Type: application/zip\r\nConnection: close\r\n"
                                    "Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n\r\n";
        WQWebSend(fd, reply, sizeof reply - 1);
        return;
    }
    NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:[@"WQWeb-" stringByAppendingString:NSUUID.UUID.UUIDString]];
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *name = components.count ? components.lastObject : (_title.length ? _title : path.lastPathComponent);
    NSString *zip = [dir stringByAppendingPathComponent:[[name stringByReplacingOccurrencesOfString:@"/" withString:@"_"] stringByAppendingPathExtension:@"zip"]];
    WQArchiveIO *io = [WQArchiveIO new];
    io.stat = ^BOOL(NSString *p, struct stat *s) { return wq_stat(p, s); };
    io.list = ^NSArray<NSString *> *(NSString *d) {
        return [wq_list(d, NULL) filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:
            ^BOOL(NSString *name, NSDictionary *__unused bindings) {
                return ![name.lowercaseString hasPrefix:kWQUploadStagePrefix];
            }]];
    };
    io.openRead = ^int(NSString *p) { return wq_open_for_reading(p); };
    io.skipUnreadable = YES;
    io.expectedUnreadableNames = [NSSet setWithObject:@".com.apple.mobile_container_manager.metadata.plist"];
    NSArray<NSString *> *paths = @[path];
    if (!components.count && _entries) paths = [_entries.allValues valueForKey:@"path"];
    NSString *error = nil;
    __weak typeof(self) weakSelf = self;
    // One archive at a time: each is built in temporary storage first (up
    // to 4 GB), so a few requests at once could fill the device.
    static dispatch_semaphore_t oneZip;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ oneZip = dispatch_semaphore_create(1); });
    while (dispatch_semaphore_wait(oneZip, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2)) != 0) {
        if (_stopped || WQWebClientGone(fd)) { [NSFileManager.defaultManager removeItemAtPath:dir error:nil]; return; }
    }
    // The archive is built in full before the first byte is sent, so a
    // browser that left (a closed tab, a reload) went unnoticed until the
    // end. Looked at four times a second, not for every block written.
    __block CFAbsoluteTime lastLook = 0;
    __block BOOL gone = NO;
    NSUInteger special = 0;
    BOOL ok = wq_zip_write(paths, zip, io, ^BOOL {
        WQWebServer *me = weakSelf;
        if (!me || me->_stopped || gone) return YES;
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (now - lastLook < 0.25) return NO;
        lastLook = now;
        gone = WQWebClientGone(fd);
        return gone;
    }, nil, &special, &error);
    dispatch_semaphore_signal(oneZip);
    if (!ok && gone) {
        wq_log(@"wifi sharing: the browser left while a ZIP was being built; stopped");
        [NSFileManager.defaultManager removeItemAtPath:dir error:nil];
        return;
    }
    if (!ok) {
        [NSFileManager.defaultManager removeItemAtPath:dir error:nil];
        [self respondError:fd status:500 message:WQLocalizedFormat(@"The ZIP could not be created: %@", error ?: @"?") head:head];
        return;
    }
    // Items were left out (unreadable, or links and special files a ZIP
    // can't hold): the download says so in its name rather than passing for
    // a complete copy, as Share's ZIP says so before it goes anywhere.
    NSUInteger omitted = io.unreadable + special;
    if (omitted) {
        NSString *marked = [dir stringByAppendingPathComponent:[WQLocalizedFormat(@"%@ (%lu items left out)",
                            zip.lastPathComponent.stringByDeletingPathExtension, (unsigned long)omitted)
                            stringByAppendingPathExtension:@"zip"]];
        if (rename(zip.fileSystemRepresentation, marked.fileSystemRepresentation) == 0) zip = marked;
        wq_log(@"wifi sharing: ZIP of %@ leaves out %lu unreadable items and %lu links or special files", name,
               (unsigned long)io.unreadable, (unsigned long)special);
    }
    int file = open(zip.fileSystemRepresentation, O_RDONLY);
    struct stat st;
    if (file >= 0 && fstat(file, &st) == 0) {
        NSString *h = [NSString stringWithFormat:@"HTTP/1.1 200 OK\r\nContent-Type: application/zip\r\nContent-Length: %lld\r\n"
                       "Content-Disposition: %@\r\nConnection: close\r\nCache-Control: no-store\r\n"
                       "X-Content-Type-Options: nosniff\r\n\r\n",
                       (long long)st.st_size, WQWebDisposition(@"attachment", zip.lastPathComponent)];
        NSData *headData = [h dataUsingEncoding:NSUTF8StringEncoding];
        if (WQWebSend(fd, headData.bytes, headData.length) && !head) {
            char *buffer = malloc(kWQWebChunk);
            ssize_t n;
            while (!_stopped && (n = read(file, buffer, kWQWebChunk)) > 0) if (!WQWebSend(fd, buffer, (size_t)n)) break;
            free(buffer);
        }
    }
    if (file >= 0) close(file);
    [NSFileManager.defaultManager removeItemAtPath:dir error:nil];
}

- (void)replyJSON:(int)fd status:(int)status object:(id)object head:(BOOL)head
{
    NSData *body = [NSJSONSerialization dataWithJSONObject:object options:0 error:nil] ?: [NSData data];
    [self respond:fd status:status type:@"application/json; charset=utf-8" body:body head:head extra:nil];
}

// Direct removal with no backup: only for DELETE ?permanent=1, which the caller
// asked for explicitly. Everything else goes through wq_delete / wq_delete_tree
// so Recently Deleted can restore it.
static BOOL WQEditDeletePermanently(NSString *path, NSString **errorText)
{
    NSString *parent = path.stringByDeletingLastPathComponent;
    if (!wq_grant(parent)) {
        if (errorText) *errorText = WQLocalized(@"No permission.");
        return NO;
    }
    NSError *error = nil;
    if (![NSFileManager.defaultManager removeItemAtPath:path error:&error]) {
        if (errorText) *errorText = error.localizedDescription ?: @"Delete failed";
        return NO;
    }
    return YES;
}

static NSString *_Nullable WQContainerName(NSString *path);
static NSString *WQContainerPrefix(NSString *root);

#pragma mark Page

- (NSArray<WQWebItem *> *)itemsIn:(NSString *)path components:(NSArray<NSString *> *)components error:(NSString **)error
{
    NSMutableArray<WQWebItem *> *items = [NSMutableArray new];
    NSArray<NSString *> *names;
    if (!components.count && _entries) names = _entries.allKeys;
    else names = wq_list(path, error);
    if (!names) return nil;
    BOOL containers = [@[@"Application", @"AppGroup", @"PluginKitPlugin", @"InternalDaemon", @"System"]
                       containsObject:path.lastPathComponent];
    for (NSString *name in names) {
        if ([name.lowercaseString hasPrefix:kWQUploadStagePrefix]) continue;
        WQWebItem *item = [WQWebItem new];
        item.name = name;
        WQWebEntry *entry = (!components.count && _entries) ? _entries[name] : nil;
        item.path = entry ? entry.path : [path stringByAppendingPathComponent:name];
        item.label = entry ? (WQContainerName(entry.path) ?: entry.label) : nil;
        if (entry) {
            // Every container is a folder we already reached once; stat'ing and
            // granting all of them here would take seconds for ~1600 rows.
            item.isDir = YES;
            item.readable = YES;
            [items addObject:item];
            continue;
        }
        struct stat st;
        if (!wq_stat(item.path, &st)) continue;
        item.isLink = S_ISLNK(st.st_mode);
        item.isDir = S_ISDIR(st.st_mode);
        item.readable = !item.isLink && wq_stat_readable(&st);
        item.size = (unsigned long long)st.st_size;
        item.modified = wq_date_for_timespec(st.st_mtimespec);
        if (!item.label && containers && item.isDir && WQWebLooksLikeUUID(name)) {
            NSString *bid = wq_container_label(item.path);
            item.label = bid ? (wq_display_name(bid) ?: bid) : nil;
        }
        [items addObject:item];
    }
    [items sortUsingComparator:^NSComparisonResult(WQWebItem *a, WQWebItem *b) {
        if (a.label.length || b.label.length) {
            return [(a.label ?: a.name) localizedStandardCompare:(b.label ?: b.name)];
        }
        if (a.isDir != b.isDir) return a.isDir ? NSOrderedAscending : NSOrderedDescending;
        return [(a.label ?: a.name) localizedStandardCompare:(b.label ?: b.name)];
    }];
    return items;
}

// Upload: Upload Files button and drag and drop, one PUT per file with a
// progress bar; texts come from data- attributes so they are translated.
static NSString *const kWQWebScript =
    @"(function(){var b=document.body,base=b.dataset.upload;if(!base)return;"
    "var input=document.getElementById('wq-up'),box=document.getElementById('wq-box'),"
    "label=document.getElementById('wq-label'),bar=document.getElementById('wq-bar');"
    "function fmt(t,v){return t.replace('%@',v);}"
    "function lost(){label.textContent=b.dataset.lost;}"
    "function head(x,f){x.setRequestHeader('X-WQ-Upload','1');if(b.dataset.replace)x.setRequestHeader('X-WQ-Replace','1');}"
    "function failed(x){label.textContent=fmt(b.dataset.failed,x.responseText||x.status);}"
    "function send(files,i){if(i>=files.length){label.textContent=b.dataset.done;setTimeout(function(){location.reload();},700);return;}"
    "var f=files[i],url=base+encodeURIComponent(f.name),c=new XMLHttpRequest();box.hidden=false;bar.value=0;"
    "label.textContent=fmt(b.dataset.uploading,f.name)+(files.length>1?' ('+(i+1)+'/'+files.length+')':'');"
    "c.open('GET',url);head(c,f);c.setRequestHeader('X-WQ-Size',String(f.size));"
    "c.onload=function(){if(c.status>=200&&c.status<300)put(files,i,f,url);else failed(c);};c.onerror=lost;c.send();}"
    "function put(files,i,f,url){var x=new XMLHttpRequest();x.open('PUT',url);head(x,f);"
    "x.upload.onprogress=function(e){if(e.lengthComputable)bar.value=e.loaded/e.total;};"
    "x.onload=function(){if(x.status>=200&&x.status<300)send(files,i+1);else failed(x);};"
    "x.onerror=lost;x.send(f);}"
    "input.addEventListener('change',function(){if(input.files.length)send(Array.prototype.slice.call(input.files),0);});"
    "document.addEventListener('dragover',function(e){e.preventDefault();b.classList.add('drag');});"
    "document.addEventListener('dragleave',function(e){if(!e.relatedTarget)b.classList.remove('drag');});"
    "document.addEventListener('drop',function(e){e.preventDefault();b.classList.remove('drag');"
    "var fs=Array.prototype.slice.call(e.dataTransfer.files||[]);if(fs.length)send(fs,0);});})();";

static NSString *const kWQWebUploadIcon =
    @"<svg viewBox=\"0 0 24 24\" aria-hidden=\"true\"><path fill=\"currentColor\" d=\"M12 21a1 1 0 0 1-1-1v-9.6l-3.3 3.3a1 1 0 1 1-1.4-1.4l5-5a1 1 0 0 1 1.4 0l5 5a1 1 0 1 1-1.4 1.4L13 10.4V20a1 1 0 0 1-1 1zM5 5a1 1 0 0 1 1-1h12a1 1 0 1 1 0 2H6a1 1 0 0 1-1-1z\"/></svg>";

static NSString *const kWQWebFolderIcon =
    @"<svg viewBox=\"0 0 24 24\" aria-hidden=\"true\"><path fill=\"currentColor\" d=\"M3 6.5A2.5 2.5 0 0 1 5.5 4h3.6c.6 0 1.2.25 1.6.7L12 6h6.5A2.5 2.5 0 0 1 21 8.5v9a2.5 2.5 0 0 1-2.5 2.5h-13A2.5 2.5 0 0 1 3 17.5z\"/></svg>";
static NSString *const kWQWebFileIcon =
    @"<svg viewBox=\"0 0 24 24\" aria-hidden=\"true\"><path fill=\"currentColor\" d=\"M6.5 2h7.2c.5 0 1 .2 1.4.6l4.3 4.3c.4.4.6.9.6 1.4V19.5A2.5 2.5 0 0 1 17.5 22h-11A2.5 2.5 0 0 1 4 19.5v-15A2.5 2.5 0 0 1 6.5 2zM13 3.8V8c0 .55.45 1 1 1h4.2z\"/></svg>";
static NSString *const kWQWebLinkIcon =
    @"<svg viewBox=\"0 0 24 24\" aria-hidden=\"true\"><path fill=\"currentColor\" d=\"M10.6 13.4a1 1 0 0 1 0-1.4l3.5-3.5a3 3 0 1 1 4.2 4.2l-2 2a1 1 0 1 1-1.4-1.4l2-2a1 1 0 1 0-1.4-1.4l-3.5 3.5a1 1 0 0 1-1.4 0zm2.8-2.8a1 1 0 0 1 0 1.4l-3.5 3.5a3 3 0 1 1-4.2-4.2l2-2a1 1 0 0 1 1.4 1.4l-2 2a1 1 0 1 0 1.4 1.4l3.5-3.5a1 1 0 0 1 1.4 0z\"/></svg>";
static NSString *const kWQWebDownloadIcon =
    @"<svg viewBox=\"0 0 24 24\" aria-hidden=\"true\"><path fill=\"currentColor\" d=\"M12 3a1 1 0 0 1 1 1v9.6l3.3-3.3a1 1 0 1 1 1.4 1.4l-5 5a1 1 0 0 1-1.4 0l-5-5a1 1 0 1 1 1.4-1.4l3.3 3.3V4a1 1 0 0 1 1-1zM5 19a1 1 0 0 1 1-1h12a1 1 0 1 1 0 2H6a1 1 0 0 1-1-1z\"/></svg>";

// Tile tone for a file (WQ Prism uses colored tiles like the app's cards).
static NSString *WQWebTone(WQWebItem *item)
{
    if (item.isDir) return @"sky";
    UTType *type = [UTType typeWithFilenameExtension:item.name.pathExtension];
    if (!type) return @"gray";
    if ([type conformsToType:UTTypeImage]) return @"pink";
    if ([type conformsToType:UTTypeMovie] || [type conformsToType:UTTypeVideo]) return @"violet";
    if ([type conformsToType:UTTypeAudio]) return @"orange";
    if ([type conformsToType:UTTypeArchive]) return @"amber";
    if ([type conformsToType:UTTypeDatabase] || [item.name.pathExtension.lowercaseString isEqualToString:@"sqlite"]) return @"mint";
    if ([type conformsToType:UTTypeText] || [type conformsToType:UTTypePropertyList]) return @"indigo";
    return @"gray";
}

- (NSString *)styleSheet
{
    BOOL prism = wq_prism_enabled();
    NSMutableString *css = [NSMutableString stringWithString:
        @":root{color-scheme:light dark}"
        "*{box-sizing:border-box}"
        "body{margin:0;min-height:100vh;font:16px/1.4 -apple-system,BlinkMacSystemFont,\"SF Pro Text\",\"Segoe UI\",Roboto,\"Helvetica Neue\",Arial,sans-serif;"
        "-webkit-font-smoothing:antialiased;color:var(--text);background:var(--bg)}"
        "a{color:inherit;text-decoration:none}"
        ".wrap{max-width:920px;margin:0 auto;padding:28px 16px 56px}"
        ".top{display:flex;align-items:center;justify-content:space-between;gap:12px;flex-wrap:wrap}"
        ".brand{font-size:13px;font-weight:600;letter-spacing:.02em;color:var(--sub)}"
        "h1{font-size:34px;line-height:1.15;font-weight:700;letter-spacing:-.02em;margin:10px 0 6px;overflow-wrap:anywhere}"
        ".path{font:12.5px/1.45 ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;color:var(--sub);overflow-wrap:anywhere}"
        ".path a{color:var(--accent)}"
        ".bar{display:flex;gap:10px;flex-wrap:wrap;margin:16px 0 18px}"
        ".pill{display:inline-flex;align-items:center;gap:7px;padding:9px 15px;border-radius:999px;font-size:15px;font-weight:600;"
        "color:var(--accent);background:var(--pill)}"
        ".pill svg{width:17px;height:17px}"
        ".list{overflow:hidden;border-radius:var(--radius);background:var(--card);border:1px solid var(--stroke)}"
        ".row{display:flex;align-items:center;gap:14px;padding:11px 14px 11px 16px;position:relative}"
        ".row+.row:before{content:\"\";position:absolute;top:0;left:66px;right:0;border-top:1px solid var(--sep)}"
        "a.main{display:flex;align-items:center;gap:14px;flex:1;min-width:0}"
        ".icon{width:36px;height:36px;flex:none;display:flex;align-items:center;justify-content:center}"
        ".icon svg{width:22px;height:22px}"
        ".text{min-width:0;flex:1}"
        ".name{font-weight:500;overflow-wrap:anywhere}"
        ".meta{font-size:13px;color:var(--sub);margin-top:1px;overflow-wrap:anywhere}"
        ".act{flex:none;width:34px;height:34px;border-radius:999px;display:flex;align-items:center;justify-content:center;color:var(--accent);background:var(--pill)}"
        ".act svg{width:18px;height:18px}"
        ".chev{flex:none;color:var(--sub);font-size:20px;opacity:.6}"
        ".off{opacity:.45}"
        ".empty{padding:22px 18px;color:var(--sub);text-align:center}"
        ".foot{margin-top:18px;font-size:12.5px;color:var(--sub);text-align:center}"
        "@media (hover:hover){a.main:hover .name{text-decoration:underline}.act:hover,.pill:hover{filter:brightness(1.1)}}"
        "label.pill{cursor:pointer}#wq-up{position:absolute;width:1px;height:1px;opacity:0}"
        ".upbox{margin:0 0 16px;padding:12px 16px;border-radius:var(--radius);background:var(--card);border:1px solid var(--stroke)}"
        ".upbox[hidden]{display:none}.upbox progress{width:100%;height:6px;margin-top:8px;accent-color:var(--accent)}"
        ".hint{font-size:13px;color:var(--sub);margin:-6px 0 14px}"
        "body.drag .list{outline:2px dashed var(--accent);outline-offset:4px}"];
    if (!prism) {
        // Classic design: iOS grouped list.
        [css appendString:
            @":root{--bg:#f2f2f7;--text:#000;--sub:rgba(60,60,67,.6);--card:#fff;--stroke:transparent;--sep:rgba(60,60,67,.18);"
            "--accent:#007aff;--pill:rgba(0,122,255,.1);--radius:12px}"
            "@media (prefers-color-scheme:dark){:root{--bg:#000;--text:#fff;--sub:rgba(235,235,245,.6);--card:#1c1c1e;"
            "--sep:rgba(84,84,88,.6);--accent:#0a84ff;--pill:rgba(10,132,255,.18)}}"
            ".icon{color:var(--accent)}.icon.file{color:var(--sub)}"];
        return css;
    }
    // WQ Prism: the app's backdrop (same palette, so Plain Background and the
    // picked Background Color apply), translucent cards and colored tiles.
    NSString *(^backdrop)(BOOL) = ^NSString *(BOOL dark) {
        WQPrismPalette *p = wq_prism_palette(dark);
        NSArray *spots = @[@"12% 12%", @"86% 6%", @"74% 78%", @"4% 96%"];
        NSMutableArray *layers = [NSMutableArray new];
        for (NSUInteger i = 0; i < p.glows.count && i < spots.count; i++)
            [layers addObject:[NSString stringWithFormat:@"radial-gradient(circle at %@, %@ 0, transparent 38vmax)", spots[i], WQWebCSSColor(p.glows[i])]];
        [layers addObject:[NSString stringWithFormat:@"linear-gradient(%@, %@)", WQWebCSSColor(p.baseTop), WQWebCSSColor(p.baseBottom)]];
        return [NSString stringWithFormat:@"%@;background-attachment:fixed", [layers componentsJoinedByString:@","]];
    };
    [css appendFormat:
        @":root{--text:#0b1020;--sub:rgba(20,28,52,.6);--card:rgba(255,255,255,.72);--stroke:rgba(255,255,255,.7);--sep:rgba(20,28,52,.1);"
        "--accent:#3f63f0;--pill:rgba(94,128,255,.14);--radius:22px}"
        "body{background:%@}"
        "@media (prefers-color-scheme:dark){:root{--text:#f4f6ff;--sub:rgba(226,232,255,.62);--card:rgba(28,30,40,.66);"
        "--stroke:rgba(255,255,255,.08);--sep:rgba(255,255,255,.08);--accent:#8aa2ff;--pill:rgba(94,128,255,.2)}body{background:%@}}"
        "%@"
        ".list{backdrop-filter:blur(22px) saturate(1.4);-webkit-backdrop-filter:blur(22px) saturate(1.4);box-shadow:0 10px 30px rgba(0,0,0,.12)}"
        ".icon{border-radius:10px;color:#fff;box-shadow:inset 0 0 0 .5px rgba(255,255,255,.25)}"
        ".row+.row:before{left:66px}"
        ".sky{background:linear-gradient(135deg,#8ad9ff,#3d7dff)}.pink{background:linear-gradient(135deg,#ff9ec7,#f0457f)}"
        ".violet{background:linear-gradient(135deg,#b59bff,#7a4dff)}.orange{background:linear-gradient(135deg,#ffbb73,#ff7a2e)}"
        ".amber{background:linear-gradient(135deg,#ffd970,#f2a400)}.mint{background:linear-gradient(135deg,#62ebc8,#12b39a)}"
        ".indigo{background:linear-gradient(135deg,#9ea3ff,#5658e8)}.gray{background:linear-gradient(135deg,#b7bfd0,#7b8498)}"
        "h1{font-size:36px}",
        backdrop(NO), backdrop(YES), [self themeAccentCSS]];
    return css;
}

// An imported theme's accent replaces the page's default blue.
- (NSString *)themeAccentCSS
{
    WQTheme *theme = wq_active_theme();
    UIColor *light = [theme appearanceDark:NO].accent, *dark = [theme appearanceDark:YES].accent;
    NSMutableString *css = [NSMutableString new];
    if (light) [css appendFormat:@":root{--accent:%@;--pill:%@}", WQWebCSSColor(light), WQWebCSSColor([light colorWithAlphaComponent:0.14])];
    if (dark) [css appendFormat:@"@media (prefers-color-scheme:dark){:root{--accent:%@;--pill:%@}}", WQWebCSSColor(dark), WQWebCSSColor([dark colorWithAlphaComponent:0.2])];
    return css;
}

- (NSString *)pageShellWithTitle:(NSString *)title body:(NSString *)body
{
    return [self pageShellWithTitle:title body:body upload:nil];
}

- (NSString *)pageShellWithTitle:(NSString *)title body:(NSString *)body upload:(nullable NSString *)uploadBase
{
    NSString *attributes = @"", *script = @"";
    if (uploadBase) {
        attributes = [NSString stringWithFormat:@" data-upload=\"%@\" data-uploading=\"%@\" data-done=\"%@\" data-failed=\"%@\" data-lost=\"%@\"",
                      WQWebHTMLEscape(uploadBase), WQWebHTMLEscape(WQLocalized(@"Uploading %@…")),
                      WQWebHTMLEscape(WQLocalized(@"Uploaded.")), WQWebHTMLEscape(WQLocalized(@"Upload failed: %@")),
                      WQWebHTMLEscape(WQLocalized(@"Upload failed: the connection was lost. Keep WQ Files open and on screen until the upload finishes."))];
        if (self.replaceExisting) attributes = [attributes stringByAppendingString:@" data-replace=\"1\""];
        script = @"<script src=\"/app.js\"></script>";
    }
    NSString *language = WQLanguageInUse();
    NSString *direction = [NSLocale characterDirectionForLanguage:language] == NSLocaleLanguageDirectionRightToLeft
        ? @"rtl" : @"ltr";
    return [NSString stringWithFormat:
        @"<!doctype html><html lang=\"%@\" dir=\"%@\"><head><meta charset=\"utf-8\">"
        "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\"><meta name=\"robots\" content=\"noindex\">"
        "<title>%@ · WQ Files</title><style>%@</style></head><body%@><div class=\"wrap\">"
        "<div class=\"top\"><div class=\"brand\">WQ FILES · %@</div></div>%@</div>%@</body></html>",
        WQWebHTMLEscape(language), direction, WQWebHTMLEscape(title), [self styleSheet], attributes,
        WQWebHTMLEscape(WQLocalized(self.allowEdits ? @"Editable" : (self.allowUploads ? @"Uploads on" : @"Read-only")).uppercaseString), body, script];
}

- (NSString *)pageFor:(NSString *)path components:(NSArray<NSString *> *)components
{
    NSString *error = nil;
    NSArray<WQWebItem *> *items = [self itemsIn:path components:components error:&error];
    BOOL prism = wq_prism_enabled();
    NSString *title = components.count ? components.lastObject : _title;
    if (components.count == 1 && _entries[components[0]].label) title = _entries[components[0]].label;
    NSMutableString *body = [NSMutableString new];
    [body appendFormat:@"<h1>%@</h1>", WQWebHTMLEscape(title)];
    // Breadcrumbs: the shared folder, then each component.
    NSMutableString *crumbs = [NSMutableString stringWithFormat:@"<a href=\"/browse/\">%@</a>", WQWebHTMLEscape(_root)];
    for (NSUInteger i = 0; i < components.count; i++) {
        NSString *href = [NSString stringWithFormat:@"/browse/%@/", WQWebEncodePath([components subarrayWithRange:NSMakeRange(0, i + 1)])];
        [crumbs appendFormat:@"/<a href=\"%@\">%@</a>", href, WQWebHTMLEscape(components[i])];
    }
    [body appendFormat:@"<div class=\"path\">%@</div><div class=\"bar\">", crumbs];
    if (components.count) {
        NSString *up = [NSString stringWithFormat:@"/browse/%@%@", WQWebEncodePath([components subarrayWithRange:NSMakeRange(0, components.count - 1)]),
                        components.count > 1 ? @"/" : @""];
        [body appendFormat:@"<a class=\"pill\" href=\"%@\">‹ %@</a>", up, WQWebHTMLEscape(WQLocalized(@"Up"))];
    }
    [body appendFormat:@"<a class=\"pill\" href=\"/zip/%@\">%@ %@</a>", WQWebEncodePath(components), kWQWebDownloadIcon,
                       WQWebHTMLEscape(WQLocalized(@"Download Folder as ZIP"))];
    // Uploads go into real folders, not into a container root (App Data…).
    NSString *uploadBase = nil;
    if (self.allowUploads && items && !(!components.count && _entries)) {
        uploadBase = [NSString stringWithFormat:@"/upload/%@%@", WQWebEncodePath(components), components.count ? @"/" : @""];
        [body appendFormat:@"<label class=\"pill\" for=\"wq-up\">%@ %@</label><input id=\"wq-up\" type=\"file\" multiple>",
                           kWQWebUploadIcon, WQWebHTMLEscape(WQLocalized(@"Upload Files…"))];
    }
    [body appendString:@"</div>"];
    if (uploadBase) {
        [body appendFormat:@"<div class=\"hint\">%@</div><div class=\"upbox\" id=\"wq-box\" hidden><div id=\"wq-label\"></div>"
                           "<progress id=\"wq-bar\" max=\"1\" value=\"0\"></progress></div>",
                           WQWebHTMLEscape(WQLocalized(@"Drop files here or use Upload Files. Nothing is overwritten."))];
    }
    [body appendString:@"<div class=\"list\">"];
    if (!items) {
        [body appendFormat:@"<div class=\"empty\">%@</div>", WQWebHTMLEscape(WQLocalized(@"WQ Files can't open this folder."))];
    } else if (!items.count) {
        [body appendFormat:@"<div class=\"empty\">%@</div>", WQWebHTMLEscape(WQLocalized(@"This folder is empty."))];
    }
    NSDateFormatter *dates = [NSDateFormatter new];
    dates.dateStyle = NSDateFormatterMediumStyle;
    dates.timeStyle = NSDateFormatterShortStyle;
    for (WQWebItem *item in items) {
        NSString *rel = WQWebEncodePath([components arrayByAddingObject:item.name]);
        NSString *shown = item.label ?: item.name;
        NSMutableArray *meta = [NSMutableArray new];
        if (item.label) [meta addObject:WQWebHTMLEscape(item.name)];
        if (!item.isDir && !item.isLink) [meta addObject:WQWebHTMLEscape(wq_size_text(item.size))];
        if (item.modified) [meta addObject:WQWebHTMLEscape([dates stringFromDate:item.modified])];
        if (item.isLink) [meta addObject:WQWebHTMLEscape(WQLocalized(@"Symbolic link"))];
        else if (!item.readable) [meta addObject:WQWebHTMLEscape(WQLocalized(@"No access"))];
        NSString *icon = item.isLink ? kWQWebLinkIcon : item.isDir ? kWQWebFolderIcon : kWQWebFileIcon;
        NSString *tone = prism ? (item.isLink ? @"gray" : WQWebTone(item)) : (item.isDir ? @"" : @"file");
        NSString *inner = [NSString stringWithFormat:@"<span class=\"icon %@\">%@</span><span class=\"text\"><div class=\"name\">%@</div>"
                           "<div class=\"meta\">%@</div></span>", tone, icon, WQWebHTMLEscape(shown), [meta componentsJoinedByString:@" · "]];
        if (item.isLink || !item.readable) {
            [body appendFormat:@"<div class=\"row off\"><span class=\"main\" style=\"display:flex;align-items:center;gap:14px;flex:1;min-width:0\">%@</span></div>", inner];
        } else if (item.isDir) {
            [body appendFormat:@"<div class=\"row\"><a class=\"main\" href=\"/browse/%@/\">%@</a>"
                               "<a class=\"act\" href=\"/zip/%@\" title=\"%@\" aria-label=\"%@\">%@</a><span class=\"chev\">›</span></div>",
                               rel, inner, rel, WQWebHTMLEscape(WQLocalized(@"Download Folder as ZIP")),
                               WQWebHTMLEscape(WQLocalized(@"Download Folder as ZIP")), kWQWebDownloadIcon];
        } else {
            [body appendFormat:@"<div class=\"row\"><a class=\"main\" href=\"/file/%@\" target=\"_blank\" rel=\"noopener\">%@</a>"
                               "<a class=\"act\" href=\"/file/%@?dl=1\" title=\"%@\" aria-label=\"%@\">%@</a><span class=\"chev\" style=\"visibility:hidden\">›</span></div>",
                               rel, inner, rel, WQWebHTMLEscape(WQLocalized(@"Download")), WQWebHTMLEscape(WQLocalized(@"Download")), kWQWebDownloadIcon];
        }
    }
    [body appendString:@"</div>"];
    [body appendFormat:@"<div class=\"foot\">%@</div>", WQWebHTMLEscape(items ? (self.allowUploads ? WQLocalizedFormat(@"%lu items", (unsigned long)items.count)
                                                                                           : WQLocalizedFormat(@"%lu items · read-only", (unsigned long)items.count))
                                                                         : (self.allowEdits ? WQLocalized(@"Editable") : WQLocalized(@"Read-only")))];
    return [self pageShellWithTitle:title body:body upload:uploadBase];
}

@end

#pragma mark - Sharing screen

@interface WQWebShareViewController : UITableViewController
@end

@implementation WQWebShareViewController {
    NSString *_root, *_folderTitle;
    NSArray<WQWebEntry *> *_entries;
    WQWebServer *_server;
    NSString *_problem;
    NSMutableArray<NSString *> *_requests;
    UIImage *_qr;
    BOOL _uploadable, _allowUploads, _allowEdits, _replaceExisting;
    // Going to the background during an upload: the time iOS gives to finish
    // it before sharing stops, and the check for when it has.
    UIBackgroundTaskIdentifier _finishTask;
    NSTimer *_finishTimer;
}

- (instancetype)initWithRoot:(NSString *)root title:(NSString *)title entries:(NSArray<WQWebEntry *> *)entries uploadable:(BOOL)uploadable
{
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        _uploadable = uploadable && !entries.count;   // container roots: only their containers' folders
        _allowEdits = [NSUserDefaults.standardUserDefaults boolForKey:@"WQShareAllowEdits"];
        _root = [root copy];
        _folderTitle = [title copy];
        _entries = [entries copy];
        _requests = [NSMutableArray new];
        _finishTask = UIBackgroundTaskInvalid;
        _replaceExisting = [NSUserDefaults.standardUserDefaults boolForKey:kWQSharingReplacePref];
        self.title = WQLocalizedNullable(@"Wi-Fi Sharing");
    }
    return self;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    if (wq_prism_enabled()) {
        wq_prism_install_background(self);
        self.tableView.backgroundColor = UIColor.clearColor;
    }
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:WQLocalizedNullable(@"Done")
        style:UIBarButtonItemStylePlain target:self action:@selector(close)];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(backgrounded)
                                               name:UIApplicationDidEnterBackgroundNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(returned)
                                               name:UIApplicationWillEnterForegroundNotification object:nil];
    [self startSharing];
}

- (void)dealloc
{
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [_finishTimer invalidate];
    if (_finishTask != UIBackgroundTaskInvalid) [UIApplication.sharedApplication endBackgroundTask:_finishTask];
    [_server stop];
    UIApplication.sharedApplication.idleTimerDisabled = NO;
}

- (void)close
{
    [self stopSharing];
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)viewDidDisappear:(BOOL)animated
{
    [super viewDidDisappear:animated];
    if (self.navigationController.isBeingDismissed || self.isBeingDismissed || !self.view.window) [self stopSharing];
}

- (void)backgrounded
{
    if (!_server.running || _finishTask != UIBackgroundTaskInvalid) return;
    // An upload under way gets the time iOS allows to finish (about 30 s)
    // instead of being cut off at once; sharing stops when it is done.
    if (_server.activeUploads > 0) {
        __weak typeof(self) weakSelf = self;
        _finishTask = [UIApplication.sharedApplication beginBackgroundTaskWithName:@"WQ Wi-Fi upload" expirationHandler:^{
            [weakSelf stopForBackground];
        }];
        if (_finishTask != UIBackgroundTaskInvalid) {
            wq_log(@"wifi sharing: WQ Files went to the background during an upload; letting it finish");
            _finishTimer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *timer) {
                typeof(self) me = weakSelf;
                if (!me) { [timer invalidate]; return; }
                if (me->_server.activeUploads == 0) [me stopForBackground];
            }];
            return;
        }
    }
    [self stopForBackground];
}

- (void)stopForBackground
{
    if (!_server.running) { [self endFinishTask]; return; }
    BOOL cut = _server.activeUploads > 0;
    if (cut) wq_log(@"wifi sharing: background time ran out with an upload still running");
    [self stopSharing];
    _problem = WQLocalized(cut ? @"Sharing stopped because WQ Files went to the background. An upload that was still running did not finish."
                               : @"Sharing stopped because WQ Files went to the background.");
    [self.tableView reloadData];
}

// Back before the upload finished: sharing simply goes on.
- (void)returned
{
    [self endFinishTask];
}

- (void)endFinishTask
{
    [_finishTimer invalidate];
    _finishTimer = nil;
    if (_finishTask == UIBackgroundTaskInvalid) return;
    UIBackgroundTaskIdentifier task = _finishTask;
    _finishTask = UIBackgroundTaskInvalid;
    [UIApplication.sharedApplication endBackgroundTask:task];
}

- (void)startSharing
{
    [_server stop];
    // A new server each time: a new password.
    _server = [[WQWebServer alloc] initWithRoot:_root title:_folderTitle rootEntries:_entries];
    _server.allowUploads = _allowUploads;
    _server.allowEdits = _allowEdits;
    __weak typeof(self) weakSelf = self;
    _server.requestHandler = ^(NSString *line) {
        typeof(self) me = weakSelf;
        if (!me) return;
        [me->_requests insertObject:line atIndex:0];
        if (me->_requests.count > 8) [me->_requests removeLastObject];
        [me.tableView reloadSections:[NSIndexSet indexSetWithIndex:3] withRowAnimation:UITableViewRowAnimationNone];
    };
    NSString *error = nil;
    _problem = [_server start:&error] ? nil : (error ?: WQLocalized(@"Sharing could not start."));
    if (_server.running) WQAutostartSaveSnapshot(_root, _folderTitle, _entries, _allowEdits, _uploadable);
    _qr = _server.running ? [self qrFor:_server.address] : nil;
    UIApplication.sharedApplication.idleTimerDisabled = _server.running;   // a sleeping iPhone stops serving
    [self.tableView reloadData];
}

- (void)stopSharing
{
    [self endFinishTask];
    [_server stop];
    _qr = nil;
    UIApplication.sharedApplication.idleTimerDisabled = NO;
    if (self.isViewLoaded) [self.tableView reloadData];
}

- (UIImage *)qrFor:(NSString *)text
{
    CIFilter *filter = [CIFilter filterWithName:@"CIQRCodeGenerator"];
    [filter setValue:[text dataUsingEncoding:NSUTF8StringEncoding] forKey:@"inputMessage"];
    [filter setValue:@"M" forKey:@"inputCorrectionLevel"];
    CIImage *image = [filter.outputImage imageByApplyingTransform:CGAffineTransformMakeScale(12, 12)];
    if (!image) return nil;
    CGImageRef cg = [[CIContext contextWithOptions:nil] createCGImage:image fromRect:image.extent];
    if (!cg) return nil;
    UIImage *result = [UIImage imageWithCGImage:cg scale:3 orientation:UIImageOrientationUp];
    CGImageRelease(cg);
    return result;
}

- (void)copyText:(NSString *)text
{
    if (!text.length) return;
    UIPasteboard.generalPasteboard.string = text;
    UINotificationFeedbackGenerator *haptic = [UINotificationFeedbackGenerator new];
    [haptic notificationOccurred:UINotificationFeedbackTypeSuccess];
}

#pragma mark Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 4; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    if (section == 0) return 1;
    if (section == 1) return _server.running ? 3 : 0;
    if (section == 2) return _server.running ? (_uploadable ? 5 : 4) : 1;
    return _server.running ? (NSInteger)MAX(_requests.count, 1) : 0;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section
{
    return section == 3 && _server.running ? WQLocalized(@"Requests") : nil;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
    if (section != 2) return nil;
    NSString *text = [NSString stringWithFormat:@"%@ %@",
        WQLocalized(@"Open the address in a browser on a computer or phone on the same Wi-Fi and sign in with the user and password. Files can be opened and downloaded. Sharing stops when you close this screen or leave WQ Files."),
        WQLocalized(wq_sharing_password() ? @"The password is the one set in Settings → Sharing Password."
                                          : @"The password changes each time; set a fixed one in Settings → Sharing Password.")];
    text = [text stringByAppendingFormat:@"\n\n%@", WQLocalized(@"The connection is not encrypted: others on the same network can read the password and the files. Share only on a network you trust.")];
    if (_uploadable) text = [text stringByAppendingFormat:@"\n\n%@", WQLocalized(@"Allow Uploads: the browser can add files to this folder and its subfolders. Nothing is overwritten or deleted: a file whose name is taken is saved as “name 2”.")];
    return text;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    UIListContentConfiguration *c;
    if (indexPath.section == 0) {
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        UIStackView *stack = [UIStackView new];
        stack.axis = UILayoutConstraintAxisVertical;
        stack.alignment = UIStackViewAlignmentCenter;
        stack.spacing = 10;
        stack.translatesAutoresizingMaskIntoConstraints = NO;
        UILabel *status = [UILabel new];
        status.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
        status.numberOfLines = 0;
        status.textAlignment = NSTextAlignmentCenter;
        BOOL on = _server.running;
        status.text = on ? WQLocalizedFormat(@"Sharing “%@” on Wi-Fi", _folderTitle) : (_problem ?: WQLocalized(@"Not sharing"));
        status.textColor = on ? UIColor.systemGreenColor : UIColor.secondaryLabelColor;
        [stack addArrangedSubview:status];
        if (on) {
            UILabel *address = [UILabel new];
            address.font = [UIFont monospacedSystemFontOfSize:22 weight:UIFontWeightSemibold];
            address.adjustsFontSizeToFitWidth = YES;
            address.minimumScaleFactor = 0.6;
            address.text = [_server.address stringByReplacingOccurrencesOfString:@"http://" withString:@""];
            [stack addArrangedSubview:address];
            if (_qr) {
                UIImageView *qr = [[UIImageView alloc] initWithImage:_qr];
                qr.layer.magnificationFilter = kCAFilterNearest;
                qr.backgroundColor = UIColor.whiteColor;
                qr.layer.cornerRadius = 12;
                qr.clipsToBounds = YES;
                qr.contentMode = UIViewContentModeScaleAspectFit;
                [qr.widthAnchor constraintEqualToConstant:180].active = YES;
                [qr.heightAnchor constraintEqualToConstant:180].active = YES;
                [stack addArrangedSubview:qr];
            }
        }
        [cell.contentView addSubview:stack];
        UILayoutGuide *m = cell.contentView.layoutMarginsGuide;
        [NSLayoutConstraint activateConstraints:@[
            [stack.leadingAnchor constraintEqualToAnchor:m.leadingAnchor],
            [stack.trailingAnchor constraintEqualToAnchor:m.trailingAnchor],
            [stack.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:18],
            [stack.bottomAnchor constraintEqualToAnchor:cell.contentView.bottomAnchor constant:-18],
        ]];
        return cell;
    }
    if (indexPath.section == 1) {
        c = [UIListContentConfiguration valueCellConfiguration];
        NSArray *titles = @[@"Address", @"User", @"Password"];
        NSArray *values = @[_server.address ?: @"", _server.user, _server.password];
        c.text = WQLocalized(titles[(NSUInteger)indexPath.row]);
        c.secondaryText = values[(NSUInteger)indexPath.row];
        c.secondaryTextProperties.font = [UIFont monospacedSystemFontOfSize:17 weight:indexPath.row == 2 ? UIFontWeightSemibold : UIFontWeightRegular];
        c.secondaryTextProperties.color = UIColor.labelColor;
        c.prefersSideBySideTextAndSecondaryText = YES;
        cell.contentConfiguration = c;
        cell.accessoryView = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"doc.on.doc"]];
        cell.accessoryView.tintColor = UIColor.tertiaryLabelColor;
        return cell;
    }
    if (indexPath.section == 2 && _server.running && _uploadable && indexPath.row == 1) {
        c = [UIListContentConfiguration cellConfiguration];
        c.text = WQLocalized(@"Allow Uploads");
        c.image = [UIImage systemImageNamed:@"square.and.arrow.up"];
        cell.contentConfiguration = c;
        UISwitch *toggle = [UISwitch new];
        toggle.on = _allowUploads;
        __weak typeof(self) weakSelf = self;
        [toggle addAction:[UIAction actionWithHandler:^(UIAction *action) {
            typeof(self) me = weakSelf;
            if (!me) return;
            me->_allowUploads = ((UISwitch *)action.sender).isOn;
            me->_server.allowUploads = me->_allowUploads;
        }] forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = toggle;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }
    if (indexPath.section == 2 && _server.running && indexPath.row == (_uploadable ? 2 : 1)) {
        c = [UIListContentConfiguration cellConfiguration];
        c.text = WQLocalized(@"Allow Edits");
        c.image = [UIImage systemImageNamed:@"square.and.pencil"];
        cell.contentConfiguration = c;
        UISwitch *toggle = [UISwitch new];
        toggle.on = _allowEdits;
        __weak typeof(self) weakSelf = self;
        [toggle addAction:[UIAction actionWithHandler:^(UIAction *action) {
            typeof(self) me = weakSelf;
            if (!me) return;
            me->_allowEdits = ((UISwitch *)action.sender).isOn;
            me->_server.allowEdits = me->_allowEdits;
            [NSUserDefaults.standardUserDefaults setBool:me->_allowEdits forKey:@"WQShareAllowEdits"];
            wq_wifi_autostart_apply_edits(me->_allowEdits);
            WQAutostartSaveSnapshot(me->_root, me->_folderTitle, me->_entries, me->_allowEdits, me->_uploadable);
        }] forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = toggle;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }
    if (indexPath.section == 2 && indexPath.row == (_uploadable ? 3 : 2)) {
        c = [UIListContentConfiguration cellConfiguration];
        c.text = WQLocalized(@"Start at Launch");
        c.image = [UIImage systemImageNamed:@"bolt"];
        cell.contentConfiguration = c;
        UISwitch *toggle = [UISwitch new];
        toggle.on = wq_wifi_autostart_enabled();
        [toggle addAction:[UIAction actionWithHandler:^(UIAction *action) {
            wq_wifi_autostart_set_enabled(((UISwitch *)action.sender).isOn);
        }] forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = toggle;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }
    if (indexPath.section == 2) {
        c = [UIListContentConfiguration cellConfiguration];
        BOOL stop = _server.running && indexPath.row == [self tableView:tableView numberOfRowsInSection:2] - 1;
        if (_server.running && indexPath.row == 0) {
            c.text = WQLocalized(@"Copy Address");
            c.image = [UIImage systemImageNamed:@"link"];
            c.textProperties.color = self.view.tintColor;
        } else {
            c.text = WQLocalized(stop ? @"Stop Sharing" : @"Start Sharing");
            c.image = [UIImage systemImageNamed:stop ? @"stop.circle" : @"wifi"];
            c.textProperties.color = stop ? UIColor.systemRedColor : self.view.tintColor;
        }
        c.imageProperties.tintColor = c.textProperties.color;
        cell.contentConfiguration = c;
        return cell;
    }
    c = [UIListContentConfiguration cellConfiguration];
    c.text = _requests.count ? _requests[(NSUInteger)indexPath.row] : WQLocalized(@"No requests yet.");
    c.textProperties.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
    c.textProperties.color = _requests.count ? UIColor.labelColor : UIColor.secondaryLabelColor;
    c.textProperties.numberOfLines = 2;
    cell.contentConfiguration = c;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 1) {
        NSArray *values = @[_server.address ?: @"", _server.user, _server.password];
        [self copyText:values[(NSUInteger)indexPath.row]];
    } else if (indexPath.section == 2) {
        if (_server.running && indexPath.row == 0) [self copyText:_server.address];
        else if (_server.running && indexPath.row == [self tableView:tableView numberOfRowsInSection:2] - 1) {
            [self stopSharing]; _problem = nil; [tableView reloadData];
        }
        else if (_server.running) return;   // the Allow Uploads switch row
        else [self startSharing];
    }
}

@end

void wq_present_wifi_sharing(UIViewController *host, NSString *root, NSString *title, NSArray<WQWebEntry *> *rootEntries, BOOL uploadable)
{
    WQWebShareViewController *share = [[WQWebShareViewController alloc] initWithRoot:root title:title entries:rootEntries uploadable:uploadable];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:share];
    [host presentViewController:nav animated:YES completion:nil];
}

#pragma mark Container names

// Mapping container path → "应用数据 · 微信". wq_container_label reads the
// identifier xattr (or asks MCM), which needs a token per container, so naming
// ~1600 containers takes seconds: it runs in the background and the result is
// cached on disk for the next launch.
static NSMutableDictionary<NSString *, NSString *> *gWQContainerNames;
static NSInteger gWQContainerNamesDirty;

static NSString *WQContainerNameCachePath(void)
{
    return [[NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject
             stringByAppendingPathComponent:@"wq-container-names.plist"] copy];
}

static void WQContainerNamesLoad(void)
{
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSDictionary *saved = [NSDictionary dictionaryWithContentsOfFile:WQContainerNameCachePath()];
        gWQContainerNames = [saved mutableCopy] ?: [NSMutableDictionary new];
        gWQContainerNamesDirty = 0;
    });
}

static NSString *_Nullable WQContainerName(NSString *path)
{
    WQContainerNamesLoad();
    @synchronized (gWQContainerNames) { return gWQContainerNames[path]; }
}

static void WQContainerNamesSave(BOOL force)
{
    if (!gWQContainerNames) return;
    NSDictionary *copy;
    @synchronized (gWQContainerNames) {
        if (!force && gWQContainerNamesDirty < 20) return;
        gWQContainerNamesDirty = 0;
        copy = [gWQContainerNames copy];
    }
    [copy writeToFile:WQContainerNameCachePath() atomically:YES];
}

static void WQContainerNameSet(NSString *path, NSString *name)
{
    WQContainerNamesLoad();
    @synchronized (gWQContainerNames) {
        gWQContainerNames[path] = name;
        gWQContainerNamesDirty++;
    }
}

static NSString *WQContainerPrefixForPath(NSString *path)
{
    for (NSString *root in @[@"/private/var/mobile/Containers/Data/Application",
                             @"/private/var/mobile/Containers/Data/PluginKitPlugin",
                             @"/private/var/mobile/Containers/Data/InternalDaemon",
                             @"/private/var/mobile/Containers/Shared/AppGroup",
                             @"/private/var/containers/Data/System",
                             @"/private/var/containers/Shared/SystemGroup"]) {
        if ([path hasPrefix:root]) return WQContainerPrefix(root);
    }
    return path.lastPathComponent;
}

// One pass per process. Skips containers that already have a name, so the
// second launch only looks at what is new.
static void WQNameContainersInBackground(NSArray<WQWebEntry *> *entries)
{
    static BOOL started;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ started = NO; });
    @synchronized ([WQWebServer class]) {
        if (started) return;
        started = YES;
    }
    NSArray<WQWebEntry *> *list = [entries copy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSUInteger named = 0, seen = 0;
        for (WQWebEntry *entry in list) {
            @autoreleasepool {
                seen++;
                if (WQContainerName(entry.path).length) continue;
                NSString *bundleID = wq_container_label(entry.path);
                if (bundleID.length) {
                    NSString *name = wq_display_name(bundleID) ?: bundleID;
                    WQContainerNameSet(entry.path, [NSString stringWithFormat:@"%@ · %@",
                                                    WQContainerPrefixForPath(entry.path), name]);
                    named++;
                    WQContainerNamesSave(NO);
                }
            }
            if (seen % 40 == 0) [NSThread sleepForTimeInterval:0.05];   // stay polite to MCM
        }
        WQContainerNamesSave(YES);
        wq_log(@"start at launch: named %lu containers (%lu checked)", (unsigned long)named, (unsigned long)seen);
    });
}

#pragma mark MCM listing

// containermanagerd can list containers by class without touching the
// filesystem: class 7 is the shared App Group containers. It answers over XPC,
// so this is a few milliseconds instead of an inode scan.
static NSArray<NSString *> *WQMCMContainerPaths(uint64_t cls)
{
    void *lib = dlopen("/usr/lib/system/libsystem_containermanager.dylib", RTLD_NOW | RTLD_LOCAL);
    if (!lib) return @[];
    void *(*create)(void) = dlsym(lib, "container_query_create");
    void (*setClass)(void *, uint64_t) = dlsym(lib, "container_query_set_class");
    void (*setFlags)(void *, uint64_t) = dlsym(lib, "container_query_operation_set_flags");
    bool (*iterate)(void *, bool (^)(void *)) = dlsym(lib, "container_query_iterate_results_sync");
    const char *(*getPath)(void *) = dlsym(lib, "container_object_get_path");
    void (*freeQuery)(void *) = dlsym(lib, "container_query_free");
    NSMutableArray<NSString *> *paths = [NSMutableArray new];
    if (create && setClass && setFlags && iterate && getPath && freeQuery) {
        void *query = create();
        if (query) {
            setClass(query, cls);
            setFlags(query, 0x100000000ULL);
            iterate(query, ^bool(void *object) {
                const char *path = object ? getPath(object) : NULL;
                if (path && path[0] == '/') [paths addObject:@(path)];
                return paths.count < 4096;
            });
            freeQuery(query);
        }
    }
    dlclose(lib);
    return paths;
}

static WQWebServer *gWQAutostartServer;
static void WQAutostartStart(void);

#pragma mark Root capabilities

// Every root is probed once per launch. A refusal is remembered for the rest of
// the run: on iOS 18, for example, /var/mobile/Library never opens, and asking
// again only burns queries and fills the log.
static NSDictionary<NSString *, NSNumber *> *WQRootCapabilities(void)
{
    static NSMutableDictionary *known;
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ known = [NSMutableDictionary new]; lock = [NSLock new]; });
    [lock lock];
    NSDictionary *snapshot = known.copy;
    [lock unlock];
    return snapshot;
}

static BOOL WQRootReachable(NSString *path)
{
    static NSMutableDictionary *known;
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ known = [NSMutableDictionary new]; lock = [NSLock new]; });
    [lock lock];
    NSNumber *cached = known[path];
    [lock unlock];
    if (cached) return cached.boolValue;
    NSDate *begin = NSDate.date;
    BOOL ok = wq_grant(path);
    if (!ok) ok = wq_grant(path.stringByDeletingLastPathComponent);
    NSTimeInterval spent = -begin.timeIntervalSinceNow;
    [lock lock];
    known[path] = @(ok);
    [lock unlock];
    wq_log(@"roots: %@ %@ (%.2fs)", path, ok ? @"reachable" : @"refused", spent);
    return ok;
}

static BOOL WQForceReadOnly(void)
{
    NSNumber *stored = [NSUserDefaults.standardUserDefaults objectForKey:@"WQForceReadOnly"];
    return stored == nil ? YES : stored.boolValue;   // default: read-only
}

static NSString *WQMediaRoot(void) { return @"/private/var/mobile/Media"; }
static NSString *WQLibraryRoot(void) { return @"/private/var/mobile/Library"; }

#pragma mark App Group scan

// MCM only returns the groups the process itself is entitled to (two on a
// LiveContainer install), so the full set has to be scanned once. The result is
// cached; later launches read the list without scanning.
static NSString *WQAppGroupCachePath(void)
{
    return [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject
            stringByAppendingPathComponent:@"wq-appgroup-paths.plist"];
}

static NSArray<NSString *> *WQAppGroupCachedPaths(void)
{
    NSArray *saved = [NSArray arrayWithContentsOfFile:WQAppGroupCachePath()];
    return [saved isKindOfClass:NSArray.class] ? saved : @[];
}

static void WQScanAppGroupsInBackground(void)
{
    static BOOL started;
    @synchronized ([WQWebServer class]) {
        if (started) return;
        started = YES;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        wq_log(@"app groups: scan started");
        NSDate *begin = NSDate.date;
        NSArray<NSString *> *paths = wq_enumerate(@"/private/var/mobile/Containers/Shared/AppGroup", 0, nil, nil);
        NSTimeInterval spent = -begin.timeIntervalSinceNow;
        if (paths.count) {
            [paths writeToFile:WQAppGroupCachePath() atomically:YES];
        }
        wq_log(@"app groups: %lu found in %.1fs", (unsigned long)paths.count, spent);
        if (!paths.count) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!gWQAutostartServer.running) return;
            [gWQAutostartServer stop];
            gWQAutostartServer = nil;
            WQAutostartStart();   // rebuilds entries, now with the cached groups
        });
    });
}

#pragma mark Refresh cache

// Our own copy of the container lists, refreshed at launch. Merged on top of
// the app's scan cache so a newly installed app shows up without the user
// opening the App Data page. A scan needs a cache to be incremental: with no
// scan cache at all we leave it to the app (that path can ask before scanning).
static NSString *WQRefreshCachePath(void)
{
    return [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject
            stringByAppendingPathComponent:@"wq-refresh-paths.plist"];
}

static NSDictionary<NSString *, NSArray<NSString *> *> *WQRefreshCachedRoots(void)
{
    NSDictionary *saved = [NSDictionary dictionaryWithContentsOfFile:WQRefreshCachePath()];
    return [saved[@"roots"] isKindOfClass:NSDictionary.class] ? saved[@"roots"] : @{};
}

static NSTimeInterval WQRefreshCachedAt(void)
{
    NSDictionary *saved = [NSDictionary dictionaryWithContentsOfFile:WQRefreshCachePath()];
    return [saved[@"at"] doubleValue];
}

static void WQRefreshContainersInBackground(void)
{
    if (![NSDictionary dictionaryWithContentsOfFile:
          [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject
           stringByAppendingPathComponent:@"wq-container-scan.plist"]]) return;   // no base cache: let the app scan
    static BOOL started;
    @synchronized ([WQWebServer class]) {
        if (started) return;
        started = YES;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSArray *roots = @[@"/private/var/mobile/Containers/Data/Application",
                           @"/private/var/mobile/Containers/Data/PluginKitPlugin",
                           @"/private/var/mobile/Containers/Data/InternalDaemon"];
        NSMutableDictionary *found = [NSMutableDictionary new];
        NSDate *begin = NSDate.date;
        for (NSString *root in roots) {
            @autoreleasepool {
                NSArray<NSString *> *paths = wq_enumerate(root, 0, nil, nil);
                if (paths.count) found[root] = paths;
            }
            if (NSThread.isMainThread) break;
        }
        NSTimeInterval spent = -begin.timeIntervalSinceNow;
        if (!found.count) {
            wq_log(@"refresh: nothing returned after %.1fs; keeping the cached list", spent);
            return;
        }
        NSDictionary *payload = @{@"at": @(NSDate.date.timeIntervalSince1970), @"roots": found};
        [payload writeToFile:WQRefreshCachePath() atomically:YES];
        wq_log(@"refresh: %lu roots in %.1fs", (unsigned long)found.count, spent);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!gWQAutostartServer.running) return;
            [gWQAutostartServer stop];
            gWQAutostartServer = nil;
            WQAutostartStart();
        });
    });
}

#pragma mark All containers

// The scan cache the app writes after an App Data scan already holds every
// container worse_query can reach (Application, PluginKitPlugin,
// InternalDaemon; on iOS 27 also System data and System groups). Reading it is
// instant, so "start at launch" can serve all of them without scanning.
static NSString *WQContainerPrefix(NSString *root)
{
    static NSDictionary<NSString *, NSString *> *prefixes;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        prefixes = @{
            @"/private/var/mobile/Containers/Data/Application": @"应用数据",
            @"/private/var/mobile/Containers/Data/PluginKitPlugin": @"扩展",
            @"/private/var/mobile/Containers/Data/InternalDaemon": @"守护",
            @"/private/var/mobile/Containers/Shared/AppGroup": @"应用组",
            @"/private/var/containers/Data/System": @"系统数据",
            @"/private/var/containers/Shared/SystemGroup": @"系统组",
        };
    });
    return prefixes[root] ?: root.lastPathComponent;
}

// Existence test for cache-sourced rows. access(2) needs no sandbox token
// (unlike wq_stat). A refusal means "we may not look", not "gone", so only a
// definite ENOENT/ENOTDIR drops a row; EACCES and friends keep it.
static BOOL WQContainerPathIsDead(NSString *path)
{
    if (access(path.fileSystemRepresentation, F_OK) == 0) return NO;
    return errno == ENOENT || errno == ENOTDIR;
}

static NSArray<WQWebEntry *> *WQAllContainerEntries(NSString **summary)
{
    NSMutableArray<WQWebEntry *> *entries = [NSMutableArray new];
    NSMutableSet<NSString *> *known = [NSMutableSet set];
    NSMutableSet<NSString *> *listed = [NSMutableSet set];
    NSUInteger pruned = 0;

    // Direct listing comes first: when a container parent opens, readdir is
    // the authority for that root and the caches are skipped for it below.
    // The old order (cache first, folders only for what is missing) kept
    // containers deleted since the last scan alive in /api/containers as 404
    // paths — 209 of 2053 on 0.9.71-wqweb.42.
    NSArray *parents = @[@[@"/private/var/mobile/Containers/Data/Application", @"应用数据"],
                         @[@"/private/var/mobile/Containers/Data/PluginKitPlugin", @"扩展"],
                         @[@"/private/var/mobile/Containers/Data/InternalDaemon", @"守护"],
                         @[@"/private/var/mobile/Containers/Shared/AppGroup", @"应用组"]];
    for (NSArray *pair in parents) {
        NSString *parent = pair[0];
        if (!WQRootReachable(parent)) continue;
        NSArray<NSString *> *names = wq_list(parent, NULL);
        if (!names) continue;   // opened but not listable: keep the caches for it
        [listed addObject:parent];
        for (NSString *name in names) {
            if (name.length != 36 && ![name containsString:@"."]) continue;
            NSString *path = [parent stringByAppendingPathComponent:name];
            if ([known containsObject:path]) continue;
            [known addObject:path];
            WQWebEntry *entry = [WQWebEntry new];
            entry.path = path;
            entry.label = [NSString stringWithFormat:@"%@ · %@", pair[1], name];
            [entries addObject:entry];
        }
    }

    // The app's scan cache: only for roots readdir could not answer (the
    // System data / System group classes on iOS 27), and never for a row
    // whose folder is gone.
    NSString *cache = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject
                       stringByAppendingPathComponent:@"wq-container-scan.plist"];
    NSDictionary *plist = [NSDictionary dictionaryWithContentsOfFile:cache];
    NSDictionary<NSString *, NSDictionary *> *roots = plist[@"roots"];
    for (NSString *root in roots) {
        if ([listed containsObject:root]) continue;
        NSString *prefix = WQContainerPrefix(root);
        for (NSString *path in roots[root]) {
            if (!path.length) continue;
            if (WQContainerPathIsDead(path)) { pruned++; continue; }
            if ([known containsObject:path]) continue;
            [known addObject:path];
            WQWebEntry *entry = [WQWebEntry new];
            entry.path = path;
            entry.label = [NSString stringWithFormat:@"%@ · %@", prefix, path.lastPathComponent];
            [entries addObject:entry];
        }
    }
    // Our own refresh (new apps installed since the app last scanned): same
    // rule, a listed root already carries the truth.
    NSDictionary<NSString *, NSArray<NSString *> *> *refreshed = WQRefreshCachedRoots();
    for (NSString *root in refreshed) {
        if ([listed containsObject:root]) continue;
        for (NSString *path in refreshed[root]) {
            if (!path.length) continue;
            if (WQContainerPathIsDead(path)) { pruned++; continue; }
            if ([known containsObject:path]) continue;
            [known addObject:path];
            WQWebEntry *entry = [WQWebEntry new];
            entry.path = path;
            entry.label = [NSString stringWithFormat:@"%@ · %@", WQContainerPrefix(root), path.lastPathComponent];
            [entries addObject:entry];
        }
    }

    // The user-facing roots hotd0g can reach but MCM never lists. Each is
    // probed once; a refusal is not retried until the next launch.
    for (NSArray<NSString *> *pair in @[@[WQMediaRoot(), @"媒体"], @[WQLibraryRoot(), @"系统库"]]) {
        NSString *path = pair[0];
        if (!WQRootReachable(path)) continue;
        if ([known containsObject:path]) continue;
        [known addObject:path];
        WQWebEntry *entry = [WQWebEntry new];
        entry.path = path;
        entry.label = [NSString stringWithFormat:@"%@ · %@", pair[1], path.lastPathComponent];
        [entries addObject:entry];
    }
    // App Groups: readdir already answered when that root was listable;
    // otherwise the cached scan first (complete), then MCM.
    if (![listed containsObject:@"/private/var/mobile/Containers/Shared/AppGroup"]) {
        NSMutableArray<NSString *> *groupPaths = [NSMutableArray arrayWithArray:WQAppGroupCachedPaths()];
        [groupPaths addObjectsFromArray:WQMCMContainerPaths(7)];
        for (NSString *path in groupPaths) {
            if (!path.length) continue;
            if (WQContainerPathIsDead(path)) { pruned++; continue; }
            if ([known containsObject:path]) continue;
            [known addObject:path];
            WQWebEntry *entry = [WQWebEntry new];
            entry.path = path;
            entry.label = [NSString stringWithFormat:@"%@ · %@", WQContainerPrefixForPath(path), path.lastPathComponent];
            [entries addObject:entry];
        }
    }
    [entries sortUsingComparator:^NSComparisonResult(WQWebEntry *a, WQWebEntry *b) {
        return [a.label localizedStandardCompare:b.label];
    }];
    if (pruned) wq_log(@"containers: skipped %lu stale path(s)", (unsigned long)pruned);
    if (summary) {
        *summary = [NSString stringWithFormat:@"%lu containers (%lu stale skipped, %@)",
                    (unsigned long)entries.count, (unsigned long)pruned,
                    plist[@"fullAt"] ? @"scan cache" : @"no scan cache"];
    }
    return entries;
}

#pragma mark Server sheet

static UIImage *WQStatusQRCode(NSString *text, CGFloat size)
{
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
    CIFilter *filter = [CIFilter filterWithName:@"CIQRCodeGenerator"];
    if (!filter || !data) return nil;
    [filter setValue:data forKey:@"inputMessage"];
    [filter setValue:@"M" forKey:@"inputCorrectionLevel"];
    CIImage *output = filter.outputImage;
    if (!output) return nil;
    CGFloat scale = size / output.extent.size.width;
    CIImage *scaled = [output imageByApplyingTransform:CGAffineTransformMakeScale(scale, scale)];
    static CIContext *context;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ context = [CIContext contextWithOptions:nil]; });
    CGImageRef cg = [context createCGImage:scaled fromRect:scaled.extent];
    UIImage *image = cg ? [UIImage imageWithCGImage:cg] : nil;
    if (cg) CGImageRelease(cg);
    return image;
}

BOOL wq_wifi_autostart_running(void) { return gWQAutostartServer.running; }
NSString *_Nullable wq_wifi_autostart_password(void) { return gWQAutostartServer.password; }
NSUInteger wq_wifi_autostart_entry_count(void) { return gWQAutostartServer.entryCount; }
NSUInteger wq_wifi_autostart_request_count(void) { return atomic_load(&gWQRequestCount); }
NSTimeInterval wq_wifi_autostart_uptime(void)
{
    return gWQAutostartStartedAt ? -gWQAutostartStartedAt.timeIntervalSinceNow : 0;
}

@interface WQServerSheetController : UIViewController
@end

@implementation WQServerSheetController
{
    UILabel *_uptimeLabel;
    NSTimer *_ticker;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    UIScrollView *scroll = [UIScrollView new];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:scroll];
    [NSLayoutConstraint activateConstraints:@[
        [scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [scroll.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];
    UIStackView *stack = [UIStackView new];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 10;
    stack.alignment = UIStackViewAlignmentFill;
    [scroll addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor constant:20],
        [stack.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor constant:-20],
        [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:22],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-22],
        [stack.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor constant:-40],
    ]];

    UILabel *title = [UILabel new];
    title.text = WQLocalized(@"Wi-Fi service");
    title.font = [UIFont preferredFontForTextStyle:UIFontTextStyleTitle2];
    [stack addArrangedSubview:title];

    BOOL running = wq_wifi_autostart_running();
    NSString *address = wq_wifi_autostart_address() ?: @"";
    NSString *url = address.length ? [@"http://" stringByAppendingString:address] : @"";
    if (running) {
        UIImage *qr = WQStatusQRCode(url, 160);
        if (qr) {
            UIImageView *qrView = [[UIImageView alloc] initWithImage:qr];
            qrView.translatesAutoresizingMaskIntoConstraints = NO;
            qrView.contentMode = UIViewContentModeScaleAspectFit;
            qrView.backgroundColor = UIColor.whiteColor;
            qrView.layer.cornerRadius = 10;
            [NSLayoutConstraint activateConstraints:@[
                [qrView.widthAnchor constraintEqualToConstant:160],
                [qrView.heightAnchor constraintEqualToConstant:160],
            ]];
            [stack addArrangedSubview:qrView];
        }
    }

    UILabel *addressLabel = [UILabel new];
    addressLabel.text = running ? address : WQLocalized(@"Not running");
    addressLabel.font = [UIFont monospacedSystemFontOfSize:17 weight:UIFontWeightSemibold];
    addressLabel.numberOfLines = 1;
    addressLabel.adjustsFontSizeToFitWidth = YES;
    addressLabel.minimumScaleFactor = 0.7;
    [stack addArrangedSubview:addressLabel];

    UILabel *credentials = [UILabel new];
    credentials.text = running
        ? [NSString stringWithFormat:@"wq · %@", wq_wifi_autostart_password() ?: @""]
        : @"";
    credentials.font = [UIFont monospacedSystemFontOfSize:14 weight:UIFontWeightRegular];
    credentials.textColor = UIColor.secondaryLabelColor;
    [stack addArrangedSubview:credentials];

    _uptimeLabel = [UILabel new];
    _uptimeLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    _uptimeLabel.textColor = UIColor.secondaryLabelColor;
    _uptimeLabel.numberOfLines = 0;
    [stack addArrangedSubview:_uptimeLabel];

    UILabel *containers = [UILabel new];
    containers.text = [NSString stringWithFormat:WQLocalized(@"%lu containers"), (unsigned long)wq_wifi_autostart_entry_count()];
    containers.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    containers.textColor = UIColor.secondaryLabelColor;
    [stack addArrangedSubview:containers];

    UISwitch *writes = [UISwitch new];
    writes.on = !WQForceReadOnly() && [NSUserDefaults.standardUserDefaults boolForKey:@"WQShareAllowEdits"];
    [writes addAction:[UIAction actionWithHandler:^(UIAction *action) {
        BOOL on = ((UISwitch *)action.sender).isOn;
        [NSUserDefaults.standardUserDefaults setBool:on forKey:@"WQShareAllowEdits"];
        [NSUserDefaults.standardUserDefaults setBool:!on forKey:@"WQForceReadOnly"];
        gWQAutostartServer.allowEdits = on;
        WQPostServerStateChanged();
    }] forControlEvents:UIControlEventValueChanged];
    UILabel *writeLabel = [UILabel new];
    writeLabel.text = WQLocalized(@"Allow writes (locking caches needs this)");
    writeLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    writeLabel.numberOfLines = 0;
    UIStackView *writeRow = [[UIStackView alloc] initWithArrangedSubviews:@[writeLabel, writes]];
    writeRow.axis = UILayoutConstraintAxisHorizontal;
    writeRow.alignment = UIStackViewAlignmentCenter;
    writeRow.spacing = 8;
    [stack addArrangedSubview:writeRow];

    UIButton *copy = [UIButton buttonWithType:UIButtonTypeSystem];
    [copy setTitle:WQLocalized(@"Copy address and password") forState:UIControlStateNormal];
    [copy addAction:[UIAction actionWithHandler:^(UIAction *action) {
        (void)action;
        UIPasteboard.generalPasteboard.string = [NSString stringWithFormat:@"%@ wq %@", url, wq_wifi_autostart_password() ?: @""];
        UINotificationFeedbackGenerator *feedback = [UINotificationFeedbackGenerator new];
        [feedback notificationOccurred:UINotificationFeedbackTypeSuccess];
    }] forControlEvents:UIControlEventTouchUpInside];
    [stack addArrangedSubview:copy];

    UIButton *toggle = [UIButton buttonWithType:UIButtonTypeSystem];
    [toggle setTitle:running ? WQLocalized(@"Stop service") : WQLocalized(@"Start service")
            forState:UIControlStateNormal];
    toggle.tintColor = running ? UIColor.systemRedColor : UIColor.systemGreenColor;
    [toggle addAction:[UIAction actionWithHandler:^(UIAction *action) {
        (void)action;
        wq_wifi_autostart_set_enabled(!wq_wifi_autostart_running());
        [self dismissViewControllerAnimated:YES completion:nil];
    }] forControlEvents:UIControlEventTouchUpInside];
    [stack addArrangedSubview:toggle];

    [self updateUptime];
    _ticker = [NSTimer scheduledTimerWithTimeInterval:1 repeats:YES block:^(NSTimer *timer) { [self updateUptime]; }];
}

- (void)updateUptime
{
    if (!wq_wifi_autostart_running()) {
        _uptimeLabel.text = WQLocalized(@"Service is not running.");
        return;
    }
    NSTimeInterval seconds = wq_wifi_autostart_uptime();
    NSUInteger minutes = (NSUInteger)(seconds / 60);
    NSString *span = minutes >= 60
        ? [NSString stringWithFormat:@"%lu:%02lu", (unsigned long)(minutes / 60), (unsigned long)(minutes % 60)]
        : [NSString stringWithFormat:@"%lu min", (unsigned long)minutes];
    _uptimeLabel.text = [NSString stringWithFormat:WQLocalized(@"Running for %@ · %lu requests"),
                         span, (unsigned long)wq_wifi_autostart_request_count()];
}

- (void)viewDidDisappear:(BOOL)animated
{
    [super viewDidDisappear:animated];
    [_ticker invalidate];
    _ticker = nil;
}
@end

void wq_present_server_sheet(UIViewController *host)
{
    WQServerSheetController *sheet = [WQServerSheetController new];
    sheet.modalPresentationStyle = UIModalPresentationPageSheet;
    if (@available(iOS 15.0, *)) {
        UISheetPresentationController *presentation = sheet.sheetPresentationController;
        presentation.detents = @[[UISheetPresentationControllerDetent mediumDetent], [UISheetPresentationControllerDetent largeDetent]];
        presentation.prefersGrabberVisible = YES;
    }
    [host presentViewController:sheet animated:YES completion:nil];
}

#pragma mark Server log

// Written into the app's own container so a terminal can read it back even
// when the server itself is down.
static void WQServerLog(NSString *format, ...)
{
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    va_list args;
    va_start(args, format);
    NSString *line = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSString *path = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject
                      stringByAppendingPathComponent:@"wq-server.log"];
    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.dateFormat = @"HH:mm:ss";
    NSString *entry = [NSString stringWithFormat:@"%@ %@\n", [formatter stringFromDate:NSDate.date], line];
    [lock lock];
    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!handle) {
        [entry writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    } else {
        [handle seekToEndOfFile];
        [handle writeData:[entry dataUsingEncoding:NSUTF8StringEncoding]];
        [handle closeFile];
    }
    [lock unlock];
}

#pragma mark Background task

// The silent audio keeps the app alive in the background; the finite
// background task buys the first ~30 seconds and is re-armed when it expires,
// the same way Minis holds its agent loop.
static UIBackgroundTaskIdentifier gWQKeepAliveTask = 0;   // UIBackgroundTaskInvalid

static void WQRenewBackgroundTask(void);

static void WQEndBackgroundTask(void)
{
    if (gWQKeepAliveTask == UIBackgroundTaskInvalid) return;
    [UIApplication.sharedApplication endBackgroundTask:gWQKeepAliveTask];
    gWQKeepAliveTask = UIBackgroundTaskInvalid;
}

static void WQRenewBackgroundTask(void)
{
    WQEndBackgroundTask();
    gWQKeepAliveTask = [UIApplication.sharedApplication beginBackgroundTaskWithName:@"WQ Files server" expirationHandler:^{
        WQEndBackgroundTask();
        if (gWQAutostartServer.running) WQRenewBackgroundTask();
    }];
}

#pragma mark Location keep-alive

// Called through the Objective-C runtime so the binary has no CoreLocation load
// command: linking against an iOS 26 SDK would add _LocationEssentials, which
// iOS 18 does not ship.
@protocol WQLocationManagerLike <NSObject>
- (void)startUpdatingLocation;
- (void)stopUpdatingLocation;
- (void)requestAlwaysAuthorization;
@end
@protocol WQBackgroundActivityLike <NSObject>
+ (id)backgroundActivitySession;
- (void)invalidate;
@end

@interface WQKeepAliveLocation : NSObject
@end
static WQKeepAliveLocation *gWQLocationDelegate;
static id gWQLocationManager;
static id gWQBackgroundActivity;

@implementation WQKeepAliveLocation
- (void)locationManagerDidChangeAuthorization:(id)manager
{
    NSInteger status = [[manager valueForKey:@"authorizationStatus"] integerValue];
    WQServerLog(@"location: authorization %ld", (long)status);
    if (status == 3 || status == 4)   // authorizedAlways / authorizedWhenInUse
        [(id<WQLocationManagerLike>)manager startUpdatingLocation];
}
- (void)locationManager:(id)manager didUpdateLocations:(id)locations { (void)manager; (void)locations; }
- (void)locationManager:(id)manager didFailWithError:(id)error
{
    (void)manager;
    WQServerLog(@"location: failed %@", [error localizedDescription]);
}
@end

static void WQStartLocationKeepAlive(void)
{
    if (gWQLocationManager) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (!dlopen("/System/Library/Frameworks/CoreLocation.framework/CoreLocation", RTLD_NOW | RTLD_LOCAL))
            WQServerLog(@"location: dlopen failed %s", dlerror());
    });
    Class managerClass = NSClassFromString(@"CLLocationManager");
    if (!managerClass) { WQServerLog(@"location: CLLocationManager unavailable"); return; }
    gWQLocationDelegate = [WQKeepAliveLocation new];
    gWQLocationManager = [[managerClass alloc] init];
    [(id)gWQLocationManager setValue:gWQLocationDelegate forKey:@"delegate"];
    [(id)gWQLocationManager setValue:@(3000.0) forKey:@"desiredAccuracy"];
    [(id)gWQLocationManager setValue:@NO forKey:@"pausesLocationUpdatesAutomatically"];
    [(id)gWQLocationManager setValue:@NO forKey:@"showsBackgroundLocationIndicator"];
    @try {
        [(id)gWQLocationManager setValue:@YES forKey:@"allowsBackgroundLocationUpdates"];
    } @catch (NSException *exception) {
        WQServerLog(@"location: background updates refused %@", exception.reason);
    }
    Class activityClass = NSClassFromString(@"CLBackgroundActivitySession");
    if (activityClass)
        gWQBackgroundActivity = [(id<WQBackgroundActivityLike>)activityClass backgroundActivitySession];
    NSInteger status = [[(id)gWQLocationManager valueForKey:@"authorizationStatus"] integerValue];
    WQServerLog(@"location: start, authorization %ld", (long)status);
    if (status == 0)
        [(id<WQLocationManagerLike>)gWQLocationManager requestAlwaysAuthorization];
    else if (status == 3 || status == 4)
        [(id<WQLocationManagerLike>)gWQLocationManager startUpdatingLocation];
}

static void WQStopLocationKeepAlive(void)
{
    if (!gWQLocationManager) return;
    [(id<WQLocationManagerLike>)gWQLocationManager stopUpdatingLocation];
    [(id)gWQLocationManager setValue:nil forKey:@"delegate"];
    gWQLocationManager = nil;
    gWQLocationDelegate = nil;
    if (gWQBackgroundActivity) {
        [(id<WQBackgroundActivityLike>)gWQBackgroundActivity invalidate];
        gWQBackgroundActivity = nil;
    }
    WQServerLog(@"location: stopped");
}

#pragma mark Heartbeat

static AVAudioEngine *gWQAudioEngine;
static dispatch_source_t gWQHeartbeat;
static void WQStartHeartbeat(void)
{
    if (gWQHeartbeat) return;
    gWQHeartbeat = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(gWQHeartbeat, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), 5 * NSEC_PER_SEC, 1 * NSEC_PER_SEC);
    dispatch_source_set_event_handler(gWQHeartbeat, ^{
        WQServerLog(@"tick server=%d audio=%d app=%ld",
                    gWQAutostartServer.running ? 1 : 0,
                    gWQAudioEngine ? 1 : 0,
                    (long)UIApplication.sharedApplication.applicationState);
    });
    dispatch_resume(gWQHeartbeat);
}

#pragma mark Silent audio

// Minis' silent track: AVAudioEngine + a one-second zero buffer, output volume
// 0.001, looping. Plays for as long as the server runs.
static AVAudioEngine *gWQAudioEngine;
static AVAudioPlayerNode *gWQAudioPlayer;

static void WQStartSilentAudio(void)
{
    if (gWQAudioEngine) return;
    AVAudioSession *session = AVAudioSession.sharedInstance;
    NSError *error = nil;
    [session setCategory:AVAudioSessionCategoryPlayback
             withOptions:AVAudioSessionCategoryOptionMixWithOthers error:&error];
    [session setActive:YES error:&error];
    AVAudioFormat *format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100 channels:1];
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:44100];
    if (!buffer) { WQServerLog(@"audio: no buffer"); return; }
    buffer.frameLength = 44100;
    AVAudioEngine *engine = [AVAudioEngine new];
    AVAudioPlayerNode *player = [AVAudioPlayerNode new];
    [engine attachNode:player];
    [engine connect:player to:engine.mainMixerNode format:format];
    engine.mainMixerNode.outputVolume = 0.001;
    if (![engine startAndReturnError:&error]) {
        WQServerLog(@"audio: engine failed %@", error.localizedDescription);
        return;
    }
    [player scheduleBuffer:buffer atTime:nil options:AVAudioPlayerNodeBufferLoops completionHandler:nil];
    [player play];
    gWQAudioEngine = engine;
    gWQAudioPlayer = player;
    WQServerLog(@"audio: engine running");
}

static void WQStopSilentAudio(void)
{
    if (!gWQAudioEngine) return;
    [gWQAudioPlayer stop];
    [gWQAudioEngine stop];
    gWQAudioEngine = nil;
    gWQAudioPlayer = nil;
    WQServerLog(@"audio: stopped");
}

#pragma mark Cache watcher

// The app rewrites wq-container-scan.plist when its App Data page rescans, and
// we rewrite wq-appgroup-paths.plist after a group scan. Watch both: when either
// changes, rebuild the entries and restart the autostart server (a few ms).
static NSDate *WQCacheStamp(void)
{
    NSDate *newest = nil;
    NSArray *paths = @[[NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject
                        stringByAppendingPathComponent:@"wq-container-scan.plist"],
                       WQAppGroupCachePath()];
    for (NSString *path in paths) {
        struct stat st;
        if (lstat(path.fileSystemRepresentation, &st) != 0) continue;
        NSDate *date = [NSDate dateWithTimeIntervalSince1970:st.st_mtimespec.tv_sec];
        if (!newest || [date compare:newest] == NSOrderedDescending) newest = date;
    }
    return newest;
}

static void WQInstallCacheWatcher(void)
{
    static dispatch_source_t timer;
    if (timer) return;
    __block NSDate *stamp = WQCacheStamp();
    __block NSUInteger generation = 0;
    timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC),
                              3 * NSEC_PER_SEC, 1 * NSEC_PER_SEC);
    dispatch_source_set_event_handler(timer, ^{
        if (!gWQAutostartServer.running) return;
        NSDate *now = WQCacheStamp();
        if (!now || (stamp && [now compare:stamp] != NSOrderedDescending)) return;
        stamp = now;
        NSUInteger mine = ++generation;
        // A scan writes several times; reload once it has been quiet for a bit.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            if (mine != generation || !gWQAutostartServer.running) return;
            wq_log(@"containers: cache changed, reloading");
            [gWQAutostartServer stop];
            gWQAutostartServer = nil;
            WQAutostartStart();
        });
    });
    dispatch_resume(timer);
}

#pragma mark Start at Launch

// The folder that was shared last (with the container list the screen had) is
// remembered here, so launch needs no scan: a full inode scan can take an hour.
static NSString *const kWQAutostartPref = @"WQShareStartAtLaunch";
static NSString *const kWQAutostartAllowEdits = @"WQShareAllowEdits";
static WQWebServer *gWQAutostartServer;

static NSString *WQAutostartSnapshotPath(void)
{
    NSString *dir = [NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject
                     stringByAppendingPathComponent:@"Sharing"];
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return [dir stringByAppendingPathComponent:@"autostart.plist"];
}

static void WQAutostartSaveSnapshot(NSString *root, NSString *title, NSArray<WQWebEntry *> *entries,
                                    BOOL allowEdits, BOOL allowUploads)
{
    if (!root.length) return;
    NSMutableArray *list = [NSMutableArray new];
    for (WQWebEntry *entry in entries) {
        if (entry.path.length) [list addObject:@{@"path": entry.path, @"label": entry.label ?: @""}];
    }
    NSDictionary *snapshot = @{@"root": root, @"title": title ?: @"", @"entries": list,
                               @"allowEdits": @(allowEdits), @"allowUploads": @(allowUploads)};
    [snapshot writeToFile:WQAutostartSnapshotPath() atomically:YES];
}

static NSDictionary *_Nullable WQAutostartLoadSnapshot(void)
{
    return [NSDictionary dictionaryWithContentsOfFile:WQAutostartSnapshotPath()];
}

BOOL wq_wifi_autostart_enabled(void)
{
    // This fork exists to serve the device over the LAN, so the switch starts
    // on. Turning it off once is remembered.
    NSNumber *stored = [NSUserDefaults.standardUserDefaults objectForKey:kWQAutostartPref];
    return stored == nil ? YES : stored.boolValue;
}

NSString *_Nullable wq_wifi_autostart_address(void)
{
    return gWQAutostartServer.running ? gWQAutostartServer.address : nil;
}

static void WQAutostartStart(void)
{
    if (gWQAutostartServer.running) return;
    // Serve every container the escape can reach, from the scan cache. Nothing
    // is scanned here: a full walk can take an hour on a busy device.
    NSString *summary = nil;
    NSArray<WQWebEntry *> *entries = WQAllContainerEntries(&summary);
    NSDictionary *snapshot = WQAutostartLoadSnapshot();
    NSString *root = @"/private/var/mobile/Containers/Data/Application";
    NSString *title = @"全部容器";
    if (!entries.count) {
        // No cache yet: fall back to the last folder the sharing screen used.
        root = snapshot[@"root"];
        if (!root.length) {
            wq_log(@"start at launch: no scan cache and nothing shared yet");
            return;
        }
        title = snapshot[@"title"];
        NSMutableArray<WQWebEntry *> *fallback = [NSMutableArray new];
        for (NSDictionary *item in snapshot[@"entries"] ?: @[]) {
            WQWebEntry *entry = [WQWebEntry new];
            entry.path = item[@"path"];
            entry.label = [item[@"label"] length] ? item[@"label"] : nil;
            if (entry.path.length) [fallback addObject:entry];
        }
        entries = fallback;
    }
    WQWebServer *server = [[WQWebServer alloc] initWithRoot:root title:title rootEntries:entries.count ? entries : nil];
    // The switch is the source of truth: the snapshot's copy goes stale as
    // soon as it is flipped while the share screen is open.
    server.allowEdits = [NSUserDefaults.standardUserDefaults boolForKey:@"WQShareAllowEdits"];
    server.requestHandler = ^(NSString *line) { wq_log(@"start at launch: %@", line); };
    NSString *error = nil;
    if ([server start:&error]) {
        gWQAutostartServer = server;
        gWQAutostartStartedAt = NSDate.date;
        atomic_store(&gWQRequestCount, 0);
        WQStartSilentAudio();
        WQStartLocationKeepAlive();
        WQStartHeartbeat();
        WQRenewBackgroundTask();
        dispatch_source_t renew = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_timer(renew, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC), 20 * NSEC_PER_SEC, 2 * NSEC_PER_SEC);
        dispatch_source_set_event_handler(renew, ^{ if (gWQAutostartServer.running) WQRenewBackgroundTask(); });
        dispatch_resume(renew);
        UIApplication.sharedApplication.idleTimerDisabled = YES;
        WQPostServerStateChanged();
        wq_log(@"start at launch: serving %@ at %@ — %@", title, server.address, summary ?: @"fallback");
        WQNameContainersInBackground(entries);
        if (!WQAppGroupCachedPaths().count) WQScanAppGroupsInBackground();
        if (NSDate.date.timeIntervalSince1970 - WQRefreshCachedAt() > 6 * 3600) WQRefreshContainersInBackground();
        WQInstallCacheWatcher();
    } else {
        wq_log(@"start at launch: failed: %@", error ?: @"unknown error");
    }
}

static void WQAutostartStop(void)
{
    WQServerLog(@"autostart: stop called from %@", [NSThread.callStackSymbols subarrayWithRange:NSMakeRange(0, MIN(6, NSThread.callStackSymbols.count))]);
    if (!gWQAutostartServer) return;
    [gWQAutostartServer stop];
    gWQAutostartServer = nil;
    WQStopSilentAudio();
    WQStopLocationKeepAlive();
    WQEndBackgroundTask();
    gWQAutostartStartedAt = nil;
    UIApplication.sharedApplication.idleTimerDisabled = NO;
    WQPostServerStateChanged();
}

void wq_wifi_autostart_set_enabled(BOOL on)
{
    WQServerLog(@"autostart: set_enabled(%d) from %@", on, [NSThread.callStackSymbols subarrayWithRange:NSMakeRange(0, MIN(5, NSThread.callStackSymbols.count))]);
    [NSUserDefaults.standardUserDefaults setBool:on forKey:kWQAutostartPref];
    if (on) {
        // Ask for a fixed password: the random one changes on every launch.
        if (!wq_sharing_password()) wq_log(@"start at launch: no fixed Sharing Password set; "
                                           "the password will change on every launch");
        WQAutostartStart();
    } else {
        WQAutostartStop();
    }
}

void wq_wifi_autostart_apply_edits(BOOL on)
{
    if (!gWQAutostartServer) return;
    gWQAutostartServer.allowEdits = on;
    wq_log(@"start at launch: edits %@", on ? @"on" : @"off");
}

void wq_wifi_autostart_install(void)
{
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *note) {
        (void)note;
        if (wq_wifi_autostart_enabled()) WQAutostartStart();
    }];
    // The autostart server deliberately keeps running in the background (silent
    // audio + location); stopping it here was what killed it on every home press.
}
