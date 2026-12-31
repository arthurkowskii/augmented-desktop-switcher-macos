// Thin macOS platform bridge for Augmented Desktop Switcher.
// All policy and geometry live in the Blood core; this file only wraps
// Apple APIs (Accessibility, event taps, Mission Control shortcuts, SkyLight
// reads, the Dock window-drag workaround and the status item).

#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Foundation/Foundation.h>

#include <dlfcn.h>
#include <fcntl.h>
#include <math.h>
#include <pthread.h>
#include <sys/file.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include "ads_bridge.h"

#define ADS_EVENT_TAG 0x41445331LL
#define ADS_MAX_SPACES 64

#pragma mark - Private symbols

typedef int32_t (*ads_sls_main_cid_fn)(void);
typedef CFArrayRef (*ads_sls_copy_spaces_fn)(int32_t);
typedef uint64_t (*ads_sls_current_space_fn)(int32_t, CFStringRef);
typedef int (*ads_sls_space_type_fn)(int32_t, uint64_t);
typedef CFArrayRef (*ads_sls_spaces_for_windows_fn)(int32_t, int, CFArrayRef);
typedef CGError (*ads_sls_get_hotkey_fn)(uint32_t, uint16_t *, uint16_t *, uint32_t *);
typedef bool (*ads_sls_hotkey_enabled_fn)(uint32_t);
typedef CGError (*ads_sls_set_hotkey_enabled_fn)(uint32_t, bool);
typedef void (*ads_dock_drag_fn)(int, uint32_t);
typedef AXError (*ads_ax_get_window_fn)(AXUIElementRef, CGWindowID *);

static pthread_once_t g_symbols_once = PTHREAD_ONCE_INIT;
static ads_sls_main_cid_fn g_sls_main_cid;
static ads_sls_copy_spaces_fn g_sls_copy_spaces;
static ads_sls_current_space_fn g_sls_current_space;
static ads_sls_space_type_fn g_sls_space_type;
static ads_sls_spaces_for_windows_fn g_sls_spaces_for_windows;
static ads_sls_get_hotkey_fn g_sls_get_hotkey;
static ads_sls_hotkey_enabled_fn g_sls_hotkey_enabled;
static ads_sls_set_hotkey_enabled_fn g_sls_set_hotkey_enabled;
static ads_dock_drag_fn g_dock_drag;
static ads_ax_get_window_fn g_ax_get_window;

static void ads_load_symbols_once(void) {
    // SkyLight's private C surface. Loaded lazily so a macOS update that
    // removes a symbol only disables the feature that needs it.
    void *sky = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/SkyLight", RTLD_LAZY | RTLD_LOCAL);
    if (!sky) {
        sky = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY | RTLD_LOCAL);
    }
    if (sky) {
        g_sls_main_cid = (ads_sls_main_cid_fn)dlsym(sky, "SLSMainConnectionID");
        g_sls_copy_spaces = (ads_sls_copy_spaces_fn)dlsym(sky, "SLSCopyManagedDisplaySpaces");
        g_sls_current_space = (ads_sls_current_space_fn)dlsym(sky, "SLSManagedDisplayGetCurrentSpace");
        g_sls_space_type = (ads_sls_space_type_fn)dlsym(sky, "SLSSpaceGetType");
        g_sls_spaces_for_windows = (ads_sls_spaces_for_windows_fn)dlsym(sky, "SLSCopySpacesForWindows");
        g_sls_get_hotkey = (ads_sls_get_hotkey_fn)dlsym(sky, "SLSGetSymbolicHotKeyValue");
        g_sls_hotkey_enabled = (ads_sls_hotkey_enabled_fn)dlsym(sky, "SLSIsSymbolicHotKeyEnabled");
        g_sls_set_hotkey_enabled = (ads_sls_set_hotkey_enabled_fn)dlsym(sky, "SLSSetSymbolicHotKeyEnabled");
    }

    void *his = dlopen("/System/Library/Frameworks/ApplicationServices.framework/Frameworks/HIServices.framework/Versions/A/HIServices", RTLD_LAZY | RTLD_LOCAL);
    if (his) {
        g_dock_drag = (ads_dock_drag_fn)dlsym(his, "CoreDockSendDragWindowMessage");
    }
    g_ax_get_window = (ads_ax_get_window_fn)dlsym(RTLD_DEFAULT, "_AXUIElementGetWindow");
    if (!g_ax_get_window && his) {
        g_ax_get_window = (ads_ax_get_window_fn)dlsym(his, "_AXUIElementGetWindow");
    }
}

static void ads_load_symbols(void) {
    pthread_once(&g_symbols_once, ads_load_symbols_once);
}

int32_t ads_symbols_state(void) {
    ads_load_symbols();
    int32_t state = 0;
    if (g_sls_main_cid && g_sls_copy_spaces && g_sls_current_space) state |= ADS_SYM_SKYLIGHT_READ;
    if (g_sls_get_hotkey && g_sls_hotkey_enabled) state |= ADS_SYM_HOTKEYS;
    if (g_dock_drag) state |= ADS_SYM_DOCK_DRAG;
    if (g_sls_space_type && g_sls_spaces_for_windows) state |= ADS_SYM_SPACES_WINDOWS;
    if (g_ax_get_window) state |= ADS_SYM_AX_WINDOW_ID;
    return state;
}

static double ads_now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec * 1000.0 + (double)ts.tv_nsec / 1000000.0;
}

#pragma mark - Permissions

static int ads_os_at_least(int major, int minor) {
    NSOperatingSystemVersion version = [[NSProcessInfo processInfo] operatingSystemVersion];
    if (version.majorVersion != major) return version.majorVersion > major;
    return version.minorVersion >= minor;
}

int32_t ads_os_major(void) {
    return (int32_t)[[NSProcessInfo processInfo] operatingSystemVersion].majorVersion;
}

int32_t ads_os_minor(void) {
    return (int32_t)[[NSProcessInfo processInfo] operatingSystemVersion].minorVersion;
}

static void ads_copy_full_access_constants(CFStringRef *option_key, CFStringRef *all_apps) {
    *option_key = NULL;
    *all_apps = NULL;
    CFStringRef *slot = (CFStringRef *)dlsym(RTLD_DEFAULT, "kAXTrustedCheckOptionTargetBundleIdentifier");
    if (slot) *option_key = *slot;
    slot = (CFStringRef *)dlsym(RTLD_DEFAULT, "kAXTrustedCheckTargetAllApplications");
    if (slot) *all_apps = *slot;
}

