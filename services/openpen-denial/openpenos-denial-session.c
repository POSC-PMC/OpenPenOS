// SPDX-License-Identifier: MIT
/*
 * openpenos-denial-session - Lightweight systemd session supervisor for Denial
 * on OpenPenOS (Youdao P5 / X3S, Linux 6.1 + mainline Panfrost/VOP2).
 *
 * Responsibilities:
 *  1. Performs DENIAL_SESSION_READY / DENIAL_SESSION_RELEASED startup handshake.
 *  2. Grabs hardware KEY_POWER evdev once active and forwards 1/0 press/release
 *     bytes over DENIAL_PEN_POWER_FD so deniald handles short-press DPMS blanking
 *     and 500ms-hold Power Menu natively.
 *  3. Passively monitors side function keys (without EVIOCGRAB, preserving normal
 *     Wayland/libinput delivery): holding a side button for 2.5s (or pressing
 *     KEY_HOME) switches back to OpenFalcon desktop cleanly.
 *  4. Restores panel backlight and tears down the session process group on exit.
 */

#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <glob.h>
#include <limits.h>
#include <linux/input.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/utsname.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define MAX_SIDE_FDS 8
#define SIDE_HOLD_SWITCH_MS 2500LL
#define STARTUP_TIMEOUT_MS  45000LL

static volatile sig_atomic_t g_stopping = 0;

static void on_stop_signal(int sig) {
    (void)sig;
    g_stopping = 1;
}

static int64_t now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000LL + (int64_t)(ts.tv_nsec / 1000000LL);
}

static int read_int_file(const char *path, int fallback) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return fallback;
    char buf[64] = {0};
    ssize_t n = read(fd, buf, sizeof(buf) - 1);
    close(fd);
    if (n <= 0) return fallback;
    return atoi(buf);
}

static void write_str_file(const char *path, const char *val) {
    int fd = open(path, O_WRONLY | O_CLOEXEC);
    if (fd < 0) return;
    (void)write(fd, val, strlen(val));
    close(fd);
}

static void find_backlight(char out[PATH_MAX]) {
    out[0] = '\0';
    const char *env = getenv("DENIAL_BACKLIGHT");
    if (env && env[0] == '/' && access(env, F_OK) == 0) {
        snprintf(out, PATH_MAX, "%s", env);
        return;
    }
    if (access("/sys/class/backlight/backlight/brightness", F_OK) == 0) {
        snprintf(out, PATH_MAX, "/sys/class/backlight/backlight");
        return;
    }
    glob_t g = {0};
    if (glob("/sys/class/backlight/*", 0, NULL, &g) == 0 && g.gl_pathc > 0) {
        snprintf(out, PATH_MAX, "%s", g.gl_pathv[0]);
    }
    globfree(&g);
}

static void restore_backlight(const char *bl_dir, int brightness) {
    if (!bl_dir || !bl_dir[0]) return;
    if (access("/run/denial-poweroff", F_OK) == 0) return;
    char path[PATH_MAX];
    snprintf(path, sizeof(path), "%s/bl_power", bl_dir);
    write_str_file(path, "0\n");
    snprintf(path, sizeof(path), "%s/brightness", bl_dir);
    char val[32];
    snprintf(val, sizeof(val), "%d\n", brightness > 15 ? brightness : 80);
    write_str_file(path, val);
}

static int test_bit(unsigned bit, const unsigned char *arr, size_t bytes) {
    size_t idx = bit / 8;
    if (idx >= bytes) return 0;
    return (arr[idx] & (1U << (bit % 8))) != 0;
}

static int is_side_switch_key(unsigned code) {
    return code == KEY_VOLUMEUP || code == KEY_VOLUMEDOWN ||
           code == KEY_BACK || code == KEY_ESC;
}

