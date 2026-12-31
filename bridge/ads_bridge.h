#ifndef ADS_BRIDGE_H
#define ADS_BRIDGE_H

#include <stdint.h>

// C ABI shared between the Objective-C platform bridge and the Blood core.

enum {
    ADS_OK = 0,
    ADS_ALREADY = 1,
    ADS_ERR_NOT_TRUSTED = 10,
    ADS_ERR_NO_WINDOW = 11,
    ADS_ERR_FULLSCREEN = 12,
    ADS_ERR_OUT_OF_RANGE = 13,
    ADS_ERR_MULTI_DISPLAY = 14,
    ADS_ERR_SHORTCUT_DISABLED = 15,
    ADS_ERR_UNSUPPORTED = 16,
    ADS_ERR_TIMEOUT = 17,
    ADS_ERR_FAILED = 18,
    ADS_ERR_NOT_SETTABLE = 19,
    ADS_ERR_WINDOW_NOT_MOVED = 20,
};

enum {
    ADS_WIN_FULLSCREEN = 1 << 0,
    ADS_WIN_CAN_MOVE = 1 << 1,
    ADS_WIN_CAN_RESIZE = 1 << 2,
};

// Hotkey event packing returned by ads_poll_event.
enum {
    ADS_MOD_SHIFT = 1 << 0,
    ADS_MOD_OPTION = 1 << 1,
    ADS_MOD_CONTROL = 1 << 2,
    ADS_MOD_COMMAND = 1 << 3,
};

enum {
    ADS_SYM_SKYLIGHT_READ = 1 << 0,
    ADS_SYM_HOTKEYS = 1 << 1,
    ADS_SYM_DOCK_DRAG = 1 << 2,
    ADS_SYM_SPACES_WINDOWS = 1 << 3,
    ADS_SYM_AX_WINDOW_ID = 1 << 4,
};

// Shortcut state returned by ads_desktop_shortcut_state / ads_arrows_state.
enum {
    ADS_SHORTCUT_UNAVAILABLE = 0,
    ADS_SHORTCUT_ENABLED = 1,
    ADS_SHORTCUT_DISABLED = 2,
};

// Acquires the per-user agent lock. Returns 1 when this process may run the
// agent, 0 when another instance already holds it.
int32_t ads_acquire_single_instance(void);

// Enables the Mission Control shortcuts the switcher relies on:
// Switch to Desktop 1–9 (Ctrl+1…9) and Move left/right a space (Ctrl+←/→).
// Updates the user preferences for persistence and enables them in the
// current session. Returns 1 when all are enabled, 0 when some could not be
// enabled, -1 when the private hotkey symbols are unavailable.
int32_t ads_configure_shortcuts(void);

#endif