// macOS 27.3 replaced the single Accessibility toggle with scoped app
// control ("System & App Protection Override"). AXIsProcessTrusted() is true
// as soon as one target app is allowed (or for an assistive grant), which is
// not enough for a window manager. This checks access to every application.
static int ads_ax_full_trust(void) {
    if (ads_os_at_least(27, 3)) {
        CFStringRef option_key = NULL;
        CFStringRef all_apps = NULL;
        ads_copy_full_access_constants(&option_key, &all_apps);
        if (option_key && all_apps) {
            const void *keys[] = {kAXTrustedCheckOptionPrompt, option_key};
            const void *values[] = {kCFBooleanFalse, all_apps};
            CFDictionaryRef options = CFDictionaryCreate(NULL, keys, values, 2, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
            if (!options) return 0;
            Boolean trusted = AXIsProcessTrustedWithOptions(options);
            CFRelease(options);
            return trusted ? 1 : 0;
        }
    }
    return AXIsProcessTrusted() ? 1 : 0;
}

// 0 = no permission, 1 = partial (some apps only, insufficient here),
// 2 = full control of all apps.
int32_t ads_ax_scope(void) {
    if (ads_ax_full_trust()) return 2;
    // Posting input events requires the full override; if macOS lets us post
    // and AXIsProcessTrusted is true, full control is effective.
    if (AXIsProcessTrusted() && CGPreflightPostEventAccess()) return 2;
    return AXIsProcessTrusted() ? 1 : 0;
}

static int32_t g_instance_lock_fd = -1;

// Only one agent may run at a time. Prevents duplicate status items, duplicate
// hotkey taps and repeated permission dialogs when the app is opened again
// while the login agent is already running.
int32_t ads_acquire_single_instance(void) {
    if (g_instance_lock_fd >= 0) return 1;
    @autoreleasepool {
        NSArray<NSString *> *paths = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES);
        if (paths.count == 0) return 1;
        NSString *directory = [paths.firstObject stringByAppendingPathComponent:@"AugmentedDesktopSwitcher"];
        [[NSFileManager defaultManager] createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:NULL];
        NSString *lockPath = [directory stringByAppendingPathComponent:@"daemon.lock"];
        int fd = open(lockPath.fileSystemRepresentation, O_CREAT | O_RDWR, 0600);
        if (fd < 0) return 1;
        if (flock(fd, LOCK_EX | LOCK_NB) != 0) {
            close(fd);
            return 0;
        }
        ftruncate(fd, 0);
        dprintf(fd, "%d\n", getpid());
        g_instance_lock_fd = fd;
    }
    return 1;
}

int32_t ads_post_access(void) {
    return CGPreflightPostEventAccess() ? 1 : 0;
}

static void ads_open_settings_url(NSString *string) {
    NSURL *url = [NSURL URLWithString:string];
    if (url) [[NSWorkspace sharedWorkspace] openURL:url];
}

static void ads_open_permission_pane(void) {
    if (ads_os_at_least(27, 3)) {
        ads_open_settings_url(@"x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility");
    } else {
        ads_open_settings_url(@"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility");
    }
}

int32_t ads_open_accessibility_settings(void) {
    ads_open_permission_pane();
    return 1;
}