static void discover_buttons(int *power_fd_out, int side_fds[MAX_SIDE_FDS], int *side_count_out) {
    *power_fd_out = -1;
    *side_count_out = 0;

    const char *override_pwr = getenv("DENIAL_POWER_DEVICE");
    if (override_pwr && override_pwr[0]) {
        int fd = open(override_pwr, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
        if (fd >= 0) *power_fd_out = fd;
    }

    DIR *dir = opendir("/dev/input");
    if (!dir) return;
    struct dirent *de;
    while ((de = readdir(dir)) != NULL) {
        if (strncmp(de->d_name, "event", 5) != 0) continue;
        char path[PATH_MAX];
        snprintf(path, sizeof(path), "/dev/input/%s", de->d_name);
        int fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
        if (fd < 0) continue;

        unsigned char evbits[(EV_MAX + 8) / 8] = {0};
        unsigned char keybits[(KEY_MAX + 8) / 8] = {0};
        if (ioctl(fd, EVIOCGBIT(0, sizeof(evbits)), evbits) < 0 ||
            !test_bit(EV_KEY, evbits, sizeof(evbits)) ||
            test_bit(EV_ABS, evbits, sizeof(evbits)) ||
            ioctl(fd, EVIOCGBIT(EV_KEY, sizeof(keybits)), keybits) < 0) {
            close(fd);
            continue;
        }

        /* Skip pen-tip micro-switch (KEY_F13 / KEY_F14) */
        if (test_bit(KEY_F13, keybits, sizeof(keybits)) ||
            test_bit(KEY_F14, keybits, sizeof(keybits))) {
            close(fd);
            continue;
        }

        if (*power_fd_out < 0 && test_bit(KEY_POWER, keybits, sizeof(keybits))) {
            *power_fd_out = fd;
            continue;
        }

        if (*side_count_out < MAX_SIDE_FDS &&
            (test_bit(KEY_HOME, keybits, sizeof(keybits)) ||
             test_bit(KEY_VOLUMEUP, keybits, sizeof(keybits)) ||
             test_bit(KEY_VOLUMEDOWN, keybits, sizeof(keybits)) ||
             test_bit(KEY_BACK, keybits, sizeof(keybits)) ||
             test_bit(KEY_ESC, keybits, sizeof(keybits)))) {
            side_fds[(*side_count_out)++] = fd;
            continue;
        }

        close(fd);
    }
    closedir(dir);
}

static void trigger_switch_openfalcon(void) {
    fprintf(stderr, "OPENPENOS_DENIAL_SWITCH_OPENFALCON\n");
    pid_t pid = fork();
    if (pid == 0) {
        setsid();
        execl("/usr/local/sbin/openpenos-desktop", "openpenos-desktop",
              "switch", "openfalcon", (char *)NULL);
        _exit(127);
    }
}

static void stop_runner_group(pid_t runner_pid) {
    if (runner_pid <= 1) return;
    kill(-runner_pid, SIGCONT);
    kill(-runner_pid, SIGTERM);
    int64_t deadline = now_ms() + 5000LL;
    while (now_ms() < deadline) {
        int st = 0;
        pid_t r = waitpid(runner_pid, &st, WNOHANG);
        if (r == runner_pid || (r < 0 && errno == ECHILD)) {
            runner_pid = -1;
            break;
        }
        if (kill(-runner_pid, 0) != 0 && errno == ESRCH) break;
        usleep(20000);
    }
    if (runner_pid > 1) {
        kill(-runner_pid, SIGKILL);
    }
}

int main(int argc, char **argv) {
    setvbuf(stderr, NULL, _IONBF, 0);
    if (argc < 2) {
        fprintf(stderr, "usage: openpenos-denial-session <command> [args...]\n");
        return 2;
    }

    struct utsname uts = {0};
    if (uname(&uts) != 0 || strcmp(uts.machine, "aarch64") != 0 || geteuid() != 0) {
        fprintf(stderr, "OPENPENOS_DENIAL_FATAL requires root on aarch64\n");
        return 92;
    }

    unlink("/run/denial-poweroff");

    char bl_dir[PATH_MAX];
    find_backlight(bl_dir);
    int saved_brightness = 80;
    if (bl_dir[0]) {
        char bpath[PATH_MAX];
        snprintf(bpath, sizeof(bpath), "%s/brightness", bl_dir);
        int cur = read_int_file(bpath, 80);
        saved_brightness = cur >= 15 ? cur : 80;
        restore_backlight(bl_dir, saved_brightness);
    }

    int power_fd = -1;
    int side_fds[MAX_SIDE_FDS];
    int side_count = 0;
    discover_buttons(&power_fd, side_fds, &side_count);

    char session_dir[] = "/run/denial-session-XXXXXX";
    if (!mkdtemp(session_dir)) {
        perror("mkdtemp /run/denial-session");
        return 96;
    }
    char ready_path[PATH_MAX], released_path[PATH_MAX];
    snprintf(ready_path, sizeof(ready_path), "%s/ready", session_dir);
    snprintf(released_path, sizeof(released_path), "%s/released", session_dir);
    setenv("DENIAL_SESSION_READY", ready_path, 1);
    setenv("DENIAL_SESSION_RELEASED", released_path, 1);

    int power_pipe[2];
    if (pipe2(power_pipe, O_CLOEXEC | O_NONBLOCK) != 0) {
        perror("pipe2");
        rmdir(session_dir);
        return 96;
    }

    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_stop_signal;
    sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGINT, &sa, NULL);
    signal(SIGPIPE, SIG_IGN);

    pid_t runner_pid = fork();
    if (runner_pid < 0) {
        perror("fork");
        close(power_pipe[0]);
        close(power_pipe[1]);
        rmdir(session_dir);
        return 97;
    }
    if (runner_pid == 0) {
        close(power_pipe[1]);
        if (power_fd >= 0) close(power_fd);
        for (int i = 0; i < side_count; i++) close(side_fds[i]);

        /* Clear FD_CLOEXEC on read end so deniald inherits DENIAL_PEN_POWER_FD */
        int flags = fcntl(power_pipe[0], F_GETFD);
        if (flags < 0 || fcntl(power_pipe[0], F_SETFD, flags & ~FD_CLOEXEC) < 0)
            _exit(126);
        char fd_str[32];
        snprintf(fd_str, sizeof(fd_str), "%d", power_pipe[0]);
        setenv("DENIAL_PEN_POWER_FD", fd_str, 1);

        setpgid(0, 0);
        signal(SIGTERM, SIG_DFL);
        signal(SIGINT, SIG_DFL);
        execv(argv[1], argv + 1);
        perror("execv");
        _exit(127);
    }

    close(power_pipe[0]);
    (void)setpgid(runner_pid, runner_pid);

    int active = 0;
    int power_grabbed = 0;
    int64_t start_deadline = now_ms() + STARTUP_TIMEOUT_MS;
    int64_t side_hold_since = 0;
    unsigned side_held_code = 0;
    int exit_status = 0;
    int runner_reaped = 0;

    while (!g_stopping) {
        int st = 0;
        pid_t w = waitpid(runner_pid, &st, WNOHANG);
        if (w == runner_pid || (w < 0 && errno == ECHILD)) {
            runner_reaped = 1;
            if (w == runner_pid) {
                exit_status = WIFEXITED(st) ? WEXITSTATUS(st) : (128 + WTERMSIG(st));
            }
            break;
        }

        if (!active) {
            if (access(ready_path, F_OK) == 0) {
                if (power_fd >= 0 && ioctl(power_fd, EVIOCGRAB, 1) == 0) {
                    power_grabbed = 1;
                }
                int rfd = open(released_path, O_CREAT | O_WRONLY | O_CLOEXEC, 0600);
                if (rfd < 0) break;
                close(rfd);
                active = 1;
                fprintf(stderr, "OPENPENOS_DENIAL_ACTIVE runner=%d power_fd=%d side_fds=%d\n",
                        (int)runner_pid, power_fd, side_count);
            } else if (now_ms() > start_deadline) {
                fprintf(stderr, "OPENPENOS_DENIAL_TIMEOUT waiting for session ready\n");
                exit_status = 98;
                break;
            }
        }

        int timeout_ms = active ? 500 : 50;
        if (side_hold_since > 0) {
            int64_t elapsed = now_ms() - side_hold_since;
            if (elapsed >= SIDE_HOLD_SWITCH_MS) {
                side_hold_since = 0;
                trigger_switch_openfalcon();
                g_stopping = 1;
                break;
            }
            int rem = (int)(SIDE_HOLD_SWITCH_MS - elapsed);
            if (rem < timeout_ms) timeout_ms = rem;
        }

        struct pollfd pfds[1 + MAX_SIDE_FDS];
        nfds_t nfds = 0;
        int pwr_idx = -1;
        if (power_fd >= 0) {
            pwr_idx = (int)nfds;
            pfds[nfds].fd = power_fd;
            pfds[nfds].events = POLLIN;
            pfds[nfds].revents = 0;
            nfds++;
        }
        int side_base = (int)nfds;
        for (int i = 0; i < side_count; i++) {
            pfds[nfds].fd = side_fds[i];
            pfds[nfds].events = POLLIN;
            pfds[nfds].revents = 0;
            nfds++;
        }

        int rc = poll(pfds, nfds, timeout_ms);
        if (rc < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (rc == 0) continue;

        if (pwr_idx >= 0 && (pfds[pwr_idx].revents & POLLIN)) {
            struct input_event ev;
            while (read(power_fd, &ev, sizeof(ev)) == (ssize_t)sizeof(ev)) {
                if (active && ev.type == EV_KEY && ev.code == KEY_POWER &&
                    (ev.value == 0 || ev.value == 1)) {
                    unsigned char b = (unsigned char)ev.value;
                    ssize_t s;
                    do {
                        s = write(power_pipe[1], &b, 1);
                    } while (s < 0 && errno == EINTR);
                }
            }
        }

        for (int i = 0; i < side_count; i++) {
            if (!(pfds[side_base + i].revents & POLLIN)) continue;
            struct input_event ev;
            while (read(side_fds[i], &ev, sizeof(ev)) == (ssize_t)sizeof(ev)) {
                if (ev.type != EV_KEY) continue;
                if (ev.code == KEY_HOME && ev.value == 0) {
                    trigger_switch_openfalcon();
                    g_stopping = 1;
                    break;
                }
                if (is_side_switch_key(ev.code)) {
                    if (ev.value == 1) {
                        side_held_code = ev.code;
                        side_hold_since = now_ms();
                    } else if (ev.value == 0 && side_held_code == ev.code) {
                        side_held_code = 0;
                        side_hold_since = 0;
                    }
                }
            }
        }
    }

    close(power_pipe[1]);
    if (power_grabbed && power_fd >= 0) {
        (void)ioctl(power_fd, EVIOCGRAB, 0);
    }
    if (power_fd >= 0) close(power_fd);
    for (int i = 0; i < side_count; i++) close(side_fds[i]);

    if (!runner_reaped) {
        stop_runner_group(runner_pid);
        int st = 0;
        while (waitpid(runner_pid, &st, 0) < 0 && errno == EINTR) {}
        if (!g_stopping && exit_status == 0) {
            exit_status = WIFEXITED(st) ? WEXITSTATUS(st) : (128 + WTERMSIG(st));
        }
    }

    restore_backlight(bl_dir, saved_brightness);
    unlink(ready_path);
    unlink(released_path);
    rmdir(session_dir);

    return g_stopping ? 0 : exit_status;
}
