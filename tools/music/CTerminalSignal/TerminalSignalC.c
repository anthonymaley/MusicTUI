// tools/music/CTerminalSignal/TerminalSignalC.c
// Strictly async-signal-safe C signal handlers and raw-mode transition helpers.
// Kept in plain C (no Swift runtime exclusivity hooks, no allocations) so
// fatal-signal teardown (SIGINT/SIGTERM/SIGHUP) and SIGWINCH are provably safe.
#include "TerminalSignalC.h"

#include <errno.h>
#include <signal.h>
#include <string.h>
#include <termios.h>
#include <unistd.h>

static struct termios g_restore_termios;
static volatile sig_atomic_t g_restore_armed = 0;
static volatile sig_atomic_t g_mouse_armed = 0;
static volatile sig_atomic_t g_resized = 0;

static struct sigaction g_prev_sigint;
static struct sigaction g_prev_sigterm;
static struct sigaction g_prev_sighup;
static struct sigaction g_prev_sigwinch;
static int g_have_prev_sigint = 0;
static int g_have_prev_sigterm = 0;
static int g_have_prev_sighup = 0;
static int g_have_prev_sigwinch = 0;

static const char g_enter_base_bytes[] = "\x1b[?1049h\x1b[?25l";
static const char g_mouse_on_bytes[]   = "\x1b[?1000h\x1b[?1006h";
static const char g_mouse_off_bytes[]  = "\x1b[?1006l\x1b[?1000l";
static const char g_restore_bytes[]    = "\x1b[?25h\x1b[?1049l";