// Registers the app in "Recently Requested" (macOS 27.3 no longer shows a
// system prompt for this), explains the exact flow, and opens the pane.
int32_t ads_ax_request_access(void) {
    // Give TCC a moment to propagate a grant that was just made (for example
    // while the app is being launched from System Settings), and never show
    // the guide if full access is already effective.
    for (int i = 0; i < 8; i++) {
        if (ads_ax_scope() == 2) return 2;
        usleep(150000);
    }
    int32_t scope = ads_ax_scope();
    if (scope == 2) return 2;

    if (!ads_os_at_least(27, 3)) {
        CFStringRef key = kAXTrustedCheckOptionPrompt;
        CFBooleanRef value = kCFBooleanTrue;
        CFDictionaryRef options = CFDictionaryCreate(NULL, (const void **)&key, (const void **)&value, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        if (options) {
            AXIsProcessTrustedWithOptions(options);
            CFRelease(options);
        }
        if (ads_ax_scope() != 2) ads_open_permission_pane();
        return ads_ax_scope();
    }

    // Ask macOS to list the app under Recently Requested for all-app control.
    CFStringRef option_key = NULL;
    CFStringRef all_apps = NULL;
    ads_copy_full_access_constants(&option_key, &all_apps);
    CFMutableDictionaryRef options = CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    if (options) {
        CFDictionarySetValue(options, kAXTrustedCheckOptionPrompt, kCFBooleanTrue);
        if (option_key && all_apps) CFDictionarySetValue(options, option_key, all_apps);
        AXIsProcessTrustedWithOptions(options);
        CFRelease(options);
    }

    NSString *body;
    if (scope == 1) {
        body = @"L’autorisation actuelle est partielle : elle ne permet pas de redimensionner n’importe quelle app ni d’envoyer les raccourcis clavier.\n\n"
               @"1. Dans Confidentialité et sécurité → Système et protection des apps, ajoute Augmented Desktop Switcher avec + (il apparaît souvent dans « Demandées récemment »).\n"
               @"2. Choisis « Override System Protections » (contrôle de tout le Mac), et non « Choose Apps ».\n"
               @"3. Coche les 5 avertissements, autorise, puis saisis ton mot de passe.\n\n"
               @"Les raccourcis Mission Control sont déjà configurés automatiquement.";
    } else {
        body = @"Pour redimensionner les fenêtres, changer de bureau et déplacer une fenêtre, l’app a besoin du contrôle complet des apps.\n\n"
               @"1. Dans Confidentialité et sécurité → Système et protection des apps, clique sur + et choisis Augmented Desktop Switcher (souvent dans « Demandées récemment »).\n"
               @"2. Choisis « Override System Protections » (contrôle de tout le Mac), et non « Choose Apps ».\n"
               @"3. Coche les 5 avertissements, autorise, puis saisis ton mot de passe.\n\n"
               @"Les raccourcis Mission Control sont déjà configurés automatiquement.";
    }
    // Re-check once more right before showing anything: the grant may have
    // arrived while the request above was being registered.
    if (ads_ax_scope() == 2) return 2;
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"Autoriser Augmented Desktop Switcher";
    alert.informativeText = body;
    alert.alertStyle = NSAlertStyleWarning;
    [alert addButtonWithTitle:@"Ouvrir les réglages"];
    [alert addButtonWithTitle:@"Plus tard"];
    [NSApp activateIgnoringOtherApps:YES];
    NSModalResponse response = [alert runModal];
    if (response == NSAlertFirstButtonReturn) ads_open_permission_pane();
    return ads_ax_scope();
}

int32_t ads_open_keyboard_settings(void) {
    ads_open_settings_url(@"x-apple.systempreferences:com.apple.Keyboard-Settings.extension");
    return 1;
}

#pragma mark - Displays and Spaces (read-only)

typedef struct {
    char uuid[128];
    int space_count;
    int user_count;
    uint64_t sids[ADS_MAX_SPACES];
    int types[ADS_MAX_SPACES];
    uint64_t current_sid;
    int current_index;
    int current_user;
    int32_t cid;
} AdsTopology;

static int ads_copy_main_display_uuid(char *out, size_t out_len) {
    out[0] = '\0';
    CGDirectDisplayID main_id = CGMainDisplayID();
    CFUUIDRef uuid = CGDisplayCreateUUIDFromDisplayID(main_id);
    if (!uuid) return 0;
    CFStringRef string = CFUUIDCreateString(NULL, uuid);
    CFRelease(uuid);
    if (!string) return 0;
    Boolean ok = CFStringGetCString(string, out, (CFIndex)out_len, kCFStringEncodingUTF8);
    CFRelease(string);
    return ok ? 1 : 0;
}

static int ads_topology_read(AdsTopology *topology) {
    memset(topology, 0, sizeof(*topology));
    topology->current_index = -1;
    ads_load_symbols();
    if (!g_sls_main_cid || !g_sls_copy_spaces || !g_sls_current_space) return 0;

    int32_t cid = g_sls_main_cid();
    if (!cid) return 0;
    CFArrayRef displays = g_sls_copy_spaces(cid);
    if (!displays) return 0;

    char main_uuid[128] = {0};
    ads_copy_main_display_uuid(main_uuid, sizeof(main_uuid));

    CFDictionaryRef chosen = NULL;
    char chosen_uuid[128] = {0};
    CFIndex display_count = CFArrayGetCount(displays);
    for (CFIndex i = 0; i < display_count; i++) {
        CFDictionaryRef display = (CFDictionaryRef)CFArrayGetValueAtIndex(displays, i);
        if (!display) continue;
        CFStringRef identifier = (CFStringRef)CFDictionaryGetValue(display, CFSTR("Display Identifier"));
        char buffer[128] = {0};
        if (identifier) CFStringGetCString(identifier, buffer, sizeof(buffer), kCFStringEncodingUTF8);
        if (main_uuid[0] && strcmp(buffer, main_uuid) == 0) {
            chosen = display;
            strlcpy(chosen_uuid, buffer, sizeof(chosen_uuid));
            break;
        }
    }
    if (!chosen && display_count > 0) {
        chosen = (CFDictionaryRef)CFArrayGetValueAtIndex(displays, 0);
        if (chosen) {
            CFStringRef identifier = (CFStringRef)CFDictionaryGetValue(chosen, CFSTR("Display Identifier"));
            if (identifier) CFStringGetCString(identifier, chosen_uuid, sizeof(chosen_uuid), kCFStringEncodingUTF8);
        }
    }
    if (!chosen || !chosen_uuid[0]) {
        CFRelease(displays);
        return 0;
    }

    CFArrayRef spaces = (CFArrayRef)CFDictionaryGetValue(chosen, CFSTR("Spaces"));
    if (!spaces) {
        CFRelease(displays);
        return 0;
    }

    strlcpy(topology->uuid, chosen_uuid, sizeof(topology->uuid));
    topology->cid = cid;
    CFStringRef display_uuid = CFStringCreateWithCString(NULL, chosen_uuid, kCFStringEncodingUTF8);
    if (display_uuid) {
        topology->current_sid = g_sls_current_space(cid, display_uuid);
        CFRelease(display_uuid);
    }

    CFIndex count = CFArrayGetCount(spaces);
    if (count > ADS_MAX_SPACES) count = ADS_MAX_SPACES;
    int users = 0;
    for (CFIndex i = 0; i < count; i++) {
        CFDictionaryRef space = (CFDictionaryRef)CFArrayGetValueAtIndex(spaces, i);
        int64_t sid = 0;
        if (space) {
            CFNumberRef number = (CFNumberRef)CFDictionaryGetValue(space, CFSTR("id64"));
            if (number) CFNumberGetValue(number, kCFNumberSInt64Type, &sid);
        }
        int type = g_sls_space_type ? g_sls_space_type(cid, (uint64_t)sid) : 0;
        topology->sids[i] = (uint64_t)sid;
        topology->types[i] = type;
        if (type == 0) users++;
        if ((uint64_t)sid == topology->current_sid) {
            topology->current_index = (int)i;
            topology->current_user = (type == 0) ? users : 0;
        }
    }
    topology->space_count = (int)count;
    topology->user_count = users;
    CFRelease(displays);
    return count > 0 ? 1 : 0;
}

static int ads_user_target(const AdsTopology *topology, int number, int *out_index) {
    if (number < 1) return 0;
    int ordinal = 0;
    for (int i = 0; i < topology->space_count; i++) {
        if (topology->types[i] != 0) continue;
        ordinal++;
        if (ordinal == number) {
            if (out_index) *out_index = i;
            return 1;
        }
    }
    return 0;
}

int32_t ads_display_count(void) {
    CGDirectDisplayID displays[16];
    uint32_t count = 0;
    if (CGGetActiveDisplayList(16, displays, &count) != kCGErrorSuccess) return -1;
    return (int32_t)count;
}

int32_t ads_desktop_count(void) {
    AdsTopology topology;
    if (!ads_topology_read(&topology)) return -1;
    return topology.user_count;
}

int32_t ads_current_desktop(void) {
    AdsTopology topology;
    if (!ads_topology_read(&topology)) return -1;
    return topology.current_user;
}

#pragma mark - Mission Control symbolic hotkeys

static int ads_hotkey_info(uint32_t symbolic_id, uint16_t *keycode, uint32_t *modifiers, int *enabled) {
    ads_load_symbols();
    if (!g_sls_get_hotkey || !g_sls_hotkey_enabled) return 0;
    uint16_t value = 0;
    uint16_t key = 0;
    uint32_t mods = 0;
    if (g_sls_get_hotkey(symbolic_id, &value, &key, &mods) != kCGErrorSuccess) return 0;
    if (keycode) *keycode = key;
    if (modifiers) *modifiers = mods;
    if (enabled) *enabled = g_sls_hotkey_enabled(symbolic_id) ? 1 : 0;
    return 1;
}

// 0 = unavailable, 1 = enabled, 2 = disabled.
int32_t ads_desktop_shortcut_state(int32_t number) {
    if (number < 1 || number > 9) return ADS_SHORTCUT_UNAVAILABLE;
    uint16_t key = 0;
    uint32_t mods = 0;
    int enabled = 0;
    if (!ads_hotkey_info((uint32_t)(118 + number - 1), &key, &mods, &enabled)) return ADS_SHORTCUT_UNAVAILABLE;
    return enabled ? ADS_SHORTCUT_ENABLED : ADS_SHORTCUT_DISABLED;
}

// Persist enabled=YES for a symbolic hotkey in com.apple.symbolichotkeys,
// preserving its existing key binding. Adds the macOS default binding when
// the entry does not exist yet. Returns 1 when the preferences changed.
static int ads_prefs_enable_symbolic(uint32_t symbolic_id, uint16_t default_key, uint32_t default_mods, int create_missing) {
    CFStringRef domain = CFSTR("com.apple.symbolichotkeys");
    CFStringRef key = CFSTR("AppleSymbolicHotKeys");
    CFPropertyListRef raw = CFPreferencesCopyAppValue(key, domain);
    NSMutableDictionary *hotkeys = raw ? [(__bridge NSDictionary *)raw mutableCopy] : [NSMutableDictionary dictionary];
    if (raw) CFRelease(raw);
    if (!hotkeys) return 0;

    NSString *entry_key = [NSString stringWithFormat:@"%u", symbolic_id];
    NSDictionary *existing = hotkeys[entry_key];
    if (existing && [existing[@"enabled"] boolValue]) return 0;

    NSMutableDictionary *entry = existing ? [existing mutableCopy] : [NSMutableDictionary dictionary];
    entry[@"enabled"] = @YES;
    if (!entry[@"value"] && create_missing) {
        entry[@"value"] = @{
            @"parameters": @[@65535, @(default_key), @(default_mods)],
            @"type": @"standard",
        };
    }
    hotkeys[entry_key] = entry;
    CFPreferencesSetAppValue(key, (__bridge CFPropertyListRef)hotkeys, domain);
    CFPreferencesAppSynchronize(domain);
    return 1;
}

int32_t ads_configure_shortcuts(void) {
    ads_load_symbols();
    if (!g_sls_hotkey_enabled || !g_sls_set_hotkey_enabled) return -1;

    static const uint16_t kDesktopKeys[9] = {18, 19, 20, 21, 23, 22, 26, 28, 25};
    int all_enabled = 1;
    for (uint32_t i = 0; i < 9; i++) {
        uint32_t symbolic_id = 118 + i;
        uint16_t key = 0;
        uint32_t mods = 0;
        int enabled = 0;
        if (!ads_hotkey_info(symbolic_id, &key, &mods, &enabled) || key == 0xFFFF) {
            all_enabled = 0;
            continue;
        }
        // Keep the live binding (a user may have remapped the shortcut);
        // only create the default Ctrl+number entry when there is none.
        (void)ads_prefs_enable_symbolic(symbolic_id, kDesktopKeys[i], 262144, 1);
        g_sls_set_hotkey_enabled(symbolic_id, true);
        if (!g_sls_hotkey_enabled(symbolic_id)) all_enabled = 0;
    }

    // Arrow fallback: Move left/right a space (IDs 79 and 81).
    static const uint16_t kArrowKeys[2] = {123, 124};
    static const uint32_t kArrowIds[2] = {79, 81};
    for (uint32_t i = 0; i < 2; i++) {
        uint16_t key = 0;
        uint32_t mods = 0;
        int enabled = 0;
        if (!ads_hotkey_info(kArrowIds[i], &key, &mods, &enabled) || key == 0xFFFF) {
            all_enabled = 0;
            continue;
        }
        (void)ads_prefs_enable_symbolic(kArrowIds[i], kArrowKeys[i], 262144, 0);
        g_sls_set_hotkey_enabled(kArrowIds[i], true);
        if (!g_sls_hotkey_enabled(kArrowIds[i])) all_enabled = 0;
    }
    return all_enabled ? 1 : 0;
}

int32_t ads_arrows_state(void) {
    uint16_t lkey = 0, rkey = 0;
    uint32_t lmods = 0, rmods = 0;
    int lenabled = 0, renabled = 0;
    if (!ads_hotkey_info(79, &lkey, &lmods, &lenabled) || !ads_hotkey_info(81, &rkey, &rmods, &renabled)) {
        return ADS_SHORTCUT_UNAVAILABLE;
    }
    return (lenabled && renabled) ? ADS_SHORTCUT_ENABLED : ADS_SHORTCUT_DISABLED;
}

static int ads_post_shortcut(uint16_t keycode, uint32_t modifiers) {
    if (!CGPreflightPostEventAccess()) return 0;
    CGEventSourceRef source = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
    if (!source) return 0;
    CGEventRef down = CGEventCreateKeyboardEvent(source, (CGKeyCode)keycode, true);
    CGEventRef up = CGEventCreateKeyboardEvent(source, (CGKeyCode)keycode, false);
    if (!down || !up) {
        if (down) CFRelease(down);
        if (up) CFRelease(up);
        CFRelease(source);
        return 0;
    }
    CGEventSetFlags(down, (CGEventFlags)modifiers);
    CGEventSetFlags(up, (CGEventFlags)modifiers);
    CGEventSetIntegerValueField(down, kCGEventSourceUserData, ADS_EVENT_TAG);
    CGEventSetIntegerValueField(up, kCGEventSourceUserData, ADS_EVENT_TAG);
    CGEventPost(kCGHIDEventTap, down);
    usleep(12000);
    CGEventPost(kCGHIDEventTap, up);
    CFRelease(down);
    CFRelease(up);
    CFRelease(source);
    return 1;
}

static int ads_wait_for_space(uint64_t target_sid, int timeout_ms) {
    double start = ads_now_ms();
    for (;;) {
        AdsTopology topology;
        if (ads_topology_read(&topology) && topology.current_sid == target_sid) return 1;
        if (ads_now_ms() - start >= (double)timeout_ms) return 0;
        usleep(15000);
    }
}

int32_t ads_switch_to_desktop(int32_t number, int32_t timeout_ms) {
    ads_load_symbols();
    if (ads_ax_scope() != 2 || !CGPreflightPostEventAccess()) return ADS_ERR_NOT_TRUSTED;
    if (ads_display_count() != 1) return ADS_ERR_MULTI_DISPLAY;
    if (timeout_ms <= 0) timeout_ms = 3000;

    AdsTopology topology;
    if (!ads_topology_read(&topology)) return ADS_ERR_UNSUPPORTED;
    int target_index = -1;
    if (!ads_user_target(&topology, number, &target_index)) return ADS_ERR_OUT_OF_RANGE;
    uint64_t target_sid = topology.sids[target_index];
    if (topology.current_sid == target_sid) return ADS_ALREADY;

    uint16_t keycode = 0;
    uint32_t modifiers = 0;
    int enabled = 0;
    if (ads_hotkey_info((uint32_t)(118 + number - 1), &keycode, &modifiers, &enabled) && enabled) {
        if (!ads_post_shortcut(keycode, modifiers)) return ADS_ERR_NOT_TRUSTED;
        return ads_wait_for_space(target_sid, timeout_ms) ? ADS_OK : ADS_ERR_TIMEOUT;
    }

    // Direct desktop shortcut is disabled: walk with the user's
    // "Move left/right a space" shortcuts, which are enabled by default.
    uint16_t left_key = 0, right_key = 0;
    uint32_t left_mods = 0, right_mods = 0;
    int left_enabled = 0, right_enabled = 0;
    if (!ads_hotkey_info(79, &left_key, &left_mods, &left_enabled) ||
        !ads_hotkey_info(81, &right_key, &right_mods, &right_enabled) ||
        !left_enabled || !right_enabled) {
        return ADS_ERR_SHORTCUT_DISABLED;
    }
    int current_index = topology.current_index;
    if (current_index < 0) return ADS_ERR_FAILED;
    while (current_index != target_index) {
        int direction = target_index > current_index ? 1 : -1;
        int next_index = current_index + direction;
        if (next_index < 0 || next_index >= topology.space_count) return ADS_ERR_FAILED;
        uint64_t expected_sid = topology.sids[next_index];
        if (!ads_post_shortcut(direction > 0 ? right_key : left_key, direction > 0 ? right_mods : left_mods)) {
            return ADS_ERR_NOT_TRUSTED;
        }
        if (!ads_wait_for_space(expected_sid, timeout_ms)) return ADS_ERR_TIMEOUT;
        current_index = next_index;
    }
    return ADS_OK;
}

#pragma mark - Accessibility window operations

static AXUIElementRef ads_copy_front_window(void) {
    if (ads_ax_scope() != 2) return NULL;
    NSRunningApplication *front = [[NSWorkspace sharedWorkspace] frontmostApplication];
    if (!front || front.processIdentifier == getpid()) return NULL;

    // Query the frontmost application directly instead of going through the
    // system-wide AX element: on macOS 27.3 the system-wide element can fail
    // while per-application AX requests are allowed.
    AXUIElementRef application = AXUIElementCreateApplication(front.processIdentifier);
    if (!application) return NULL;

    CFTypeRef window = NULL;
    AXError error = AXUIElementCopyAttributeValue(application, kAXFocusedWindowAttribute, &window);
    if (error != kAXErrorSuccess || !window) {
        if (window) {
            CFRelease(window);
            window = NULL;
        }
        error = AXUIElementCopyAttributeValue(application, kAXMainWindowAttribute, &window);
    }
    if (error != kAXErrorSuccess || !window) {
        if (window) {
            CFRelease(window);
            window = NULL;
        }
        CFTypeRef windows = NULL;
        error = AXUIElementCopyAttributeValue(application, kAXWindowsAttribute, &windows);
        if (error == kAXErrorSuccess && windows && CFGetTypeID(windows) == CFArrayGetTypeID() && CFArrayGetCount((CFArrayRef)windows) > 0) {
            CFTypeRef first = CFArrayGetValueAtIndex((CFArrayRef)windows, 0);
            if (first) {
                CFRetain(first);
                window = first;
            }
        }
        if (windows) CFRelease(windows);
    }
    CFRelease(application);
    if (!window) return NULL;
    return (AXUIElementRef)window;
}

static int ads_ax_is_fullscreen(AXUIElementRef window) {
    CFTypeRef value = NULL;
    if (AXUIElementCopyAttributeValue(window, CFSTR("AXFullScreen"), &value) != kAXErrorSuccess || !value) return 0;
    int fullscreen = 0;
    if (CFGetTypeID(value) == CFBooleanGetTypeID()) fullscreen = CFBooleanGetValue((CFBooleanRef)value) ? 1 : 0;
    CFRelease(value);
    return fullscreen;
}

static int ads_ax_read_point(AXUIElementRef window, CFStringRef attribute, CGPoint *out) {
    CFTypeRef value = NULL;
    if (AXUIElementCopyAttributeValue(window, attribute, &value) != kAXErrorSuccess || !value) return 0;
    int ok = 0;
    if (CFGetTypeID(value) == AXValueGetTypeID()) ok = AXValueGetValue((AXValueRef)value, kAXValueCGPointType, out) ? 1 : 0;
    CFRelease(value);
    return ok;
}

static int ads_ax_read_size(AXUIElementRef window, CFStringRef attribute, CGSize *out) {
    CFTypeRef value = NULL;
    if (AXUIElementCopyAttributeValue(window, attribute, &value) != kAXErrorSuccess || !value) return 0;
    int ok = 0;
    if (CFGetTypeID(value) == AXValueGetTypeID()) ok = AXValueGetValue((AXValueRef)value, kAXValueCGSizeType, out) ? 1 : 0;
    CFRelease(value);
    return ok;
}

static int ads_ax_is_settable(AXUIElementRef window, CFStringRef attribute) {
    Boolean settable = false;
    if (AXUIElementIsAttributeSettable(window, attribute, &settable) != kAXErrorSuccess) return 0;
    return settable ? 1 : 0;
}

// Returns ADS_OK, ADS_ERR_NOT_TRUSTED, ADS_ERR_NO_WINDOW or ADS_ERR_FAILED.
int32_t ads_window_info(double *x, double *y, double *w, double *h, uint64_t *flags) {
    if (!x || !y || !w || !h || !flags) return ADS_ERR_FAILED;
    if (ads_ax_scope() != 2) return ADS_ERR_NOT_TRUSTED;
    AXUIElementRef window = ads_copy_front_window();
    if (!window) return ADS_ERR_NO_WINDOW;

    CGPoint point = CGPointZero;
    CGSize size = CGSizeZero;
    int has_point = ads_ax_read_point(window, kAXPositionAttribute, &point);
    int has_size = ads_ax_read_size(window, kAXSizeAttribute, &size);
    if (!has_point || !has_size) {
        CFRelease(window);
        return ADS_ERR_NO_WINDOW;
    }
    uint64_t result_flags = 0;
    if (ads_ax_is_fullscreen(window)) result_flags |= ADS_WIN_FULLSCREEN;
    if (ads_ax_is_settable(window, kAXPositionAttribute)) result_flags |= ADS_WIN_CAN_MOVE;
    if (ads_ax_is_settable(window, kAXSizeAttribute)) result_flags |= ADS_WIN_CAN_RESIZE;
    CFRelease(window);

    *x = point.x;
    *y = point.y;
    *w = size.width;
    *h = size.height;
    *flags = result_flags;
    return ADS_OK;
}

int32_t ads_window_move(double x, double y) {
    if (!isfinite(x) || !isfinite(y)) return ADS_ERR_FAILED;
    if (ads_ax_scope() != 2) return ADS_ERR_NOT_TRUSTED;
    AXUIElementRef window = ads_copy_front_window();
    if (!window) return ADS_ERR_NO_WINDOW;
    if (ads_ax_is_fullscreen(window)) {
        CFRelease(window);
        return ADS_ERR_FULLSCREEN;
    }
    CGPoint point = CGPointMake(x, y);
    AXValueRef value = AXValueCreate(kAXValueCGPointType, &point);
    if (!value) {
        CFRelease(window);
        return ADS_ERR_FAILED;
    }
    AXError error = AXUIElementSetAttributeValue(window, kAXPositionAttribute, value);
    CFRelease(value);
    CFRelease(window);
    if (error == kAXErrorSuccess) return ADS_OK;
    return error == kAXErrorAttributeUnsupported || error == kAXErrorIllegalArgument || error == kAXErrorCannotComplete ? ADS_ERR_NOT_SETTABLE : ADS_ERR_FAILED;
}

int32_t ads_window_resize(double width, double height) {
    if (!isfinite(width) || !isfinite(height) || width < 1.0 || height < 1.0) return ADS_ERR_FAILED;
    if (ads_ax_scope() != 2) return ADS_ERR_NOT_TRUSTED;
    AXUIElementRef window = ads_copy_front_window();
    if (!window) return ADS_ERR_NO_WINDOW;
    if (ads_ax_is_fullscreen(window)) {
        CFRelease(window);
        return ADS_ERR_FULLSCREEN;
    }
    CGSize size = CGSizeMake(width, height);
    AXValueRef value = AXValueCreate(kAXValueCGSizeType, &size);
    if (!value) {
        CFRelease(window);
        return ADS_ERR_FAILED;
    }
    AXError error = AXUIElementSetAttributeValue(window, kAXSizeAttribute, value);
    CFRelease(value);
    CFRelease(window);
    if (error == kAXErrorSuccess) return ADS_OK;
    return error == kAXErrorAttributeUnsupported || error == kAXErrorIllegalArgument || error == kAXErrorCannotComplete ? ADS_ERR_NOT_SETTABLE : ADS_ERR_FAILED;
}

#pragma mark - Window to another desktop (Dock drag workaround)

static CFArrayRef ads_spaces_for_window(uint32_t window_id) {
    ads_load_symbols();
    if (!g_sls_main_cid || !g_sls_spaces_for_windows) return NULL;
    int32_t cid = g_sls_main_cid();
    if (!cid) return NULL;
    int32_t raw = (int32_t)window_id;
    CFNumberRef number = CFNumberCreate(NULL, kCFNumberSInt32Type, &raw);
    if (!number) return NULL;
    const void *values[] = {number};
    CFArrayRef windows = CFArrayCreate(NULL, values, 1, &kCFTypeArrayCallBacks);
    CFRelease(number);
    if (!windows) return NULL;
    CFArrayRef spaces = g_sls_spaces_for_windows(cid, 0x7, windows);
    CFRelease(windows);
    return spaces;
}

static int ads_window_on_space(uint32_t window_id, uint64_t space_id) {
    CFArrayRef spaces = ads_spaces_for_window(window_id);
    if (!spaces) return 0;
    int found = 0;
    CFIndex count = CFArrayGetCount(spaces);
    for (CFIndex i = 0; i < count; i++) {
        int64_t sid = 0;
        CFNumberRef number = (CFNumberRef)CFArrayGetValueAtIndex(spaces, i);
        if (number && CFNumberGetValue(number, kCFNumberSInt64Type, &sid) && (uint64_t)sid == space_id) {
            found = 1;
            break;
        }
    }
    CFRelease(spaces);
    return found;
}

static pthread_mutex_t g_drag_lock = PTHREAD_MUTEX_INITIALIZER;
static uint32_t g_drag_window = 0;
static uint64_t g_drag_generation = 0;

typedef struct {
    uint64_t generation;
} AdsWatchdogArg;

// Dock keeps a global "dragWindow" while message 1 is armed. If the main
// flow never clears it, trackpad Space swipes stay blocked, so a watchdog
// always sends message 2 after a few seconds.
static void *ads_drag_watchdog(void *raw) {
    AdsWatchdogArg *arg = (AdsWatchdogArg *)raw;
    uint64_t generation = arg ? arg->generation : 0;
    free(arg);
    for (int i = 0; i < 40; i++) {
        usleep(100000);
        pthread_mutex_lock(&g_drag_lock);
        int active = (g_drag_window != 0 && g_drag_generation == generation);
        pthread_mutex_unlock(&g_drag_lock);
        if (!active) return NULL;
    }
    uint32_t window_id = 0;
    pthread_mutex_lock(&g_drag_lock);
    if (g_drag_window != 0 && g_drag_generation == generation) {
        window_id = g_drag_window;
        g_drag_window = 0;
        g_drag_generation++;
    }
    pthread_mutex_unlock(&g_drag_lock);
    ads_load_symbols();
    if (window_id && g_dock_drag) g_dock_drag(2, window_id);
    return NULL;
}

static void ads_drag_arm(uint32_t window_id) {
    pthread_mutex_lock(&g_drag_lock);
    g_drag_generation++;
    g_drag_window = window_id;
    uint64_t generation = g_drag_generation;
    pthread_mutex_unlock(&g_drag_lock);

    if (g_dock_drag) g_dock_drag(1, window_id);

    AdsWatchdogArg *arg = (AdsWatchdogArg *)calloc(1, sizeof(AdsWatchdogArg));
    if (!arg) return;
    arg->generation = generation;
    pthread_t thread;
    if (pthread_create(&thread, NULL, ads_drag_watchdog, arg) == 0) {
        pthread_detach(thread);
    } else {
        free(arg);
    }
}

static void ads_drag_disarm(uint32_t window_id) {
    uint32_t clear_id = 0;
    pthread_mutex_lock(&g_drag_lock);
    if (g_drag_window == window_id && g_drag_window != 0) {
        clear_id = g_drag_window;
        g_drag_window = 0;
        g_drag_generation++;
    }
    pthread_mutex_unlock(&g_drag_lock);
    if (clear_id) {
        ads_load_symbols();
        if (g_dock_drag) g_dock_drag(2, clear_id);
    }
}

int32_t ads_move_window_to_desktop(int32_t number, int32_t timeout_ms) {
    ads_load_symbols();
    if (ads_ax_scope() != 2 || !CGPreflightPostEventAccess()) return ADS_ERR_NOT_TRUSTED;
    if (ads_display_count() != 1) return ADS_ERR_MULTI_DISPLAY;
    if (timeout_ms <= 0) timeout_ms = 3000;

    AdsTopology topology;
    if (!ads_topology_read(&topology)) return ADS_ERR_UNSUPPORTED;
    int target_index = -1;
    if (!ads_user_target(&topology, number, &target_index)) return ADS_ERR_OUT_OF_RANGE;
    uint64_t target_sid = topology.sids[target_index];
    if (topology.current_sid == target_sid) return ADS_ALREADY;

    uint16_t keycode = 0;
    uint32_t modifiers = 0;
    int enabled = 0;
    if (!ads_hotkey_info((uint32_t)(118 + number - 1), &keycode, &modifiers, &enabled) || !enabled) {
        return ADS_ERR_SHORTCUT_DISABLED;
    }
    if (!g_dock_drag || !g_ax_get_window || !g_sls_spaces_for_windows) return ADS_ERR_UNSUPPORTED;

    AXUIElementRef window = ads_copy_front_window();
    if (!window) return ADS_ERR_NO_WINDOW;
    if (ads_ax_is_fullscreen(window)) {
        CFRelease(window);
        return ADS_ERR_FULLSCREEN;
    }
    CGWindowID window_id = 0;
    AXError ax_error = g_ax_get_window(window, &window_id);
    CFRelease(window);
    if (ax_error != kAXErrorSuccess || !window_id) return ADS_ERR_UNSUPPORTED;

    ads_drag_arm(window_id);
    int posted = ads_post_shortcut(keycode, modifiers);
    int reached = posted ? ads_wait_for_space(target_sid, timeout_ms) : 0;
    ads_drag_disarm(window_id);
    if (!posted) return ADS_ERR_NOT_TRUSTED;
    if (!reached) return ADS_ERR_TIMEOUT;

    double start = ads_now_ms();
    for (;;) {
        if (ads_window_on_space(window_id, target_sid)) return ADS_OK;
        if (ads_now_ms() - start >= 700.0) break;
        usleep(15000);
    }
    return ADS_ERR_WINDOW_NOT_MOVED;
}

#pragma mark - Key event tap

static CFMachPortRef g_event_tap = NULL;
static CFRunLoopSourceRef g_event_tap_source = NULL;
static bool g_swallowed[128];
static uint64_t g_event_queue[64];
static int g_event_head = 0;
static int g_event_tail = 0;
static int g_event_count = 0;

static int ads_key_is_desktop(uint16_t keycode) {
    switch (keycode) {
        case 18: case 19: case 20: case 21: case 23: case 22: case 26: case 28: case 25:
        case 83: case 84: case 85: case 86: case 87: case 88: case 89: case 91: case 92:
            return 1;
        default:
            return 0;
    }
}

static int ads_key_is_resize(uint16_t keycode) {
    return keycode == 32 || keycode == 34 || keycode == 31 || keycode == 35;
}

static int ads_key_is_arrow(uint16_t keycode) {
    return keycode >= 123 && keycode <= 126;
}

static void ads_event_enqueue(uint64_t packed) {
    if (g_event_count >= 64) return;
    g_event_queue[g_event_tail] = packed;
    g_event_tail = (g_event_tail + 1) % 64;
    g_event_count++;
}

static uint64_t ads_event_dequeue(void) {
    if (g_event_count <= 0) return 0;
    uint64_t packed = g_event_queue[g_event_head];
    g_event_head = (g_event_head + 1) % 64;
    g_event_count--;
    return packed;
}

static CGEventRef ads_tap_callback(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *context) {
    (void)proxy;
    (void)context;
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        if (g_event_tap) CGEventTapEnable(g_event_tap, true);
        return event;
    }
    int64_t raw_keycode = CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
    if (raw_keycode < 0 || raw_keycode > 127) return event;
    uint16_t keycode = (uint16_t)raw_keycode;

    if (type == kCGEventKeyDown) {
        int64_t tag = CGEventGetIntegerValueField(event, kCGEventSourceUserData);
        if (tag == ADS_EVENT_TAG) return event;
        uint32_t raw_flags = (uint32_t)CGEventGetFlags(event);
        int mods = 0;
        if (raw_flags & kCGEventFlagMaskShift) mods |= ADS_MOD_SHIFT;
        if (raw_flags & kCGEventFlagMaskAlternate) mods |= ADS_MOD_OPTION;
        if (raw_flags & kCGEventFlagMaskControl) mods |= ADS_MOD_CONTROL;
        if (raw_flags & kCGEventFlagMaskCommand) mods |= ADS_MOD_COMMAND;

        int match = 0;
        if (ads_key_is_desktop(keycode) && (mods == ADS_MOD_OPTION || mods == (ADS_MOD_OPTION | ADS_MOD_SHIFT) || mods == (ADS_MOD_OPTION | ADS_MOD_CONTROL))) match = 1;
        if (ads_key_is_resize(keycode) && mods == ADS_MOD_OPTION) match = 1;
        if (ads_key_is_arrow(keycode) && mods == (ADS_MOD_OPTION | ADS_MOD_SHIFT)) match = 1;
        if (!match) return event;

        g_swallowed[keycode] = true;
        int repeat = (int)CGEventGetIntegerValueField(event, kCGKeyboardEventAutorepeat);
        if (!repeat) {
            ads_event_enqueue((uint64_t)keycode | ((uint64_t)(uint32_t)mods << 16));
        }
        return NULL;
    }
    if (type == kCGEventKeyUp) {
        if (g_swallowed[keycode]) {
            g_swallowed[keycode] = false;
            return NULL;
        }
    }
    return event;
}

