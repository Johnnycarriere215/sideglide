/*
 * Sideglide input helper: evdev capture and uinput injection (compositor independent).
 *
 * This file contains no forwarding logic. It only:
 *   - opens readable /dev/input/event* devices and reports raw events with a kind tag
 *     (1 = pointer device, 2 = keyboard device)
 *   - grabs/ungrabs those devices while the pointer is on another computer
 *   - creates one virtual uinput device and emits relative motion, buttons and keys
 *
 * Permissions: the daemon user needs read access on /dev/input/event* (usually the
 * `input` group or a udev rule) and write access on /dev/uinput (usually a udev rule
 * giving the seat user an ACL). Without them capture/injection report failure and
 * the daemon keeps working for management, pairing and status.
 */
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/input.h>
#include <linux/uinput.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

#define SG_MAX_DEV 64
#define SG_VIRTUAL_NAME "Sideglide Virtual Input"

typedef struct {
    int fd;
    int kind; /* 1 pointer, 2 keyboard */
    int grabbed;
} sg_dev;

static sg_dev g_devs[SG_MAX_DEV];
static int g_ndev = 0;
static int g_virt_fd = -1;
static int g_virt_ready = 0;

static int has_bit(const unsigned long *bits, int bit) {
    return (bits[bit / (8 * (int)sizeof(unsigned long))] >> (bit % (8 * (int)sizeof(unsigned long)))) & 1UL;
}

static int test_bit_array(int fd, int evbit, int bit) {
    unsigned long bits[(KEY_MAX / (8 * sizeof(unsigned long))) + 2];
    memset(bits, 0, sizeof(bits));
    int max = bit > 0 ? bit : 0;
    if (ioctl(fd, EVIOCGBIT(evbit, sizeof(bits)), bits) < 0) return 0;
    (void)max;
    return has_bit(bits, bit);
}

static void classify_device(int fd, int *kind_out) {
    unsigned long evbits[8];
    memset(evbits, 0, sizeof(evbits));
    if (ioctl(fd, EVIOCGBIT(0, sizeof(evbits)), evbits) < 0) {
        *kind_out = 0;
        return;
    }
    int rel = has_bit(evbits, EV_REL);
    int key = has_bit(evbits, EV_KEY);
    /* A mouse has relative axes (or BTN_LEFT without keyboard keys). */
    if (rel) {
        *kind_out = 1;
        return;
    }
    if (key) {
        if (test_bit_array(fd, EV_KEY, BTN_LEFT) && !test_bit_array(fd, EV_KEY, KEY_A)) {
            *kind_out = 1;
            return;
        }
        if (test_bit_array(fd, EV_KEY, KEY_A) || test_bit_array(fd, EV_KEY, KEY_ENTER) || test_bit_array(fd, EV_KEY, KEY_SPACE)) {
            *kind_out = 2;
            return;
        }
        *kind_out = 1;
        return;
    }
    *kind_out = 0;
}

int sg_input_status(void) {
    int st = 0;
    if (g_ndev > 0) st |= 1;
    if (g_virt_ready) st |= 2;
    return st;
}

/* Opens every readable input device that looks like a pointer or keyboard. Returns device count, or -1. */
int sg_input_open_capture(void) {
    if (g_ndev > 0) return g_ndev;
    DIR *d = opendir("/dev/input");
    if (!d) return -1;
    struct dirent *de;
    while ((de = readdir(d)) != NULL && g_ndev < SG_MAX_DEV) {
        if (strncmp(de->d_name, "event", 5) != 0) continue;
        char path[300];
        snprintf(path, sizeof(path), "/dev/input/%s", de->d_name);
        int fd = open(path, O_RDONLY | O_NONBLOCK);
        if (fd < 0) continue;
        char name[128];
        memset(name, 0, sizeof(name));
        if (ioctl(fd, EVIOCGNAME(sizeof(name) - 1), name) < 0) name[0] = '\0';
        if (strstr(name, SG_VIRTUAL_NAME)) {
            close(fd);
            continue;
        }
        /* Test hook: one daemon can ignore a named test source device. */
        const char *ignore = getenv("SIDEGLIDE_IGNORE_INPUT");
        if (ignore && ignore[0] && strstr(name, ignore)) {
            close(fd);
            continue;
        }
        int kind = 0;
        classify_device(fd, &kind);
        if (kind == 0) {
            close(fd);
            continue;
        }
        g_devs[g_ndev].fd = fd;
        g_devs[g_ndev].kind = kind;
        g_devs[g_ndev].grabbed = 0;
        g_ndev++;
    }
    closedir(d);
    return g_ndev > 0 ? g_ndev : -1;
}

