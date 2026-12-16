// Own the Wayland selection until replaced.
// Supports offering image/gif + text/uri-list + text/plain fallback, or --url text-only mode.
#define _POSIX_C_SOURCE 200809L
#include "control.h"
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define MAX_TRANSFERS 16
#define TRANSFER_TIMEOUT_MS 6000
#define WRITE_BUDGET 65536

struct transfer {
    int fd;
    const char *data;
    size_t left;
    int64_t deadline_ms;
};

static struct wl_display *display;
static struct ext_data_control_manager_v1 *manager;
static struct wl_seat *seat;
static char gif[4000000];
static size_t size;
static int has_gif;
static const char *link_url;
static char uri_list[4200];
static size_t uri_list_len;
static struct transfer transfers[MAX_TRANSFERS];
static size_t transfer_count;
static int selection_done;

static int64_t monotonic_ms(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) return 0;
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static void close_transfer(size_t idx) {
    close(transfers[idx].fd);
    transfer_count--;
    if (idx < transfer_count) {
        transfers[idx] = transfers[transfer_count];
    }
}

static void reap_expired(int64_t now) {
    size_t i = 0;
    while (i < transfer_count) {
        if (now >= transfers[i].deadline_ms) {
            close_transfer(i);
        } else {
            i++;
        }
    }
}

// Write up to WRITE_BUDGET bytes nonblockingly.
// Returns 1 if data remains to be written, 0 if completed or failed.
static int step_transfer(struct transfer *t) {
    size_t written = 0;
    while (t->left > 0 && written < WRITE_BUDGET) {
        size_t chunk = t->left;
        if (chunk > WRITE_BUDGET - written) chunk = WRITE_BUDGET - written;
        ssize_t n = write(t->fd, t->data, chunk);
        if (n > 0) {
            t->data += n;
            t->left -= (size_t)n;
            written += (size_t)n;
            continue;
        }
        if (n < 0 && errno == EINTR) continue;
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) return 1;
        return 0;
    }
    return t->left > 0;
}

static void global(void *p, struct wl_registry *r, uint32_t id, const char *name, uint32_t version) {
    (void)p;
    (void)version;
    if (!manager && !strcmp(name, "ext_data_control_manager_v1"))
        manager = wl_registry_bind(r, id, &ext_data_control_manager_v1_interface, 1);
    if (!seat && !strcmp(name, "wl_seat"))
        seat = wl_registry_bind(r, id, &wl_seat_interface, 1);
}

static void removed(void *p, struct wl_registry *r, uint32_t id) {
    (void)p;
    (void)r;
    (void)id;
}

static void send_data(void *p, struct ext_data_control_source_v1 *src, const char *mime, int32_t fd) {
    (void)p;
    (void)src;
    const char *data = NULL;
    size_t left = 0;

    if (has_gif && !strcmp(mime, "image/gif")) {
        data = gif;
        left = size;
    } else if (uri_list_len > 0 && !strcmp(mime, "text/uri-list")) {
        data = uri_list;
        left = uri_list_len;
    } else if (link_url && link_url[0] &&
               (!strcmp(mime, "text/plain;charset=utf-8") || !strcmp(mime, "text/plain"))) {
        data = link_url;
        left = strlen(data);
    } else {
        close(fd);
        return;
    }

    if (selection_done) {
        close(fd);
        return;
    }

    int64_t now = monotonic_ms();
    reap_expired(now);
    if (transfer_count >= MAX_TRANSFERS) {
        close(fd);
        return;
    }

    int flags = fcntl(fd, F_GETFL);
    if (flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0) {
        close(fd);
        return;
    }

    struct transfer t = {
        .fd = fd,
        .data = data,
        .left = left,
        .deadline_ms = now + TRANSFER_TIMEOUT_MS,
    };

    if (!step_transfer(&t)) {
        close(fd);
        return;
    }

    transfers[transfer_count++] = t;
}