int32_t ads_tap_ensure(void) {
    if (g_event_tap && g_event_tap_source) {
        if (!CGEventTapIsEnabled(g_event_tap)) CGEventTapEnable(g_event_tap, true);
        return 1;
    }
    if (ads_ax_scope() != 2) return 0;
    CGEventMask mask = CGEventMaskBit(kCGEventKeyDown) | CGEventMaskBit(kCGEventKeyUp);
    g_event_tap = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap, kCGEventTapOptionDefault, mask, ads_tap_callback, NULL);
    if (!g_event_tap) return -1;
    g_event_tap_source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, g_event_tap, 0);
    if (!g_event_tap_source) {
        CFRelease(g_event_tap);
        g_event_tap = NULL;
        return -1;
    }
    CFRunLoopAddSource(CFRunLoopGetMain(), g_event_tap_source, kCFRunLoopCommonModes);
    CGEventTapEnable(g_event_tap, true);
    return 1;
}

#pragma mark - Status item

static id g_controller = nil;
static volatile int32_t g_should_quit = 0;

@interface ADSController : NSObject <NSMenuDelegate>
@property(nonatomic, strong) NSStatusItem *statusItem;
@property(nonatomic, strong) NSMenu *menu;
@property(nonatomic, strong) NSMenuItem *accessibilityItem;
@property(nonatomic, strong) NSMenuItem *shortcutsItem;
- (void)install;
@end