void sg_input_grab(int on) {
    for (int i = 0; i < g_ndev; i++) {
        if (on && !g_devs[i].grabbed) {
            if (ioctl(g_devs[i].fd, EVIOCGRAB, (void *)1) == 0) g_devs[i].grabbed = 1;
        } else if (!on && g_devs[i].grabbed) {
            ioctl(g_devs[i].fd, EVIOCGRAB, (void *)0);
            g_devs[i].grabbed = 0;
        }
    }
}

/* Must match sideglide.native.RawInput in native.blood. */
typedef struct {
    uint16_t etype;
    uint16_t code;
    int32_t value;
    uint8_t kind;
} sg_raw_input;

/* Poll one raw event. Returns 1 and fills `out`, 0 on timeout, -1 on error.
 * kind: 1 pointer (motion/button/wheel), 2 keyboard. `etype` is the evdev type. */
int sg_input_poll(int timeout_ms, sg_raw_input *out) {
    if (g_ndev == 0 || !out) return 0;
    struct pollfd p[SG_MAX_DEV];
    for (int i = 0; i < g_ndev; i++) {
        p[i].fd = g_devs[i].fd;
        p[i].events = POLLIN;
        p[i].revents = 0;
    }
    int pr = poll(p, (nfds_t)g_ndev, timeout_ms);
    if (pr <= 0) return 0;
    for (int i = 0; i < g_ndev; i++) {
        if (!(p[i].revents & POLLIN)) continue;
        struct input_event ev;
        ssize_t r = read(g_devs[i].fd, &ev, sizeof(ev));
        if (r != (ssize_t)sizeof(ev)) continue;
        if (ev.type == EV_SYN || ev.type == EV_MSC || ev.type == EV_LED || ev.type == EV_REP) continue;
        if (ev.type != EV_REL && ev.type != EV_KEY && ev.type != EV_ABS) continue;
        if (ev.type == EV_REL && ev.code != REL_X && ev.code != REL_Y && ev.code != REL_WHEEL &&
            ev.code != REL_HWHEEL && ev.code != REL_WHEEL_HI_RES && ev.code != REL_HWHEEL_HI_RES)
            continue;
        if (ev.type == EV_ABS) continue; /* absolute tablets need compositor mapping; not forwarded */
        if (ev.type == EV_KEY && ev.code >= BTN_MISC && ev.code <= BTN_TASK &&
            ev.code != BTN_LEFT && ev.code != BTN_RIGHT && ev.code != BTN_MIDDLE &&
            ev.code != BTN_SIDE && ev.code != BTN_EXTRA && ev.code != BTN_FORWARD && ev.code != BTN_BACK)
            continue; /* ignore joystick/touchpad gesture buttons we do not forward */
        out->etype = ev.type;
        out->code = ev.code;
        out->value = ev.value;
        out->kind = (uint8_t)g_devs[i].kind;
        if (ev.type == EV_REL) out->kind = 1;
        if (ev.type == EV_KEY && ev.code >= BTN_MISC) out->kind = 1;
        return 1;
    }
    return 0;
}

void sg_input_close_capture(void) {
    sg_input_grab(0);
    for (int i = 0; i < g_ndev; i++) {
        if (g_devs[i].fd >= 0) close(g_devs[i].fd);
        g_devs[i].fd = -1;
    }
    g_ndev = 0;
}