static void cancelled(void *p, struct ext_data_control_source_v1 *src) {
    (void)p;
    (void)src;
    selection_done = 1;
}

static void offer(void *p, struct ext_data_control_device_v1 *d, struct ext_data_control_offer_v1 *o) {
    (void)p;
    (void)d;
    ext_data_control_offer_v1_destroy(o);
}

static void selection(void *p, struct ext_data_control_device_v1 *d, struct ext_data_control_offer_v1 *o) {
    (void)p;
    (void)d;
    (void)o;
}

static void finished(void *p, struct ext_data_control_device_v1 *d) {
    (void)p;
    (void)d;
    selection_done = 1;
}

static void run_event_loop(void) {
    while (display != NULL || transfer_count > 0) {
        int wl_prepared = 0;
        int wl_flush_blocked = 0;

        if (display != NULL) {
            while (wl_display_prepare_read(display) != 0) {
                if (wl_display_dispatch_pending(display) < 0 || selection_done) {
                    wl_display_disconnect(display);
                    display = NULL;
                    break;
                }
            }
        }

        if (display != NULL) {
            wl_prepared = 1;
            if (wl_display_flush(display) < 0) {
                if (errno == EAGAIN) {
                    wl_flush_blocked = 1;
                } else {
                    wl_display_cancel_read(display);
                    wl_prepared = 0;
                    wl_display_disconnect(display);
                    display = NULL;
                }
            }
        }

        int64_t now = monotonic_ms();
        reap_expired(now);
        if (display == NULL && transfer_count == 0) break;

        struct pollfd pfds[1 + MAX_TRANSFERS];
        nfds_t nfds = 0;
        int wl_pfd_idx = -1;

        if (display != NULL) {
            int wl_fd = wl_display_get_fd(display);
            if (wl_fd < 0) {
                wl_display_cancel_read(display);
                wl_prepared = 0;
                wl_display_disconnect(display);
                display = NULL;
                if (transfer_count == 0) break;
            } else {
                wl_pfd_idx = (int)nfds;
                pfds[nfds].fd = wl_fd;
                pfds[nfds].events = POLLIN | (wl_flush_blocked ? POLLOUT : 0);
                pfds[nfds].revents = 0;
                nfds++;
            }
        }

        nfds_t transfer_base = nfds;
        size_t polled_transfers = transfer_count;
        int timeout_ms = -1;
        for (size_t i = 0; i < polled_transfers; i++) {
            pfds[nfds + i].fd = transfers[i].fd;
            pfds[nfds + i].events = POLLOUT;
            pfds[nfds + i].revents = 0;
            int64_t rem = transfers[i].deadline_ms - now;
            if (rem < 0) rem = 0;
            if (rem > INT_MAX) rem = INT_MAX;
            if (timeout_ms < 0 || (int)rem < timeout_ms) {
                timeout_ms = (int)rem;
            }
        }
        nfds += (nfds_t)polled_transfers;

        int ret = poll(pfds, nfds, timeout_ms);
        if (ret < 0) {
            if (wl_prepared) {
                wl_display_cancel_read(display);
                wl_prepared = 0;
            }
            if (errno == EINTR) continue;
            break;
        }

        if (wl_pfd_idx >= 0) {
            short rev = pfds[wl_pfd_idx].revents;
            if (rev & POLLIN) {
                if (wl_display_read_events(display) < 0) {
                    wl_display_disconnect(display);
                    display = NULL;
                }
            } else {
                wl_display_cancel_read(display);
                if (rev & (POLLERR | POLLHUP | POLLNVAL)) {
                    wl_display_disconnect(display);
                    display = NULL;
                }
            }
            wl_prepared = 0;

            if (display != NULL && (rev & POLLOUT)) {
                if (wl_display_flush(display) < 0 && errno != EAGAIN) {
                    wl_display_disconnect(display);
                    display = NULL;
                }
            }
        }

        now = monotonic_ms();
        for (size_t i = polled_transfers; i > 0; i--) {
            size_t idx = i - 1;
            short rev = pfds[transfer_base + idx].revents;
            if (rev & (POLLERR | POLLHUP | POLLNVAL)) {
                close_transfer(idx);
            } else if (rev & POLLOUT) {
                if (!step_transfer(&transfers[idx]) || now >= transfers[idx].deadline_ms) {
                    close_transfer(idx);
                }
            } else if (now >= transfers[idx].deadline_ms) {
                close_transfer(idx);
            }
        }

        if (display != NULL) {
            if (wl_display_dispatch_pending(display) < 0 || selection_done) {
                wl_display_disconnect(display);
                display = NULL;
            }
        }
    }

    while (transfer_count > 0) close_transfer(transfer_count - 1);
    if (display != NULL) {
        wl_display_disconnect(display);
        display = NULL;
    }
}

