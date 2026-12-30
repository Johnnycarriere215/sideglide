/*
 * Sideglide test probe for the loopback input test (not installed for users).
 *
 *   sg_input_probe source
 *     Creates a uinput device named "Sideglide Test Source" and reads commands
 *     from stdin, one per line:
 *       move <dx> <dy>       relative mouse motion
 *       key <code> <value>   key press/release (evdev code)
 *       button <code> <1|0>  mouse button press/release
 *       wheel <value>        vertical wheel
 *     Prints "ready" after creating the device.
 *
 *   sg_input_probe watch <seconds>
 *     Opens every /dev/input/event* named "Sideglide Virtual Input" and prints
 *     received events as "EVENT <type> <code> <value>" (SYN/MSC skipped).
 */
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/input.h>
#include <linux/uinput.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

static void emit(int fd, int type, int code, int value) {
    struct input_event ev;
    memset(&ev, 0, sizeof(ev));
    ev.type = (unsigned short)type;
    ev.code = (unsigned short)code;
    ev.value = value;
    if (write(fd, &ev, sizeof(ev)) != (ssize_t)sizeof(ev)) perror("write");
}

static void syn(int fd) { emit(fd, EV_SYN, SYN_REPORT, 0); }

static int cmd_source(void) {
    /* Read one command per line at a time; buffered stdio would drain queued
     * lines in a burst and overflow the small kernel evdev queue. */
    setvbuf(stdin, NULL, _IONBF, 0);
    int fd = open("/dev/uinput", O_WRONLY | O_NONBLOCK);
    if (fd < 0) { perror("/dev/uinput"); return 1; }
    ioctl(fd, UI_SET_EVBIT, EV_KEY);
    ioctl(fd, UI_SET_EVBIT, EV_REL);
    ioctl(fd, UI_SET_EVBIT, EV_SYN);
    for (int k = 0; k <= KEY_MAX; k++) {
        if (k <= BTN_TASK || (k >= KEY_ESC && k <= KEY_MICMUTE)) ioctl(fd, UI_SET_KEYBIT, k);
    }
    ioctl(fd, UI_SET_RELBIT, REL_X);
    ioctl(fd, UI_SET_RELBIT, REL_Y);
    ioctl(fd, UI_SET_RELBIT, REL_WHEEL);
    ioctl(fd, UI_SET_RELBIT, REL_HWHEEL);
    struct uinput_user_dev dev;
    memset(&dev, 0, sizeof(dev));
    snprintf(dev.name, UINPUT_MAX_NAME_SIZE, "Sideglide Test Source");
    dev.id.bustype = BUS_USB;
    dev.id.vendor = 0x5347;
    dev.id.product = 0x0002;
    dev.id.version = 1;
    if (write(fd, &dev, sizeof(dev)) != (ssize_t)sizeof(dev) || ioctl(fd, UI_DEV_CREATE) < 0) {
        perror("uinput create");
        close(fd);
        return 1;
    }
    printf("ready\n");
    fflush(stdout);
    usleep(150000);
    char line[256];
    while (fgets(line, sizeof(line), stdin)) {
        char verb[32];
        int a = 0, b = 0;
        if (sscanf(line, "%31s %d %d", verb, &a, &b) < 2) continue;
        if (strcmp(verb, "move") == 0) {
            emit(fd, EV_REL, REL_X, a);
            emit(fd, EV_REL, REL_Y, b);
            syn(fd);
        } else if (strcmp(verb, "key") == 0) {
            emit(fd, EV_KEY, a, b);
            syn(fd);
        } else if (strcmp(verb, "button") == 0) {
            emit(fd, EV_KEY, a, b);
            syn(fd);
        } else if (strcmp(verb, "wheel") == 0) {
            emit(fd, EV_REL, REL_WHEEL, a);
            syn(fd);
        }
        fflush(stdout);
    }
    ioctl(fd, UI_DEV_DESTROY);
    close(fd);
    return 0;
}

static int cmd_watch(int seconds) {
    int fds[64];
    char names[64][32];
    int n = 0;
    DIR *d = opendir("/dev/input");
    if (!d) { perror("/dev/input"); return 1; }
    struct dirent *de;
    while ((de = readdir(d)) != NULL && n < 64) {
        if (strncmp(de->d_name, "event", 5) != 0) continue;
        char path[300];
        snprintf(path, sizeof(path), "/dev/input/%s", de->d_name);
        int fd = open(path, O_RDONLY | O_NONBLOCK);
        if (fd < 0) continue;
        char name[128];
        memset(name, 0, sizeof(name));
        if (ioctl(fd, EVIOCGNAME(sizeof(name) - 1), name) < 0) { close(fd); continue; }
        if (strcmp(name, "Sideglide Virtual Input") != 0) { close(fd); continue; }
        fds[n] = fd;
        snprintf(names[n], sizeof(names[n]), "%s", de->d_name);
        printf("WATCH %s %s\n", de->d_name, name);
        n++;
    }
    closedir(d);
    fflush(stdout);
    struct timespec start;
    clock_gettime(CLOCK_MONOTONIC, &start);
    for (;;) {
        struct timespec now;
        clock_gettime(CLOCK_MONOTONIC, &now);
        long elapsed_ms = (now.tv_sec - start.tv_sec) * 1000L + (now.tv_nsec - start.tv_nsec) / 1000000L;
        if (elapsed_ms >= (long)seconds * 1000L) break;
        struct pollfd p[64];
        for (int i = 0; i < n; i++) { p[i].fd = fds[i]; p[i].events = POLLIN; p[i].revents = 0; }
        if (n == 0) { usleep(50000); continue; }
        int pr = poll(p, (nfds_t)n, 100);
        if (pr <= 0) continue;
        for (int i = 0; i < n; i++) {
            if (!(p[i].revents & POLLIN)) continue;
            struct input_event ev;
            while (read(fds[i], &ev, sizeof(ev)) == (ssize_t)sizeof(ev)) {
                if (ev.type == EV_SYN || ev.type == EV_MSC) continue;
                printf("EVENT %u %u %d\n", ev.type, ev.code, ev.value);
                fflush(stdout);
            }
        }
    }
    for (int i = 0; i < n; i++) close(fds[i]);
    return 0;
}

int main(int argc, char **argv) {
    if (argc >= 2 && strcmp(argv[1], "source") == 0) return cmd_source();
    if (argc >= 3 && strcmp(argv[1], "watch") == 0) return cmd_watch(atoi(argv[2]));
    fprintf(stderr, "usage: %s source | watch <seconds>\n", argv[0]);
    return 2;
}