/* Create the virtual uinput pointer/keyboard device. 0 ok, -1 error. */
int sg_input_open_virtual(void) {
    if (g_virt_ready) return 0;
    int fd = open("/dev/uinput", O_WRONLY | O_NONBLOCK);
    if (fd < 0) return -1;
    if (ioctl(fd, UI_SET_EVBIT, EV_KEY) < 0 || ioctl(fd, UI_SET_EVBIT, EV_REL) < 0 ||
        ioctl(fd, UI_SET_EVBIT, EV_SYN) < 0) {
        close(fd);
        return -1;
    }
    for (int k = 0; k <= KEY_MAX; k++) {
        if (k <= BTN_TASK || (k >= KEY_ESC && k <= KEY_MICMUTE)) ioctl(fd, UI_SET_KEYBIT, k);
    }
    ioctl(fd, UI_SET_RELBIT, REL_X);
    ioctl(fd, UI_SET_RELBIT, REL_Y);
    ioctl(fd, UI_SET_RELBIT, REL_WHEEL);
    ioctl(fd, UI_SET_RELBIT, REL_HWHEEL);
    struct uinput_user_dev uidev;
    memset(&uidev, 0, sizeof(uidev));
    snprintf(uidev.name, UINPUT_MAX_NAME_SIZE, "%s", SG_VIRTUAL_NAME);
    uidev.id.bustype = BUS_USB;
    uidev.id.vendor = 0x5347;
    uidev.id.product = 0x0001;
    uidev.id.version = 1;
    if (write(fd, &uidev, sizeof(uidev)) != (ssize_t)sizeof(uidev) || ioctl(fd, UI_DEV_CREATE) < 0) {
        close(fd);
        return -1;
    }
    g_virt_fd = fd;
    g_virt_ready = 1;
    return 0;
}

static void emit_raw(uint16_t type, uint16_t code, int32_t value) {
    struct input_event ev;
    memset(&ev, 0, sizeof(ev));
    ev.type = type;
    ev.code = code;
    ev.value = value;
    if (g_virt_fd >= 0) {
        ssize_t r = write(g_virt_fd, &ev, sizeof(ev));
        (void)r;
    }
}

static void emit_syn(void) {
    emit_raw(EV_SYN, SYN_REPORT, 0);
}

/* kind: 0 pointer motion (code 0=REL_X, 1=REL_Y), 1 button, 2 key, 3 scroll (0=vertical, 1=horizontal). */
int sg_input_emit(uint8_t kind, uint16_t code, int32_t value) {
    if (!g_virt_ready) return -1;
    if (kind == 0) {
        uint16_t rel = code == 0 ? REL_X : REL_Y;
        emit_raw(EV_REL, rel, value);
    } else if (kind == 1) {
        emit_raw(EV_KEY, code, value);
    } else if (kind == 2) {
        emit_raw(EV_KEY, code, value);
    } else if (kind == 3) {
        uint16_t rel = code == 0 ? REL_WHEEL : REL_HWHEEL;
        emit_raw(EV_REL, rel, value);
    } else {
        return -1;
    }
    emit_syn();
    return 0;
}

void sg_input_close_virtual(void) {
    if (g_virt_fd >= 0) {
        ioctl(g_virt_fd, UI_DEV_DESTROY);
        close(g_virt_fd);
    }
    g_virt_fd = -1;
    g_virt_ready = 0;
}

/* Try to place the remote cursor at (x, y) using the running compositor's own tool.
 * Returns 0 if a command succeeded, -1 otherwise. Relative motion still works after -1. */
int sg_input_warp(int x, int y) {
    /* Test hook: relative motion still works when cursor warping is disabled. */
    const char *no_warp = getenv("SIDEGLIDE_NO_WARP");
    if (no_warp && no_warp[0] == '1') return -1;
    char cmd[256];
    const char *session = getenv("XDG_SESSION_TYPE");
    const char *hypr = getenv("HYPRLAND_INSTANCE_SIGNATURE");
    const char *sway = getenv("SWAYSOCK");
    if (hypr && hypr[0] && access("/usr/bin/hyprctl", X_OK) == 0) {
        snprintf(cmd, sizeof(cmd), "hyprctl dispatch movecursor %d %d >/dev/null 2>&1", x, y);
        return system(cmd) == 0 ? 0 : -1;
    }
    if (sway && sway[0] && access("/usr/bin/swaymsg", X_OK) == 0) {
        snprintf(cmd, sizeof(cmd), "swaymsg seat - cursor set %d %d >/dev/null 2>&1", x, y);
        return system(cmd) == 0 ? 0 : -1;
    }
    if (session && strcmp(session, "x11") == 0 && access("/usr/bin/xdotool", X_OK) == 0) {
        snprintf(cmd, sizeof(cmd), "xdotool mousemove %d %d >/dev/null 2>&1", x, y);
        return system(cmd) == 0 ? 0 : -1;
    }
    return -1;
}