@implementation ADSController

- (void)install {
    self.statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSSquareStatusItemLength];
    NSImage *image = [NSImage imageWithSystemSymbolName:@"rectangle.split.3x1" accessibilityDescription:@"Augmented Desktop Switcher"];
    if (!image) image = [NSImage imageWithSystemSymbolName:@"square.grid.2x2" accessibilityDescription:@"Augmented Desktop Switcher"];
    if (image) {
        image.template = YES;
        self.statusItem.button.image = image;
    } else {
        self.statusItem.button.title = @"⌥";
    }
    self.statusItem.button.toolTip = @"Augmented Desktop Switcher";

    self.menu = [[NSMenu alloc] initWithTitle:@"Augmented Desktop Switcher"];
    self.menu.delegate = self;
    self.menu.autoenablesItems = NO;

    self.accessibilityItem = [[NSMenuItem alloc] initWithTitle:@"Accessibilité…" action:nil keyEquivalent:@""];
    self.accessibilityItem.enabled = NO;
    [self.menu addItem:self.accessibilityItem];

    self.shortcutsItem = [[NSMenuItem alloc] initWithTitle:@"Raccourcis Mission Control…" action:nil keyEquivalent:@""];
    self.shortcutsItem.enabled = NO;
    [self.menu addItem:self.shortcutsItem];

    [self.menu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *showGuide = [[NSMenuItem alloc] initWithTitle:@"Comment autoriser l’app…" action:@selector(showGuide:) keyEquivalent:@""];
    showGuide.target = self;
    showGuide.enabled = YES;
    [self.menu addItem:showGuide];

    NSMenuItem *openAccessibility = [[NSMenuItem alloc] initWithTitle:@"Ouvrir Réglages d’autorisation…" action:@selector(openAccessibility:) keyEquivalent:@""];
    openAccessibility.target = self;
    openAccessibility.enabled = YES;
    [self.menu addItem:openAccessibility];

    NSMenuItem *openKeyboard = [[NSMenuItem alloc] initWithTitle:@"Ouvrir Réglages clavier (Mission Control)…" action:@selector(openKeyboard:) keyEquivalent:@""];
    openKeyboard.target = self;
    openKeyboard.enabled = YES;
    [self.menu addItem:openKeyboard];

    NSMenuItem *configure = [[NSMenuItem alloc] initWithTitle:@"Réactiver ⌃1…9 automatiquement" action:@selector(configureShortcuts:) keyEquivalent:@""];
    configure.target = self;
    configure.enabled = YES;
    [self.menu addItem:configure];

    [self.menu addItem:[NSMenuItem separatorItem]];

    NSArray<NSString *> *hints = @[
        @"⌥ (ou ⌥⇧) + rangée 1–9 : changer de bureau",
        @"⌥⌃ + rangée 1–9 : déplacer la fenêtre",
        @"⌥U ⌥I ⌥O ⌥P : redimensionner de 96 px",
        @"⌥⇧ + flèches : déplacer de 96 px",
    ];
    for (NSString *hint in hints) {
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:hint action:nil keyEquivalent:@""];
        item.enabled = NO;
        [self.menu addItem:item];
    }

    [self.menu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *quit = [[NSMenuItem alloc] initWithTitle:@"Quitter" action:@selector(quit:) keyEquivalent:@"q"];
    quit.target = self;
    quit.enabled = YES;
    [self.menu addItem:quit];

    self.statusItem.menu = self.menu;
    [self refreshStatus];
}