static void write_all_async_safe(int fd, const char *buf, size_t len) {
    size_t written = 0;
    while (written < len) {
        ssize_t n = write(fd, buf + written, len - written);
        if (n > 0) {
            written += (size_t)n;
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else {
            break;
        }
    }
}

static void music_fatal_signal_handler(int received) {
    int saved_errno = errno;
    if (g_restore_armed != 0) {
        (void)tcsetattr(STDIN_FILENO, TCSAFLUSH, &g_restore_termios);
        if (g_mouse_armed != 0) {
            write_all_async_safe(STDOUT_FILENO, g_mouse_off_bytes, sizeof(g_mouse_off_bytes) - 1);
        }
        write_all_async_safe(STDOUT_FILENO, g_restore_bytes, sizeof(g_restore_bytes) - 1);
    }
    errno = saved_errno;
    _exit(128 + received);
}

static void music_sigwinch_handler(int received) {
    (void)received;
    g_resized = 1;
}

static void make_fatal_sigset(sigset_t *set) {
    sigemptyset(set);
    sigaddset(set, SIGINT);
    sigaddset(set, SIGTERM);
    sigaddset(set, SIGHUP);
}

static void restore_saved_signal_dispositions(void) {
    if (g_have_prev_sigint) {
        (void)sigaction(SIGINT, &g_prev_sigint, NULL);
        g_have_prev_sigint = 0;
    }
    if (g_have_prev_sigterm) {
        (void)sigaction(SIGTERM, &g_prev_sigterm, NULL);
        g_have_prev_sigterm = 0;
    }
    if (g_have_prev_sighup) {
        (void)sigaction(SIGHUP, &g_prev_sighup, NULL);
        g_have_prev_sighup = 0;
    }
    if (g_have_prev_sigwinch) {
        (void)sigaction(SIGWINCH, &g_prev_sigwinch, NULL);
        g_have_prev_sigwinch = 0;
    }
}

int music_terminal_enter_raw_mode(int enable_mouse) {
    sigset_t block_set, old_set;
    make_fatal_sigset(&block_set);
    if (sigprocmask(SIG_BLOCK, &block_set, &old_set) != 0) {
        return 0;
    }

    if (g_restore_armed != 0) {
        (void)sigprocmask(SIG_SETMASK, &old_set, NULL);
        return 0;
    }

    struct termios orig;
    if (tcgetattr(STDIN_FILENO, &orig) != 0) {
        (void)sigprocmask(SIG_SETMASK, &old_set, NULL);
        return 0;
    }

    g_restore_termios = orig;
    g_mouse_armed = enable_mouse ? 1 : 0;
    g_restore_armed = 1;

    // Install signal handlers BEFORE mutating termios or terminal modes,
    // saving prior dispositions so rollback/exit never clobbers inherited masks.
    struct sigaction fatal_sa;
    memset(&fatal_sa, 0, sizeof(fatal_sa));
    fatal_sa.sa_handler = music_fatal_signal_handler;
    make_fatal_sigset(&fatal_sa.sa_mask);
    fatal_sa.sa_flags = 0;

    struct sigaction winch_sa;
    memset(&winch_sa, 0, sizeof(winch_sa));
    winch_sa.sa_handler = music_sigwinch_handler;
    sigemptyset(&winch_sa.sa_mask);
    winch_sa.sa_flags = SA_RESTART;

    if (sigaction(SIGINT, &fatal_sa, &g_prev_sigint) == 0) {
        g_have_prev_sigint = 1;
    } else {
        goto fail;
    }
    if (sigaction(SIGTERM, &fatal_sa, &g_prev_sigterm) == 0) {
        g_have_prev_sigterm = 1;
    } else {
        goto fail;
    }
    if (sigaction(SIGHUP, &fatal_sa, &g_prev_sighup) == 0) {
        g_have_prev_sighup = 1;
    } else {
        goto fail;
    }
    if (sigaction(SIGWINCH, &winch_sa, &g_prev_sigwinch) == 0) {
        g_have_prev_sigwinch = 1;
    } else {
        goto fail;
    }

    struct termios raw = orig;
    raw.c_lflag &= ~(tcflag_t)(ECHO | ICANON | ISIG);
    raw.c_cc[VMIN] = 1;
    raw.c_cc[VTIME] = 0;

    if (tcsetattr(STDIN_FILENO, TCSAFLUSH, &raw) != 0) {
        goto fail;
    }

    write_all_async_safe(STDOUT_FILENO, g_enter_base_bytes, sizeof(g_enter_base_bytes) - 1);
    if (enable_mouse) {
        write_all_async_safe(STDOUT_FILENO, g_mouse_on_bytes, sizeof(g_mouse_on_bytes) - 1);
    }

    (void)sigprocmask(SIG_SETMASK, &old_set, NULL);
    return 1;

fail:
    g_mouse_armed = 0;
    g_restore_armed = 0;
    restore_saved_signal_dispositions();
    (void)sigprocmask(SIG_SETMASK, &old_set, NULL);
    return 0;
}

void music_terminal_exit_raw_mode(void) {
    sigset_t block_set, old_set;
    make_fatal_sigset(&block_set);
    (void)sigprocmask(SIG_BLOCK, &block_set, &old_set);

    if (g_restore_armed != 0) {
        int had_mouse = g_mouse_armed != 0;
        (void)tcsetattr(STDIN_FILENO, TCSAFLUSH, &g_restore_termios);
        if (had_mouse) {
            write_all_async_safe(STDOUT_FILENO, g_mouse_off_bytes, sizeof(g_mouse_off_bytes) - 1);
        }
        write_all_async_safe(STDOUT_FILENO, g_restore_bytes, sizeof(g_restore_bytes) - 1);
        g_mouse_armed = 0;
        g_restore_armed = 0;
        restore_saved_signal_dispositions();
    }

    (void)sigprocmask(SIG_SETMASK, &old_set, NULL);
}

const void *music_terminal_restore_bytes(size_t *out_count) {
    if (out_count) {
        *out_count = sizeof(g_restore_bytes) - 1;
    }
    return g_restore_bytes;
}

const void *music_terminal_mouse_off_bytes(size_t *out_count) {
    if (out_count) {
        *out_count = sizeof(g_mouse_off_bytes) - 1;
    }
    return g_mouse_off_bytes;
}

int music_terminal_restore_is_armed(void) {
    return g_restore_armed != 0 ? 1 : 0;
}

int music_terminal_mouse_is_armed(void) {
    return g_mouse_armed != 0 ? 1 : 0;
}

int music_terminal_is_resized(void) {
    return g_resized != 0 ? 1 : 0;
}

void music_terminal_set_resized(int value) {
    g_resized = value ? 1 : 0;
}
