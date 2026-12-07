/*
 * yogafp-vhid — Minimal, zero-dependency root client for Karabiner-DriverKit-VirtualHIDDevice (protocol v7).
 *
 * Usage:
 *   yogafp-vhid --check [--socket PATH]
 *   yogafp-vhid --type [--enter] [--clear-first] [--dry-run] [--caps=0|1] [--socket PATH]
 *   yogafp-vhid --is-locked
 *   yogafp-vhid --is-secure-input
 *
 * Secrets are read ONLY from stdin (never argv) and wiped with memset_s before exit.
 */
#define _DARWIN_C_SOURCE
#define __STDC_WANT_LIB_EXT1__ 1
#include <ApplicationServices/ApplicationServices.h>
#include <Carbon/Carbon.h>
#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <errno.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

#define DEFAULT_VHID_SOCK "/Library/Application Support/org.pqrs/tmp/rootonly/karabiner_virtual_hid_device_service.sock"
#define CLIENT_PROTOCOL_VERSION 7

enum {
    MSG_HEARTBEAT = 0,
    MSG_USER_DATA = 1,
    MSG_HEALTH_CHECK = 2,
    MSG_HEALTH_CHECK_RESPONSE = 3,
    MSG_REQUEST = 4,
    MSG_RESPONSE = 5,
};

enum {
    REQ_KBD_INIT = 0,
    REQ_KBD_RESET = 2,
    REQ_POST_KBD = 6,
};

enum {
    RESP_DRIVER_ACTIVATED = 1,
    RESP_DRIVER_CONNECTED = 2,
    RESP_DRIVER_VERSION_MISMATCHED = 3,
    RESP_KBD_READY = 4,
};

enum {
    MOD_LEFT_SHIFT = 1 << 1,
    MOD_LEFT_CMD   = 1 << 3,
};

#define HID_KEY_A         0x04
#define HID_KEY_RETURN    0x28
#define HID_KEY_BACKSPACE 0x2a

typedef struct __attribute__((packed)) {
    uint64_t vendor_id;
    uint64_t product_id;
    uint64_t country_code;
} vhid_kbd_params_t;

typedef struct __attribute__((packed)) {
    uint8_t  report_id;
    uint8_t  modifiers;
    uint8_t  reserved;
    uint16_t keys[32];
} vhid_kbd_report_t;

typedef struct {
    int driver_activated;
    int driver_connected;
    int version_mismatched;
    int keyboard_ready;
} vhid_state_t;

static void sleep_ms(int ms) {
    struct timespec ts = { .tv_sec = ms / 1000, .tv_nsec = (long)(ms % 1000) * 1000000L };
    nanosleep(&ts, NULL);
}

static uint64_t now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)(ts.tv_nsec / 1000000L);
}

static void put_be32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)((v >> 24) & 0xff);
    p[1] = (uint8_t)((v >> 16) & 0xff);
    p[2] = (uint8_t)((v >> 8) & 0xff);
    p[3] = (uint8_t)(v & 0xff);
}

static uint32_t get_be32(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | (uint32_t)p[3];
}

static void put_be64(uint8_t *p, uint64_t v) {
    for (int i = 0; i < 8; i++) p[i] = (uint8_t)((v >> (56 - 8 * i)) & 0xff);
}

static uint64_t get_be64(const uint8_t *p) {
    uint64_t v = 0;
    for (int i = 0; i < 8; i++) v = (v << 8) | p[i];
    return v;
}

static int write_all(int fd, const uint8_t *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t n = write(fd, buf + off, len - off);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (n == 0) return -1;
        off += (size_t)n;
    }
    return 0;
}

static int read_all(int fd, uint8_t *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t n = read(fd, buf + off, len - off);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (n == 0) return -1;
        off += (size_t)n;
    }
    return 0;
}

static int send_frame(int fd, uint8_t msg_type, uint64_t req_id, const uint8_t *payload, size_t plen) {
    uint8_t hdr[13];
    size_t hlen = 5;
    size_t body = 1 + plen;
    if (msg_type == MSG_REQUEST || msg_type == MSG_RESPONSE) {
        body += 8;
        hlen = 13;
        put_be64(hdr + 5, req_id);
    }
    put_be32(hdr, (uint32_t)body);
    hdr[4] = msg_type;
    if (write_all(fd, hdr, hlen) != 0) return -1;
    if (plen > 0 && payload) {
        if (write_all(fd, payload, plen) != 0) return -1;
    }
    return 0;
}