- (void)refreshStatus {
    int32_t scope = ads_ax_scope();
    if (scope == 2) {
        self.accessibilityItem.title = @"Contrôle des apps : complet";
    } else if (scope == 1) {
        self.accessibilityItem.title = @"Autorisation partielle — insuffisante";
    } else {
        self.accessibilityItem.title = @"Autorisation manquante";
    }
    int32_t direct = ads_desktop_shortcut_state(1);
    int32_t arrows = ads_arrows_state();
    if (direct == ADS_SHORTCUT_ENABLED) {
        self.shortcutsItem.title = @"Bascule directe : ⌃1…9 activés";
    } else if (arrows == ADS_SHORTCUT_ENABLED) {
        self.shortcutsItem.title = @"Bascule : ⌃1…9 non activés (⌃←/→ utilisé)";
    } else {
        self.shortcutsItem.title = @"Bascule : raccourcis Mission Control désactivés";
    }
}

- (void)menuNeedsUpdate:(NSMenu *)menu {
    (void)menu;
    [self refreshStatus];
}

- (void)showGuide:(id)sender {
    (void)sender;
    ads_ax_request_access();
    [self refreshStatus];
}

- (void)openAccessibility:(id)sender {
    (void)sender;
    ads_open_accessibility_settings();
}

- (void)openKeyboard:(id)sender {
    (void)sender;
    ads_open_keyboard_settings();
}

