// tools/music/CTerminalSignal/include/TerminalSignalC.h
#ifndef MUSIC_TERMINAL_SIGNAL_C_H
#define MUSIC_TERMINAL_SIGNAL_C_H

#include <stddef.h>

/// Enter raw mode on STDIN_FILENO, switch STDOUT_FILENO to the alternate screen
/// with cursor hidden, and optionally enable SGR 1006 mouse tracking.
///
/// Signals (SIGINT, SIGTERM, SIGHUP) are masked across the transition, storage
/// is populated and async-signal-safe C handlers are installed BEFORE termios
/// or terminal modes are mutated, and tcgetattr/tcsetattr errors roll back cleanly.
/// Returns 1 on success, 0 on failure (or if already in raw mode).
int music_terminal_enter_raw_mode(int enable_mouse);

/// Restore original termios, disable mouse tracking (if enabled), show cursor,
/// leave alternate screen, and restore default signal dispositions.
/// Safe to call when not in raw mode (no-op).
void music_terminal_exit_raw_mode(void);

/// Pointer and byte count of the static cursor-show + alt-screen-off sequence
/// written by the async-signal-safe fatal signal handler.
const void *music_terminal_restore_bytes(size_t *out_count);

/// Pointer and byte count of the static SGR 1006 mouse-off sequence written by
/// the async-signal-safe fatal signal handler when mouse tracking was armed.
const void *music_terminal_mouse_off_bytes(size_t *out_count);

/// Non-zero while raw-mode terminal restoration is armed for fatal signals.
int music_terminal_restore_is_armed(void);

/// Non-zero while mouse-off restoration is armed for fatal signals.
int music_terminal_mouse_is_armed(void);

/// Non-zero when SIGWINCH has been observed since last cleared.
int music_terminal_is_resized(void);

/// Set or clear the SIGWINCH resized flag.
void music_terminal_set_resized(int value);

#endif /* MUSIC_TERMINAL_SIGNAL_C_H */