static int send_proto_req(int fd, uint64_t *seq, uint8_t req_type, const void *data, size_t dlen) {
    uint8_t buf[256];
    if (3 + dlen > sizeof(buf)) return -1;
    uint16_t ver = CLIENT_PROTOCOL_VERSION;
    memcpy(buf, &ver, 2);
    buf[2] = req_type;
    if (dlen > 0 && data) memcpy(buf + 3, data, dlen);
    uint64_t id = ++(*seq);
    return send_frame(fd, MSG_REQUEST, id, buf, 3 + dlen);
}

static void parse_pairs(const uint8_t *p, size_t len, vhid_state_t *st) {
    for (size_t i = 0; i + 1 < len; i += 2) {
        uint8_t k = p[i], v = p[i + 1];
        switch (k) {
            case RESP_DRIVER_ACTIVATED:        st->driver_activated = v ? 1 : 0; break;
            case RESP_DRIVER_CONNECTED:        st->driver_connected = v ? 1 : 0; break;
            case RESP_DRIVER_VERSION_MISMATCHED: st->version_mismatched = v ? 1 : 0; break;
            case RESP_KBD_READY:               st->keyboard_ready = v ? 1 : 0; break;
            default: break;
        }
    }
}

static int pump_once(int fd, vhid_state_t *st, int timeout_ms) {
    struct pollfd pfd = { .fd = fd, .events = POLLIN, .revents = 0 };
    int pr = poll(&pfd, 1, timeout_ms);
    if (pr <= 0) return pr;

    uint8_t hdr[4];
    if (read_all(fd, hdr, 4) != 0) return -1;
    uint32_t body_len = get_be32(hdr);
    if (body_len < 1 || body_len > 2048) return -1;

    uint8_t body[2048];
    if (read_all(fd, body, body_len) != 0) return -1;
    uint8_t type = body[0];

    if (type == MSG_HEALTH_CHECK) {
        (void)send_frame(fd, MSG_HEALTH_CHECK_RESPONSE, 0, NULL, 0);
    } else if (type == MSG_REQUEST && body_len >= 9) {
        uint64_t rid = get_be64(body + 1);
        parse_pairs(body + 9, body_len - 9, st);
        (void)send_frame(fd, MSG_RESPONSE, rid, NULL, 0);
    } else if (type == MSG_RESPONSE && body_len >= 9) {
        parse_pairs(body + 9, body_len - 9, st);
    }
    return 1;
}

