//
//  WQWebServer.h
//  WQ Files
//
//  Wi-Fi sharing (issue #30): a small read-only web server for one folder.
//  A browser on the same Wi-Fi lists the folder, opens and downloads files and
//  downloads folders as ZIP, and (when switched on) uploads files. Password
//  protected (HTTP Basic, a new random password each start), bound to the
//  Wi-Fi address only; nothing is ever overwritten or deleted. The page
//  follows the app's design settings.
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// A child of the shared folder that can't be listed the normal way (App Data
// and the other container roots are enumerated): its full path and the name
// to show.
@interface WQWebEntry : NSObject
@property (nonatomic, copy) NSString *path;
@property (nonatomic, copy, nullable) NSString *label;
@end

@interface WQWebServer : NSObject
- (instancetype)initWithRoot:(NSString *)root title:(NSString *)title
                 rootEntries:(nullable NSArray<WQWebEntry *> *)entries NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
// Binds to the Wi-Fi address (port 8080 or the next free one) and starts
// accepting. NO with a reason when there is no Wi-Fi or the port can't open.
- (BOOL)start:(NSString *_Nullable *_Nullable)errorText;
- (void)stop;
@property (nonatomic, readonly, getter=isRunning) BOOL running;
@property (nonatomic, readonly, nullable) NSString *address;   // http://192.168.1.20:8080/
@property (nonatomic, readonly) NSString *user;
@property (nonatomic, readonly) NSString *password;
// Uploads (PUT from the page's Upload button or drag and drop) into the
// shared folder and its subfolders. Off by default; never overwrites, a taken
// name gets " 2", " 3"… Settable while running.
@property (atomic) BOOL allowUploads;
// Editing over HTTP: PUT /browse/<path> (create or overwrite), MKCOL, MOVE and
// DELETE. Off by default. Every editing request also needs the custom header
// "X-WQ-Edit: 1" — a cross-site form cannot send a custom header, so a web page
// in another tab cannot drive these methods with the browser's cached password.
@property (atomic) BOOL allowEdits;
// Number of container roots currently served (for the status pill).
@property (nonatomic, readonly) NSUInteger entryCount;
// With allowUploads: an upload whose name is taken by a regular file replaces
// that file (previous contents in File Backups) instead of getting " 2".
// Honored only for requests from a page shown while it was on (X-WQ-Replace).
// Off by default; settable while running. The sharing screen remembers it.
@property (atomic) BOOL replaceExisting;
// Uploads being received or written right now. The sharing screen waits for
// them (briefly) before stopping when WQ Files goes to the background.
@property (nonatomic, readonly) NSUInteger activeUploads;
// Called on the main queue for each served request ("GET /browse/…").
@property (nonatomic, copy, nullable) void (^requestHandler)(NSString *line);
@end

// Settings-style screen that runs the server while it is open: address, QR
// code, user and password, recent requests. Stops when closed or when WQ Files
// goes to the background.
void wq_present_wifi_sharing(UIViewController *host, NSString *root, NSString *title,
                             NSArray<WQWebEntry *> *_Nullable rootEntries, BOOL uploadable);

// Settings → Sharing Password: a fixed password (kept in the keychain)
// instead of a new random one each time; nil means random.
NSString *_Nullable wq_sharing_password(void);
BOOL wq_set_sharing_password(NSString *_Nullable password);
// Alert to set, change or remove it; done runs after a change.
void wq_edit_sharing_password(UIViewController *host, void (^_Nullable done)(void));

// The Foundation-only helpers (paths, names, escaping, number parsing) are
// in WQWebSupport.h, where the host tests run them.

// "Start at Launch": when switched on, WQ Files reopens the folder it shared
// last time as soon as the app becomes active, and stops it when the app goes
// to the background (same rule as the sharing screen). The container list is
// the one captured when that screen was used, so nothing is scanned at launch.
BOOL wq_wifi_autostart_enabled(void);
void wq_wifi_autostart_set_enabled(BOOL on);
// Installs the foreground/background observers; call once from main().
void wq_wifi_autostart_install(void);
// Keeps a running autostart server in step with the Allow Edits switch.
void wq_wifi_autostart_apply_edits(BOOL on);
// The address of the running autostart server, or nil.
NSString *_Nullable wq_wifi_autostart_address(void);

// Posted on the main queue whenever the autostart server starts or stops.
extern NSNotificationName const WQServerStateChangedNotification;
BOOL wq_wifi_autostart_running(void);
NSString *_Nullable wq_wifi_autostart_password(void);
NSUInteger wq_wifi_autostart_entry_count(void);
NSTimeInterval wq_wifi_autostart_uptime(void);
NSUInteger wq_wifi_autostart_request_count(void);
// Half-sheet with the address, QR code, credentials and controls.
void wq_present_server_sheet(UIViewController *host);

NS_ASSUME_NONNULL_END