int main(int argc, char **argv) {
    if (argc == 3 && !strcmp(argv[1], "--url")) {
        if (!argv[2][0]) return 1;
        link_url = argv[2];
        has_gif = 0;
    } else if (argc == 2 || argc == 3) {
        link_url = argv[1];
        if (argc == 3 && argv[2][0]) {
            if (strncmp(argv[2], "file:///", 8) != 0) return 1;
            int n = snprintf(uri_list, sizeof uri_list, "%s\r\n", argv[2]);
            if (n <= 0 || (size_t)n >= sizeof uri_list) return 1;
            uri_list_len = (size_t)n;
        }
        size = fread(gif, 1, sizeof gif, stdin);
        if (ferror(stdin) || size < 6 || fgetc(stdin) != EOF) return 1;
        if (memcmp(gif, "GIF87a", 6) && memcmp(gif, "GIF89a", 6)) return 1;
        has_gif = 1;
    } else {
        return 1;
    }

    if (!has_gif && (!link_url || !link_url[0])) return 1;

    display = wl_display_connect(NULL);
    if (!display) return 1;

    const struct wl_registry_listener registry = {global, removed};
    wl_registry_add_listener(wl_display_get_registry(display), &registry, NULL);
    if (wl_display_roundtrip(display) < 0 || !manager || !seat) return 1;

    struct ext_data_control_device_v1 *device = ext_data_control_manager_v1_get_data_device(manager, seat);
    struct ext_data_control_source_v1 *src = ext_data_control_manager_v1_create_data_source(manager);
    if (!device || !src) return 1;

    const struct ext_data_control_device_v1_listener events = {offer, selection, finished, selection};
    ext_data_control_device_v1_add_listener(device, &events, NULL);
    const struct ext_data_control_source_v1_listener source = {send_data, cancelled};
    ext_data_control_source_v1_add_listener(src, &source, NULL);

    signal(SIGPIPE, SIG_IGN);

    if (has_gif) ext_data_control_source_v1_offer(src, "image/gif");
    if (uri_list_len > 0) ext_data_control_source_v1_offer(src, "text/uri-list");
    if (link_url && link_url[0]) {
        ext_data_control_source_v1_offer(src, "text/plain;charset=utf-8");
        ext_data_control_source_v1_offer(src, "text/plain");
    }

    ext_data_control_device_v1_set_selection(device, src);
    if (wl_display_roundtrip(display) < 0) return 1;

    if (selection_done) {
        wl_display_disconnect(display);
        display = NULL;
        if (transfer_count == 0) return 0;
    }

    pid_t child = fork();
    if (child < 0) {
        while (transfer_count > 0) close_transfer(transfer_count - 1);
        if (display != NULL) wl_display_disconnect(display);
        return 1;
    }
    if (child > 0) _exit(0);

    int devnull = open("/dev/null", O_RDWR);
    if (devnull >= 0) {
        dup2(devnull, STDIN_FILENO);
        dup2(devnull, STDOUT_FILENO);
        dup2(devnull, STDERR_FILENO);
        if (devnull > STDERR_FILENO) close(devnull);
    }

    run_event_loop();
    return 0;
}