- (void)configureShortcuts:(id)sender {
    (void)sender;
    ads_configure_shortcuts();
    [self refreshStatus];
}

- (void)quit:(id)sender {
    (void)sender;
    g_should_quit = 1;
}

@end

int32_t ads_ui_init(void) {
    @autoreleasepool {
        if (g_controller) return 1;
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        [NSApp finishLaunching];
        ADSController *controller = [[ADSController alloc] init];
        [controller install];
        g_controller = controller;
    }
    return 1;
}

int32_t ads_should_quit(void) {
    return g_should_quit;
}

// Pumps AppKit events and the main run loop, returning the next packed
// hotkey event or 0 on timeout.
uint64_t ads_poll_event(int32_t timeout_ms) {
    if (timeout_ms < 0) timeout_ms = 0;
    double start = ads_now_ms();
    for (;;) {
        if (g_event_count > 0) return ads_event_dequeue();

        @autoreleasepool {
            NSApplication *app = [NSApplication sharedApplication];
            NSEvent *event = nil;
            int guard = 0;
            while ((event = [app nextEventMatchingMask:NSEventMaskAny untilDate:[NSDate distantPast] inMode:NSDefaultRunLoopMode dequeue:YES]) != nil) {
                [app sendEvent:event];
                if (++guard >= 64) break;
            }
        }
        if (g_event_count > 0) return ads_event_dequeue();

        double elapsed = ads_now_ms() - start;
        if (elapsed >= (double)timeout_ms) return 0;
        double remaining = ((double)timeout_ms - elapsed) / 1000.0;
        double slice = remaining < 0.02 ? remaining : 0.02;
        if (slice > 0) CFRunLoopRunInMode(kCFRunLoopDefaultMode, slice, false);
    }
}