static int vhid_connect(const char *sock_path, int verify_root) {
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    struct timeval tv = { .tv_sec = 3, .tv_usec = 0 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    struct sockaddr_un sa;
    memset(&sa, 0, sizeof(sa));
    sa.sun_family = AF_UNIX;
    if (strlen(sock_path) >= sizeof(sa.sun_path)) { close(fd); return -1; }
    strlcpy(sa.sun_path, sock_path, sizeof(sa.sun_path));

    if (connect(fd, (struct sockaddr *)&sa, sizeof(sa)) != 0) {
        close(fd);
        return -1;
    }
    if (verify_root) {
        uid_t uid = (uid_t)-1;
        gid_t gid = (gid_t)-1;
        if (getpeereid(fd, &uid, &gid) != 0 || uid != 0) {
            close(fd);
            return -1;
        }
    }
    return fd;
}

static int vhid_init_wait(int fd, uint64_t *seq, vhid_state_t *st, int timeout_ms) {
    vhid_kbd_params_t params = {
        .vendor_id = 0x16c0,
        .product_id = 0x27db,
        .country_code = 33, // US
    };
    if (send_proto_req(fd, seq, REQ_KBD_INIT, &params, sizeof(params)) != 0) return -1;

    uint64_t deadline = now_ms() + (uint64_t)timeout_ms;
    while (!st->keyboard_ready && !st->version_mismatched) {
        uint64_t now = now_ms();
        if (now >= deadline) break;
        int rem = (int)(deadline - now);
        if (rem > 100) rem = 100;
        int rc = pump_once(fd, st, rem);
        if (rc < 0) return -1;
    }
    return st->keyboard_ready ? 0 : -1;
}

static int send_kbd(int fd, uint64_t *seq, uint8_t mods, uint16_t key) {
    vhid_kbd_report_t rep;
    memset(&rep, 0, sizeof(rep));
    rep.report_id = 1;
    rep.modifiers = mods;
    rep.keys[0] = key;
    return send_proto_req(fd, seq, REQ_POST_KBD, &rep, sizeof(rep));
}

static int ascii_to_hid(unsigned char c, int caps_on, uint8_t *mods_out, uint16_t *key_out) {
    uint8_t shift = 0;
    uint16_t key = 0;
    if (c >= 'a' && c <= 'z') {
        key = (uint16_t)(0x04 + (c - 'a'));
        shift = caps_on ? 1 : 0;
    } else if (c >= 'A' && c <= 'Z') {
        key = (uint16_t)(0x04 + (c - 'A'));
        shift = caps_on ? 0 : 1;
    } else if (c >= '1' && c <= '9') {
        key = (uint16_t)(0x1e + (c - '1'));
    } else if (c == '0') {
        key = 0x27;
    } else {
        switch (c) {
            case ' ':  key = 0x2c; break;
            case '-':  key = 0x2d; break;
            case '_':  key = 0x2d; shift = 1; break;
            case '=':  key = 0x2e; break;
            case '+':  key = 0x2e; shift = 1; break;
            case '[':  key = 0x2f; break;
            case '{':  key = 0x2f; shift = 1; break;
            case ']':  key = 0x30; break;
            case '}':  key = 0x30; shift = 1; break;
            case '\\': key = 0x31; break;
            case '|':  key = 0x31; shift = 1; break;
            case ';':  key = 0x33; break;
            case ':':  key = 0x33; shift = 1; break;
            case '\'': key = 0x34; break;
            case '"':  key = 0x34; shift = 1; break;
            case '`':  key = 0x35; break;
            case '~':  key = 0x35; shift = 1; break;
            case ',':  key = 0x36; break;
            case '<':  key = 0x36; shift = 1; break;
            case '.':  key = 0x37; break;
            case '>':  key = 0x37; shift = 1; break;
            case '/':  key = 0x38; break;
            case '?':  key = 0x38; shift = 1; break;
            case '!':  key = 0x1e; shift = 1; break;
            case '@':  key = 0x1f; shift = 1; break;
            case '#':  key = 0x20; shift = 1; break;
            case '$':  key = 0x21; shift = 1; break;
            case '%':  key = 0x22; shift = 1; break;
            case '^':  key = 0x23; shift = 1; break;
            case '&':  key = 0x24; shift = 1; break;
            case '*':  key = 0x25; shift = 1; break;
            case '(':  key = 0x26; shift = 1; break;
            case ')':  key = 0x27; shift = 1; break;
            default:   return -1;
        }
    }
    *mods_out = shift ? MOD_LEFT_SHIFT : 0;
    *key_out = key;
    return 0;
}

static int cmd_is_locked(void) {
    CFDictionaryRef d = CGSessionCopyCurrentDictionary();
    if (!d) return 2;
    CFBooleanRef locked = (CFBooleanRef)CFDictionaryGetValue(d, CFSTR("CGSSessionScreenIsLocked"));
    int res = (locked && CFGetTypeID(locked) == CFBooleanGetTypeID() && CFBooleanGetValue(locked)) ? 0 : 1;
    CFRelease(d);
    return res;
}

static int cmd_is_secure_input(void) {
    return IsSecureEventInputEnabled() ? 0 : 1;
}

int main(int argc, char **argv) {
    int mode_check = 0, mode_type = 0, mode_locked = 0, mode_secure = 0;
    int enter = 0, clear_first = 0, dry_run = 0;
    int caps_override = -1;
    const char *sock_path = DEFAULT_VHID_SOCK;
    int verify_root = 1;

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--check") == 0) mode_check = 1;
        else if (strcmp(argv[i], "--type") == 0) mode_type = 1;
        else if (strcmp(argv[i], "--is-locked") == 0) mode_locked = 1;
        else if (strcmp(argv[i], "--is-secure-input") == 0) mode_secure = 1;
        else if (strcmp(argv[i], "--enter") == 0) enter = 1;
        else if (strcmp(argv[i], "--clear-first") == 0) clear_first = 1;
        else if (strcmp(argv[i], "--dry-run") == 0) dry_run = 1;
        else if (strcmp(argv[i], "--caps=0") == 0) caps_override = 0;
        else if (strcmp(argv[i], "--caps=1") == 0) caps_override = 1;
        else if (strcmp(argv[i], "--socket") == 0 && i + 1 < argc) {
            sock_path = argv[++i];
            verify_root = (strcmp(sock_path, DEFAULT_VHID_SOCK) == 0);
        } else {
            fprintf(stderr, "unknown option: %s\n", argv[i]);
            return 2;
        }
    }

    if (mode_locked) return cmd_is_locked();
    if (mode_secure) return cmd_is_secure_input();

    if (mode_check) {
        vhid_state_t st = {0};
        int fd = vhid_connect(sock_path, verify_root);
        if (fd < 0) {
            printf("{\"connected\": false, \"driver_activated\": false, \"driver_connected\": false, \"version_mismatched\": false, \"keyboard_ready\": false}\n");
            return 1;
        }
        uint64_t seq = 0;
        int ok = (vhid_init_wait(fd, &seq, &st, 2000) == 0);
        close(fd);
        printf("{\"connected\": true, \"driver_activated\": %s, \"driver_connected\": %s, \"version_mismatched\": %s, \"keyboard_ready\": %s}\n",
               st.driver_activated ? "true" : "false",
               st.driver_connected ? "true" : "false",
               st.version_mismatched ? "true" : "false",
               st.keyboard_ready ? "true" : "false");
        return ok ? 0 : 1;
    }

    if (!mode_type) {
        fprintf(stderr, "usage: yogafp-vhid --check | --type [--enter] [--clear-first] | --is-locked\n");
        return 2;
    }

    char secret[1025];
    size_t slen = 0;
    while (slen < sizeof(secret) - 1) {
        ssize_t n = read(STDIN_FILENO, secret + slen, (sizeof(secret) - 1) - slen);
        if (n < 0) {
            memset_s(secret, sizeof(secret), 0, sizeof(secret));
            return 2;
        }
        if (n == 0) break;
        slen += (size_t)n;
    }
    secret[slen] = '\0';
    if (slen == 0) {
        memset_s(secret, sizeof(secret), 0, sizeof(secret));
        return 2;
    }

    int caps_on = (caps_override >= 0) ? caps_override
                  : ((CGEventSourceFlagsState(kCGEventSourceStateHIDSystemState) & kCGEventFlagMaskAlphaShift) != 0);

    typedef struct { uint8_t mods; uint16_t key; } key_ev_t;
    key_ev_t seq_keys[1040];
    size_t nkeys = 0;

    if (clear_first) {
        seq_keys[nkeys++] = (key_ev_t){ MOD_LEFT_CMD, HID_KEY_A };
        seq_keys[nkeys++] = (key_ev_t){ 0, HID_KEY_BACKSPACE };
    }
    for (size_t i = 0; i < slen; i++) {
        uint8_t mods = 0;
        uint16_t key = 0;
        if (ascii_to_hid((unsigned char)secret[i], caps_on, &mods, &key) != 0) {
            memset_s(secret, sizeof(secret), 0, sizeof(secret));
            memset_s(seq_keys, sizeof(seq_keys), 0, sizeof(seq_keys));
            fprintf(stderr, "unsupported non-ASCII character in secret\n");
            return 2;
        }
        seq_keys[nkeys++] = (key_ev_t){ mods, key };
    }
    if (enter) {
        seq_keys[nkeys++] = (key_ev_t){ 0, HID_KEY_RETURN };
    }
    memset_s(secret, sizeof(secret), 0, sizeof(secret));

    if (dry_run) {
        printf("[");
        for (size_t i = 0; i < nkeys; i++) {
            printf("%s[%u, %u]", i ? ", " : "", (unsigned)seq_keys[i].mods, (unsigned)seq_keys[i].key);
        }
        printf("]\n");
        memset_s(seq_keys, sizeof(seq_keys), 0, sizeof(seq_keys));
        return 0;
    }

    int fd = vhid_connect(sock_path, verify_root);
    if (fd < 0) {
        memset_s(seq_keys, sizeof(seq_keys), 0, sizeof(seq_keys));
        fprintf(stderr, "VirtualHID daemon not reachable\n");
        return 1;
    }
    uint64_t seq = 0;
    vhid_state_t st = {0};
    if (vhid_init_wait(fd, &seq, &st, 2500) != 0) {
        close(fd);
        memset_s(seq_keys, sizeof(seq_keys), 0, sizeof(seq_keys));
        fprintf(stderr, "VirtualHID keyboard not ready (activated=%d connected=%d mismatch=%d)\n",
                st.driver_activated, st.driver_connected, st.version_mismatched);
        return 1;
    }

    sleep_ms(25);
    int rc = 0;
    for (size_t i = 0; i < nkeys; i++) {
        if (send_kbd(fd, &seq, seq_keys[i].mods, seq_keys[i].key) != 0) { rc = 1; break; }
        sleep_ms(8);
        if (send_kbd(fd, &seq, 0, 0) != 0) { rc = 1; break; }
        sleep_ms(8);
    }
    sleep_ms(20);
    (void)send_proto_req(fd, &seq, REQ_KBD_RESET, NULL, 0);
    (void)pump_once(fd, &st, 50);
    close(fd);
    memset_s(seq_keys, sizeof(seq_keys), 0, sizeof(seq_keys));
    return rc;
}
