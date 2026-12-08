/*
 * yogafp-vhid — Minimal, zero-dependency root client for Karabiner-DriverKit-VirtualHIDDevice (protocol v7).
 *
 * Usage:
 *   yogafp-vhid --check [--socket PATH]
 *   yogafp-vhid --serve [--socket PATH]
 *   yogafp-vhid --type [--enter] [--clear-first] [--dry-run] [--caps=0|1] [--layout ID] [--kbd-type N] [--socket PATH]
 *   yogafp-vhid --layout-info
 *   yogafp-vhid --verify-secure-target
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
#include <signal.h>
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
    MOD_LEFT_CTRL  = 1 << 0,
    MOD_LEFT_SHIFT = 1 << 1,
    MOD_LEFT_OPT   = 1 << 2,
    MOD_LEFT_CMD   = 1 << 3,
};

#define HID_KEY_A         0x04
#define HID_KEY_RETURN    0x28
#define HID_KEY_BACKSPACE 0x2a
#define HID_KEY_CAPSLOCK  0x39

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

typedef struct {
    uint8_t mods;
    uint16_t key;
} key_ev_t;

#define MAX_SECRET_LEN 1024
#define MAX_KEY_SEQ    2060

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

/* Returns: 0 = keyboard_ready, 1 = connected but not ready yet, -1 = socket/IO error */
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
    return st->keyboard_ready ? 0 : 1;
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

typedef struct {
    uint16_t vk;
    uint16_t hid;
} vk_hid_t;

static const vk_hid_t VK_HID_MAP[] = {
    { 0x00, 0x04 }, { 0x01, 0x16 }, { 0x02, 0x07 }, { 0x03, 0x09 }, { 0x04, 0x0b },
    { 0x05, 0x0a }, { 0x06, 0x1d }, { 0x07, 0x1b }, { 0x08, 0x06 }, { 0x09, 0x19 },
    { 0x0a, 0x64 }, { 0x0b, 0x05 }, { 0x0c, 0x14 }, { 0x0d, 0x1a }, { 0x0e, 0x08 },
    { 0x0f, 0x15 }, { 0x10, 0x1c }, { 0x11, 0x17 }, { 0x12, 0x1e }, { 0x13, 0x1f },
    { 0x14, 0x20 }, { 0x15, 0x21 }, { 0x16, 0x23 }, { 0x17, 0x22 }, { 0x18, 0x2e },
    { 0x19, 0x26 }, { 0x1a, 0x24 }, { 0x1b, 0x2d }, { 0x1c, 0x25 }, { 0x1d, 0x27 },
    { 0x1e, 0x30 }, { 0x1f, 0x12 }, { 0x20, 0x18 }, { 0x21, 0x2f }, { 0x22, 0x0c },
    { 0x23, 0x13 }, { 0x25, 0x0f }, { 0x26, 0x0d }, { 0x27, 0x34 }, { 0x28, 0x0e },
    { 0x29, 0x33 }, { 0x2a, 0x31 }, { 0x2b, 0x36 }, { 0x2c, 0x38 }, { 0x2d, 0x11 },
    { 0x2e, 0x10 }, { 0x2f, 0x37 }, { 0x31, 0x2c }, { 0x32, 0x35 },
};

static uint16_t vk_to_hid(uint16_t vk, uint32_t kbd_type, size_t idx) {
    if (kbd_type == 41) {
        if (vk == 0x32) return 0x64;
        if (vk == 0x0a) return 0x35;
    }
    return VK_HID_MAP[idx].hid;
}

static const UCKeyboardLayout *extract_uchr(TISInputSourceRef src, CFDataRef *data_out) {
    if (!src) return NULL;
    CFDataRef data = (CFDataRef)TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData);
    if (!data || CFGetTypeID(data) != CFDataGetTypeID()) return NULL;
    CFRetain(data);
    *data_out = data;
    return (const UCKeyboardLayout *)CFDataGetBytePtr(data);
}

