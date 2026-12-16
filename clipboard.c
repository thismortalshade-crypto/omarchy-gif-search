// Own the Wayland selection until replaced.
// Supports offering image/gif + text/uri-list + text/plain fallback, or --url text-only mode.
#include "control.h"
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static struct wl_display *display;
static struct ext_data_control_manager_v1 *manager;
static struct wl_seat *seat;
static char gif[4000000];
static size_t size;
static int has_gif;
static const char *link_url;
static char uri_list[4200];
static size_t uri_list_len;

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

    if (fork() == 0) {
        int wl_fd = wl_display_get_fd(display);
        if (wl_fd >= 0 && wl_fd != fd) close(wl_fd);
        alarm(6);
        int flags = fcntl(fd, F_GETFL);
        if (flags >= 0) fcntl(fd, F_SETFL, flags & ~O_NONBLOCK);
        while (left) {
            ssize_t n = write(fd, data, left);
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0) break;
            left -= (size_t)n;
            data += n;
        }
        close(fd);
        _exit(0);
    }
    close(fd);
}

static void cancelled(void *p, struct ext_data_control_source_v1 *src) {
    (void)p;
    (void)src;
    _exit(0);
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
    _exit(0);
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

    signal(SIGCHLD, SIG_IGN);
    signal(SIGPIPE, SIG_IGN);

    if (has_gif) ext_data_control_source_v1_offer(src, "image/gif");
    if (uri_list_len > 0) ext_data_control_source_v1_offer(src, "text/uri-list");
    if (link_url && link_url[0]) {
        ext_data_control_source_v1_offer(src, "text/plain;charset=utf-8");
        ext_data_control_source_v1_offer(src, "text/plain");
    }

    ext_data_control_device_v1_set_selection(device, src);
    if (wl_display_roundtrip(display) < 0) return 1;

    pid_t child = fork();
    if (child < 0) return 1;
    if (child > 0) _exit(0);

    int devnull = open("/dev/null", O_RDWR);
    if (devnull >= 0) {
        dup2(devnull, STDIN_FILENO);
        dup2(devnull, STDOUT_FILENO);
        dup2(devnull, STDERR_FILENO);
        if (devnull > STDERR_FILENO) close(devnull);
    }

    while (wl_display_dispatch(display) >= 0) {}
    return 0;
}