static const UCKeyboardLayout *load_uchr_for_layout(const char *layout_id, CFDataRef *data_out) {
    *data_out = NULL;
    if (!layout_id || !layout_id[0] || strcmp(layout_id, "-") == 0) return NULL;
    CFStringRef target = CFStringCreateWithCString(kCFAllocatorDefault, layout_id, kCFStringEncodingUTF8);
    if (!target) return NULL;

    const void *keys1[1] = { kTISPropertyInputSourceID };
    const void *vals1[1] = { target };
    CFDictionaryRef filt1 = CFDictionaryCreate(kCFAllocatorDefault, keys1, vals1, 1,
                                               &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    const UCKeyboardLayout *uchr = NULL;
    if (filt1) {
        CFArrayRef list = TISCreateInputSourceList(filt1, true);
        CFRelease(filt1);
        if (list) {
            CFIndex n = CFArrayGetCount(list);
            for (CFIndex i = 0; i < n && !uchr; i++) {
                TISInputSourceRef src = (TISInputSourceRef)CFArrayGetValueAtIndex(list, i);
                uchr = extract_uchr(src, data_out);
            }
            CFRelease(list);
        }
    }

    if (!uchr) {
        const void *keys2[1] = { kTISPropertyInputSourceCategory };
        const void *vals2[1] = { kTISCategoryKeyboardInputSource };
        CFDictionaryRef filt2 = CFDictionaryCreate(kCFAllocatorDefault, keys2, vals2, 1,
                                                   &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        if (filt2) {
            CFArrayRef list = TISCreateInputSourceList(filt2, true);
            CFRelease(filt2);
            if (list) {
                CFIndex n = CFArrayGetCount(list);
                for (CFIndex i = 0; i < n && !uchr; i++) {
                    TISInputSourceRef src = (TISInputSourceRef)CFArrayGetValueAtIndex(list, i);
                    CFStringRef sid = (CFStringRef)TISGetInputSourceProperty(src, kTISPropertyInputSourceID);
                    CFStringRef lname = (CFStringRef)TISGetInputSourceProperty(src, kTISPropertyLocalizedName);
                    int match = (sid && CFStringCompare(sid, target, kCFCompareCaseInsensitive) == kCFCompareEqualTo) ||
                                (lname && CFStringCompare(lname, target, kCFCompareCaseInsensitive) == kCFCompareEqualTo);
                    if (match) uchr = extract_uchr(src, data_out);
                }
                CFRelease(list);
            }
        }
    }
    CFRelease(target);
    return uchr;
}

static int utf8_to_unichars(const char *s, size_t len, UniChar *out, size_t cap, size_t *out_n) {
    size_t i = 0, n = 0;
    const unsigned char *u = (const unsigned char *)s;
    while (i < len) {
        uint32_t cp = 0;
        unsigned char b0 = u[i];
        if (b0 < 0x80) {
            if (b0 < 0x20 || b0 == 0x7f) return -1;
            cp = b0;
            i += 1;
        } else if ((b0 & 0xe0) == 0xc0) {
            if (i + 1 >= len) return -1;
            unsigned char b1 = u[i + 1];
            if ((b1 & 0xc0) != 0x80) return -1;
            cp = ((uint32_t)(b0 & 0x1f) << 6) | (uint32_t)(b1 & 0x3f);
            if (cp < 0x80) return -1;
            i += 2;
        } else if ((b0 & 0xf0) == 0xe0) {
            if (i + 2 >= len) return -1;
            unsigned char b1 = u[i + 1], b2 = u[i + 2];
            if ((b1 & 0xc0) != 0x80 || (b2 & 0xc0) != 0x80) return -1;
            cp = ((uint32_t)(b0 & 0x0f) << 12) | ((uint32_t)(b1 & 0x3f) << 6) | (uint32_t)(b2 & 0x3f);
            if (cp < 0x800 || (cp >= 0xd800 && cp <= 0xdfff)) return -1;
            i += 3;
        } else {
            return -1;
        }
        if (n >= cap) return -1;
        out[n++] = (UniChar)cp;
    }
    *out_n = n;
    return 0;
}

static int lookup_unichar_in_uchr(const UCKeyboardLayout *uchr, uint32_t kbd_type,
                                  UniChar target, key_ev_t out_keys[2], size_t *out_n) {
    static const struct { uint8_t hid_mod; uint32_t carbon_mod; } combos[4] = {
        { 0,                             0 },
        { MOD_LEFT_SHIFT,                shiftKey },
        { MOD_LEFT_OPT,                  optionKey },
        { MOD_LEFT_SHIFT | MOD_LEFT_OPT, shiftKey | optionKey },
    };
    struct { uint8_t hid_mod; uint16_t hid_key; UInt32 ds; } dead_keys[64];
    size_t n_dead = 0;
    size_t n_vk = sizeof(VK_HID_MAP) / sizeof(VK_HID_MAP[0]);

    for (size_t mc = 0; mc < 4; mc++) {
        UInt32 mod_state = (UInt32)(combos[mc].carbon_mod >> 8);
        for (size_t i = 0; i < n_vk; i++) {
            UInt32 ds = 0;
            UniChar chars[8];
            UniCharCount actual = 0;
            OSStatus err = UCKeyTranslate(uchr, VK_HID_MAP[i].vk, (UInt16)kUCKeyActionDown,
                                          mod_state, (UInt32)kbd_type, 0, &ds, 8, &actual, chars);
            if (err != noErr) continue;
            uint16_t hid = vk_to_hid(VK_HID_MAP[i].vk, kbd_type, i);
            if (ds == 0 && actual == 1 && chars[0] == target) {
                memset_s(chars, sizeof(chars), 0, sizeof(chars));
                out_keys[0] = (key_ev_t){ combos[mc].hid_mod, hid };
                *out_n = 1;
                return 0;
            }
            if (ds != 0 && n_dead < 64) {
                dead_keys[n_dead].hid_mod = combos[mc].hid_mod;
                dead_keys[n_dead].hid_key = hid;
                dead_keys[n_dead].ds = ds;
                n_dead++;
            }
            memset_s(chars, sizeof(chars), 0, sizeof(chars));
        }
    }

    for (size_t dk = 0; dk < n_dead; dk++) {
        for (size_t mc = 0; mc < 4; mc++) {
            UInt32 mod_state = (UInt32)(combos[mc].carbon_mod >> 8);
            for (size_t i = 0; i < n_vk; i++) {
                UInt32 ds = dead_keys[dk].ds;
                UniChar chars[8];
                UniCharCount actual = 0;
                OSStatus err = UCKeyTranslate(uchr, VK_HID_MAP[i].vk, (UInt16)kUCKeyActionDown,
                                              mod_state, (UInt32)kbd_type, 0, &ds, 8, &actual, chars);
                if (err == noErr && (ds & 0xffff) == 0 && actual == 1 && chars[0] == target) {
                    memset_s(chars, sizeof(chars), 0, sizeof(chars));
                    out_keys[0] = (key_ev_t){ dead_keys[dk].hid_mod, dead_keys[dk].hid_key };
                    out_keys[1] = (key_ev_t){ combos[mc].hid_mod, vk_to_hid(VK_HID_MAP[i].vk, kbd_type, i) };
                    *out_n = 2;
                    return 0;
                }
                memset_s(chars, sizeof(chars), 0, sizeof(chars));
            }
        }
    }
    return -1;
}

static void print_json_escaped(const char *s) {
    putchar('"');
    for (; *s; s++) {
        unsigned char c = (unsigned char)*s;
        if (c == '"' || c == '\\') { putchar('\\'); putchar((int)c); }
        else if (c >= 0x20 && c != 0x7f) { putchar((int)c); }
    }
    putchar('"');
}

static int cmd_layout_info(void) {
    char idbuf[256] = "";
    TISInputSourceRef src = TISCopyCurrentKeyboardLayoutInputSource();
    if (src) {
        if (!TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData)) {
            CFRelease(src);
            src = TISCopyCurrentASCIICapableKeyboardLayoutInputSource();
        }
    } else {
        src = TISCopyCurrentASCIICapableKeyboardLayoutInputSource();
    }
    if (src) {
        CFStringRef sid = (CFStringRef)TISGetInputSourceProperty(src, kTISPropertyInputSourceID);
        if (sid && CFGetTypeID(sid) == CFStringGetTypeID()) {
            (void)CFStringGetCString(sid, idbuf, (CFIndex)sizeof(idbuf), kCFStringEncodingUTF8);
        }
        CFRelease(src);
    }
    int caps = ((CGEventSourceFlagsState(kCGEventSourceStateHIDSystemState) & kCGEventFlagMaskAlphaShift) != 0) ? 1 : 0;
    printf("{\"layout_id\": ");
    print_json_escaped(idbuf);
    printf(", \"caps\": %d}\n", caps);
    fflush(stdout);
    return 0;
}

static int encode_secret_to_keys(const char *secret, size_t slen, int clear_first, int enter,
                                 int caps_override, const char *layout_id, uint32_t kbd_type,
                                 key_ev_t *seq_keys, size_t *nkeys_out) {
    if (!secret || slen == 0 || slen > MAX_SECRET_LEN) return -1;
    int caps_on = (caps_override >= 0) ? caps_override
                  : ((CGEventSourceFlagsState(kCGEventSourceStateHIDSystemState) & kCGEventFlagMaskAlphaShift) != 0);
    size_t nkeys = 0;
    if (clear_first) {
        if (nkeys + 2 > MAX_KEY_SEQ) return -1;
        seq_keys[nkeys++] = (key_ev_t){ MOD_LEFT_CMD, HID_KEY_A };
        seq_keys[nkeys++] = (key_ev_t){ 0, HID_KEY_BACKSPACE };
    }

    CFDataRef uchr_data = NULL;
    const UCKeyboardLayout *uchr = load_uchr_for_layout(layout_id, &uchr_data);
    if (layout_id && layout_id[0] && strcmp(layout_id, "-") != 0 && !uchr) {
        memset_s(seq_keys, sizeof(key_ev_t) * MAX_KEY_SEQ, 0, sizeof(key_ev_t) * MAX_KEY_SEQ);
        return -1;
    }

    if (uchr) {
        UniChar unichars[MAX_SECRET_LEN];
        size_t nu = 0;
        if (utf8_to_unichars(secret, slen, unichars, MAX_SECRET_LEN, &nu) != 0) {
            memset_s(unichars, sizeof(unichars), 0, sizeof(unichars));
            memset_s(seq_keys, sizeof(key_ev_t) * MAX_KEY_SEQ, 0, sizeof(key_ev_t) * MAX_KEY_SEQ);
            CFRelease(uchr_data);
            return -1;
        }
        if (caps_on) {
            if (nkeys + 1 > MAX_KEY_SEQ) {
                memset_s(unichars, sizeof(unichars), 0, sizeof(unichars));
                memset_s(seq_keys, sizeof(key_ev_t) * MAX_KEY_SEQ, 0, sizeof(key_ev_t) * MAX_KEY_SEQ);
                CFRelease(uchr_data);
                return -1;
            }
            seq_keys[nkeys++] = (key_ev_t){ 0, HID_KEY_CAPSLOCK };
        }
        for (size_t i = 0; i < nu; i++) {
            key_ev_t pair[2];
            size_t np = 0;
            if (lookup_unichar_in_uchr(uchr, kbd_type ? kbd_type : 40, unichars[i], pair, &np) != 0 ||
                nkeys + np > MAX_KEY_SEQ) {
                memset_s(pair, sizeof(pair), 0, sizeof(pair));
                memset_s(unichars, sizeof(unichars), 0, sizeof(unichars));
                memset_s(seq_keys, sizeof(key_ev_t) * MAX_KEY_SEQ, 0, sizeof(key_ev_t) * MAX_KEY_SEQ);
                CFRelease(uchr_data);
                return -1;
            }
            for (size_t j = 0; j < np; j++) seq_keys[nkeys++] = pair[j];
            memset_s(pair, sizeof(pair), 0, sizeof(pair));
        }
        if (caps_on) {
            if (nkeys + 1 > MAX_KEY_SEQ) {
                memset_s(unichars, sizeof(unichars), 0, sizeof(unichars));
                memset_s(seq_keys, sizeof(key_ev_t) * MAX_KEY_SEQ, 0, sizeof(key_ev_t) * MAX_KEY_SEQ);
                CFRelease(uchr_data);
                return -1;
            }
            seq_keys[nkeys++] = (key_ev_t){ 0, HID_KEY_CAPSLOCK };
        }
        memset_s(unichars, sizeof(unichars), 0, sizeof(unichars));
        CFRelease(uchr_data);
    } else {
        for (size_t i = 0; i < slen; i++) {
            uint8_t mods = 0;
            uint16_t key = 0;
            if (ascii_to_hid((unsigned char)secret[i], caps_on, &mods, &key) != 0 || nkeys >= MAX_KEY_SEQ) {
                memset_s(seq_keys, sizeof(key_ev_t) * MAX_KEY_SEQ, 0, sizeof(key_ev_t) * MAX_KEY_SEQ);
                return -1;
            }
            seq_keys[nkeys++] = (key_ev_t){ mods, key };
        }
    }

    if (enter) {
        if (nkeys >= MAX_KEY_SEQ) {
            memset_s(seq_keys, sizeof(key_ev_t) * MAX_KEY_SEQ, 0, sizeof(key_ev_t) * MAX_KEY_SEQ);
            return -1;
        }
        seq_keys[nkeys++] = (key_ev_t){ 0, HID_KEY_RETURN };
    }
    *nkeys_out = nkeys;
    return 0;
}

static int emit_key_sequence(int fd, uint64_t *seq, vhid_state_t *st, const key_ev_t *seq_keys, size_t nkeys) {
    int rc = 0;
    for (size_t i = 0; i < nkeys; i++) {
        uint8_t m = seq_keys[i].mods;
        uint16_t k = seq_keys[i].key;
        if (m != 0) {
            if (send_kbd(fd, seq, m, 0) != 0) { rc = -1; break; }
            sleep_ms(6);
            if (send_kbd(fd, seq, m, k) != 0) { rc = -1; break; }
            sleep_ms(12);
            if (send_kbd(fd, seq, m, 0) != 0) { rc = -1; break; }
            sleep_ms(6);
            if (send_kbd(fd, seq, 0, 0) != 0) { rc = -1; break; }
            sleep_ms(10);
        } else {
            int hold_ms = (k == HID_KEY_CAPSLOCK) ? 40 : 12;
            int gap_ms = (k == HID_KEY_CAPSLOCK) ? 40 : 10;
            if (send_kbd(fd, seq, 0, k) != 0) { rc = -1; break; }
            sleep_ms(hold_ms);
            if (send_kbd(fd, seq, 0, 0) != 0) { rc = -1; break; }
            sleep_ms(gap_ms);
        }
    }
    if (rc == 0) {
        sleep_ms(20);
        if (send_proto_req(fd, seq, REQ_KBD_RESET, NULL, 0) != 0) rc = -1;
        else if (pump_once(fd, st, 20) < 0) rc = -1;
    }
    return rc;
}

static void print_status_json(int connected, const vhid_state_t *st) {
    printf("{\"connected\": %s, \"driver_activated\": %s, \"driver_connected\": %s, \"version_mismatched\": %s, \"keyboard_ready\": %s}\n",
           connected ? "true" : "false",
           st->driver_activated ? "true" : "false",
           st->driver_connected ? "true" : "false",
           st->version_mismatched ? "true" : "false",
           st->keyboard_ready ? "true" : "false");
    fflush(stdout);
}

static void vhid_reset_conn(int *fd_io, uint64_t *seq, vhid_state_t *st) {
    if (*fd_io >= 0) {
        close(*fd_io);
        *fd_io = -1;
    }
    *seq = 0;
    memset(st, 0, sizeof(*st));
}

static int vhid_ensure_ready(int *fd_io, uint64_t *seq, vhid_state_t *st,
                             const char *sock_path, int verify_root, int timeout_ms) {
    if (*fd_io >= 0) {
        int rc;
        while ((rc = pump_once(*fd_io, st, 0)) > 0) {}
        if (rc < 0) {
            vhid_reset_conn(fd_io, seq, st);
        }
    }
    if (*fd_io < 0) {
        *seq = 0;
        memset(st, 0, sizeof(*st));
        *fd_io = vhid_connect(sock_path, verify_root);
        if (*fd_io < 0) return -1;
    }
    if (!st->keyboard_ready && !st->version_mismatched) {
        int init_rc = vhid_init_wait(*fd_io, seq, st, timeout_ms);
        if (init_rc < 0) {
            vhid_reset_conn(fd_io, seq, st);
            return -1;
        }
    }
    return st->keyboard_ready ? 0 : -1;
}

typedef struct {
    uint8_t buf[2048];
    size_t len;
} stdin_buf_t;

static ssize_t sbuf_fill(stdin_buf_t *sb) {
    if (sb->len >= sizeof(sb->buf)) return -1;
    ssize_t n;
    do {
        n = read(STDIN_FILENO, sb->buf + sb->len, sizeof(sb->buf) - sb->len);
    } while (n < 0 && errno == EINTR);
    if (n > 0) sb->len += (size_t)n;
    return n;
}

static int sbuf_readline(stdin_buf_t *sb, char *out, size_t out_cap) {
    for (;;) {
        for (size_t i = 0; i < sb->len; i++) {
            if (sb->buf[i] == '\n') {
                if (i >= out_cap) return -1;
                memcpy(out, sb->buf, i);
                out[i] = '\0';
                if (i > 0 && out[i - 1] == '\r') out[i - 1] = '\0';
                size_t rem = sb->len - (i + 1);
                if (rem > 0) memmove(sb->buf, sb->buf + i + 1, rem);
                sb->len = rem;
                return 1;
            }
        }
        ssize_t n = sbuf_fill(sb);
        if (n < 0) return -1;
        if (n == 0) {
            if (sb->len == 0) return 0;
            if (sb->len >= out_cap) return -1;
            memcpy(out, sb->buf, sb->len);
            out[sb->len] = '\0';
            sb->len = 0;
            return 1;
        }
    }
}

static int sbuf_read_exact(stdin_buf_t *sb, char *out, size_t need) {
    size_t off = 0;
    while (off < need) {
        if (sb->len > 0) {
            size_t take = need - off;
            if (take > sb->len) take = sb->len;
            memcpy(out + off, sb->buf, take);
            off += take;
            size_t rem = sb->len - take;
            if (rem > 0) memmove(sb->buf, sb->buf + take, rem);
            memset_s(sb->buf + rem, sizeof(sb->buf) - rem, 0, sizeof(sb->buf) - rem);
            sb->len = rem;
            continue;
        }
        ssize_t n = sbuf_fill(sb);
        if (n <= 0) return -1;
    }
    return 0;
}

static int cmd_serve(const char *sock_path, int verify_root) {
    signal(SIGPIPE, SIG_IGN);
    int fd = -1;
    uint64_t seq = 0;
    vhid_state_t st = {0};
    stdin_buf_t sb;
    memset(&sb, 0, sizeof(sb));

    /* Attach virtual keyboard persistently once at startup if daemon is already online. */
    (void)vhid_ensure_ready(&fd, &seq, &st, sock_path, verify_root, 1500);

    for (;;) {
        if (sb.len == 0) {
            struct pollfd pfds[2];
            nfds_t nfds = 0;
            pfds[nfds++] = (struct pollfd){ .fd = STDIN_FILENO, .events = POLLIN, .revents = 0 };
            if (fd >= 0) {
                pfds[nfds++] = (struct pollfd){ .fd = fd, .events = POLLIN, .revents = 0 };
            }
            int pr = poll(pfds, nfds, -1);
            if (pr < 0) {
                if (errno == EINTR) continue;
                break;
            }
            if (fd >= 0 && nfds > 1 && (pfds[1].revents & (POLLIN | POLLHUP | POLLERR))) {
                int rc;
                while ((rc = pump_once(fd, &st, 0)) > 0) {}
                if (rc < 0) {
                    vhid_reset_conn(&fd, &seq, &st);
                }
            }
            if (!(pfds[0].revents & (POLLIN | POLLHUP | POLLERR))) {
                continue;
            }
        }

        char line[256];
        int rl = sbuf_readline(&sb, line, sizeof(line));
        if (rl <= 0) break;

        if (strcmp(line, "STATUS") == 0) {
            (void)vhid_ensure_ready(&fd, &seq, &st, sock_path, verify_root, 1500);
            print_status_json(fd >= 0, &st);
        } else if (strncmp(line, "TYPE ", 5) == 0) {
            int enter = 0, clear_first = 0, caps = -1;
            unsigned int slen_u = 0, kbd_type = 40;
            int consumed = 0;
            char layout_id[129] = "";
            int bad_req = 0;
            if (sscanf(line + 5, "%d %d %d %u%n", &enter, &clear_first, &caps, &slen_u, &consumed) < 4 ||
                (enter != 0 && enter != 1) || (clear_first != 0 && clear_first != 1) ||
                caps < -1 || caps > 1 || slen_u < 1 || slen_u > MAX_SECRET_LEN) {
                bad_req = 1;
            } else {
                const char *tail = line + 5 + consumed;
                while (*tail == ' ') tail++;
                if (*tail != '\0') {
                    int kcons = 0;
                    if (sscanf(tail, "%u%n", &kbd_type, &kcons) < 1) {
                        bad_req = 1;
                    } else {
                        const char *lptr = tail + kcons;
                        while (*lptr == ' ') lptr++;
                        strlcpy(layout_id, lptr, sizeof(layout_id));
                    }
                }
            }
            if (bad_req) {
                printf("{\"ok\": false, \"error\": \"invalid type request\"}\n");
                fflush(stdout);
                break;
            }
            size_t slen = (size_t)slen_u;
            char secret[MAX_SECRET_LEN + 1];
            if (sbuf_read_exact(&sb, secret, slen) != 0) {
                memset_s(secret, sizeof(secret), 0, sizeof(secret));
                break;
            }
            secret[slen] = '\0';

            key_ev_t seq_keys[MAX_KEY_SEQ];
            size_t nkeys = 0;
            int enc_ok = encode_secret_to_keys(secret, slen, clear_first, enter, caps,
                                               layout_id, kbd_type, seq_keys, &nkeys);
            memset_s(secret, sizeof(secret), 0, sizeof(secret));
            if (enc_ok != 0) {
                memset_s(seq_keys, sizeof(seq_keys), 0, sizeof(seq_keys));
                printf("{\"ok\": false, \"error\": \"unsupported character in secret for current keyboard layout\"}\n");
                fflush(stdout);
                continue;
            }

            int was_ready = st.keyboard_ready;
            if (vhid_ensure_ready(&fd, &seq, &st, sock_path, verify_root, 2500) != 0) {
                memset_s(seq_keys, sizeof(seq_keys), 0, sizeof(seq_keys));
                printf("{\"ok\": false, \"error\": \"%s\"}\n",
                       fd < 0 ? "VirtualHID daemon not reachable" : "VirtualHID keyboard not ready");
                fflush(stdout);
                continue;
            }
            if (!was_ready) {
                /* Brief settle only on fresh virtual USB keyboard attach. */
                sleep_ms(120);
            }
            int rc = emit_key_sequence(fd, &seq, &st, seq_keys, nkeys);
            memset_s(seq_keys, sizeof(seq_keys), 0, sizeof(seq_keys));
            if (rc != 0) {
                vhid_reset_conn(&fd, &seq, &st);
                printf("{\"ok\": false, \"error\": \"VirtualHID write failed\"}\n");
                fflush(stdout);
                continue;
            }
            printf("{\"ok\": true}\n");
            fflush(stdout);
        } else if (strcmp(line, "QUIT") == 0) {
            break;
        } else {
            printf("{\"ok\": false, \"error\": \"unknown command\"}\n");
            fflush(stdout);
        }
    }

    memset_s(&sb, sizeof(sb), 0, sizeof(sb));
    if (fd >= 0) {
        (void)send_proto_req(fd, &seq, REQ_KBD_RESET, NULL, 0);
        (void)pump_once(fd, &st, 20);
        close(fd);
    }
    return 0;
}

extern int yogafp_verify_secure_target(void);

int main(int argc, char **argv) {
    int mode_check = 0, mode_type = 0, mode_locked = 0, mode_secure = 0, mode_serve = 0, mode_layout = 0, mode_verify_target = 0;
    int enter = 0, clear_first = 0, dry_run = 0;
    int caps_override = -1;
    uint32_t kbd_type = 40;
    const char *layout_id = NULL;
    const char *sock_path = DEFAULT_VHID_SOCK;
    int verify_root = 1;

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--check") == 0) mode_check = 1;
        else if (strcmp(argv[i], "--serve") == 0) mode_serve = 1;
        else if (strcmp(argv[i], "--type") == 0) mode_type = 1;
        else if (strcmp(argv[i], "--layout-info") == 0) mode_layout = 1;
        else if (strcmp(argv[i], "--verify-secure-target") == 0) mode_verify_target = 1;
        else if (strcmp(argv[i], "--is-locked") == 0) mode_locked = 1;
        else if (strcmp(argv[i], "--is-secure-input") == 0) mode_secure = 1;
        else if (strcmp(argv[i], "--enter") == 0) enter = 1;
        else if (strcmp(argv[i], "--clear-first") == 0) clear_first = 1;
        else if (strcmp(argv[i], "--dry-run") == 0) dry_run = 1;
        else if (strcmp(argv[i], "--caps=0") == 0) caps_override = 0;
        else if (strcmp(argv[i], "--caps=1") == 0) caps_override = 1;
        else if (strcmp(argv[i], "--layout") == 0 && i + 1 < argc) {
            layout_id = argv[++i];
        } else if (strcmp(argv[i], "--kbd-type") == 0 && i + 1 < argc) {
            kbd_type = (uint32_t)strtoul(argv[++i], NULL, 10);
        } else if (strcmp(argv[i], "--socket") == 0 && i + 1 < argc) {
            sock_path = argv[++i];
            verify_root = (strcmp(sock_path, DEFAULT_VHID_SOCK) == 0);
        } else {
            fprintf(stderr, "unknown option: %s\n", argv[i]);
            return 2;
        }
    }

    if (mode_locked) return cmd_is_locked();
    if (mode_secure) return cmd_is_secure_input();
    if (mode_verify_target) return yogafp_verify_secure_target();
    if (mode_layout) return cmd_layout_info();
    if (mode_serve) return cmd_serve(sock_path, verify_root);

    if (mode_check) {
        vhid_state_t st = {0};
        int fd = vhid_connect(sock_path, verify_root);
        if (fd < 0) {
            print_status_json(0, &st);
            return 1;
        }
        uint64_t seq = 0;
        int init_rc = vhid_init_wait(fd, &seq, &st, 2000);
        close(fd);
        print_status_json(init_rc >= 0, &st);
        return init_rc == 0 ? 0 : 1;
    }

    if (!mode_type) {
        fprintf(stderr, "usage: yogafp-vhid --check | --serve | --type [--enter] [--clear-first] | --is-locked\n");
        return 2;
    }

    char secret[MAX_SECRET_LEN + 1];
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

    key_ev_t seq_keys[MAX_KEY_SEQ];
    size_t nkeys = 0;
    int enc_rc = encode_secret_to_keys(secret, slen, clear_first, enter, caps_override,
                                       layout_id, kbd_type, seq_keys, &nkeys);
    memset_s(secret, sizeof(secret), 0, sizeof(secret));
    if (enc_rc != 0) {
        memset_s(seq_keys, sizeof(seq_keys), 0, sizeof(seq_keys));
        fprintf(stderr, "unsupported character in secret for current keyboard layout\n");
        return 2;
    }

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

    sleep_ms(150);
    int rc = (emit_key_sequence(fd, &seq, &st, seq_keys, nkeys) == 0) ? 0 : 1;
    close(fd);
    memset_s(seq_keys, sizeof(seq_keys), 0, sizeof(seq_keys));
    return rc;
}
