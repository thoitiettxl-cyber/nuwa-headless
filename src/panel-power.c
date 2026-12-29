#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <unistd.h>
#include <linux/android/binder.h>

#define ALIGN4(x) (((x) + 3u) & ~3u)
#define ALIGN8(x) (((x) + 7u) & ~7u)

/* HWC2 Error::NO_RESOURCES = 5 */
#define HWC_ERR_NO_RESOURCES 5
#define HWC_POWER_OFF 0
#define HWC_POWER_ON  2

struct hidl_string {
    uint64_t buffer;
    uint32_t size;
    uint32_t owns_buffer;
};

static int binder_fd = -1;
static void *binder_map = NULL;
static const size_t MAP_SIZE = 256 * 1024;

static int binder_ioctl(unsigned long req, void *arg) {
    int rc;
    do {
        rc = ioctl(binder_fd, req, arg);
    } while (rc < 0 && errno == EINTR);
    return rc;
}

static int hwbinder_open(void) {
    binder_fd = open("/dev/hwbinder", O_RDWR | O_CLOEXEC);
    if (binder_fd < 0) {
        perror("open /dev/hwbinder");
        return -1;
    }
    struct binder_version ver;
    memset(&ver, 0, sizeof(ver));
    if (binder_ioctl(BINDER_VERSION, &ver) < 0) {
        perror("BINDER_VERSION");
        return -1;
    }
    if (ver.protocol_version != BINDER_CURRENT_PROTOCOL_VERSION) {
        fprintf(stderr, "protocol_version=%d expected=%d\n",
                ver.protocol_version, BINDER_CURRENT_PROTOCOL_VERSION);
        return -1;
    }
    uint32_t max_threads = 0;
    (void)binder_ioctl(BINDER_SET_MAX_THREADS, &max_threads);
    binder_map = mmap(NULL, MAP_SIZE, PROT_READ, MAP_PRIVATE, binder_fd, 0);
    if (binder_map == MAP_FAILED) {
        binder_map = NULL;
        perror("mmap");
        return -1;
    }
    return 0;
}

static void hwbinder_close(void) {
    if (binder_map) {
        munmap(binder_map, MAP_SIZE);
        binder_map = NULL;
    }
    if (binder_fd >= 0) {
        close(binder_fd);
        binder_fd = -1;
    }
}

static void hwbinder_cmd_u32(uint32_t cmd, uint32_t val) {
    uint32_t buf[2] = { cmd, val };
    struct binder_write_read bwr;
    memset(&bwr, 0, sizeof(bwr));
    bwr.write_size = sizeof(buf);
    bwr.write_buffer = (uintptr_t)buf;
    (void)binder_ioctl(BINDER_WRITE_READ, &bwr);
}

static void hwbinder_free_buf(binder_uintptr_t ptr) {
    struct {
        uint32_t cmd;
        binder_uintptr_t ptr;
    } __attribute__((packed)) msg = { BC_FREE_BUFFER, ptr };
    struct binder_write_read bwr;
    memset(&bwr, 0, sizeof(bwr));
    bwr.write_size = sizeof(msg);
    bwr.write_buffer = (uintptr_t)&msg;
    (void)binder_ioctl(BINDER_WRITE_READ, &bwr);
}

static int hwbinder_transact(
    uint32_t handle, uint32_t code,
    const void *data, size_t data_size,
    const binder_size_t *offsets, size_t offsets_size,
    size_t buffers_size,
    struct binder_transaction_data *reply_out
) {
    struct {
        uint32_t cmd;
        struct binder_transaction_data_sg sg;
    } __attribute__((packed)) req;
    memset(&req, 0, sizeof(req));
    req.cmd = buffers_size ? BC_TRANSACTION_SG : BC_TRANSACTION;
    req.sg.transaction_data.target.handle = handle;
    req.sg.transaction_data.code = code;
    req.sg.transaction_data.flags = 0;
    req.sg.transaction_data.data_size = data_size;
    req.sg.transaction_data.offsets_size = offsets_size;
    req.sg.transaction_data.data.ptr.buffer = (uintptr_t)data;
    req.sg.transaction_data.data.ptr.offsets = (uintptr_t)offsets;
    req.sg.buffers_size = buffers_size;

    uint8_t rbuf[4096];
    int sent = 0;
    for (;;) {
        struct binder_write_read bwr;
        memset(&bwr, 0, sizeof(bwr));
        if (!sent) {
            bwr.write_size = buffers_size
                ? sizeof(req)
                : (sizeof(uint32_t) + sizeof(struct binder_transaction_data));
            bwr.write_buffer = (uintptr_t)&req;
            sent = 1;
        }
        bwr.read_size = sizeof(rbuf);
        bwr.read_buffer = (uintptr_t)rbuf;
        if (binder_ioctl(BINDER_WRITE_READ, &bwr) < 0) {
            perror("BINDER_WRITE_READ");
            return -1;
        }
        size_t pos = 0;
        while (pos + 4 <= bwr.read_consumed) {
            uint32_t cmd;
            memcpy(&cmd, rbuf + pos, 4);
            pos += 4;
            switch (cmd) {
                case BR_NOOP:
                case BR_TRANSACTION_COMPLETE:
                case BR_SPAWN_LOOPER:
                case BR_FINISHED:
                    break;
                case BR_INCREFS:
                case BR_ACQUIRE:
                case BR_RELEASE:
                case BR_DECREFS:
                    if (pos + sizeof(struct binder_ptr_cookie) > bwr.read_consumed)
                        return -1;
                    pos += sizeof(struct binder_ptr_cookie);
                    break;
                case BR_DEAD_BINDER:
                case BR_CLEAR_DEATH_NOTIFICATION_DONE:
                    if (pos + sizeof(binder_uintptr_t) > bwr.read_consumed)
                        return -1;
                    pos += sizeof(binder_uintptr_t);
                    break;
                case BR_REPLY: {
                    struct binder_transaction_data tr;
                    if (pos + sizeof(tr) > bwr.read_consumed)
                        return -1;
                    memcpy(&tr, rbuf + pos, sizeof(tr));
                    *reply_out = tr;
                    return 0;
                }
                case BR_FAILED_REPLY:
                    fprintf(stderr, "BR_FAILED_REPLY\n");
                    return -1;
                case BR_DEAD_REPLY:
                    fprintf(stderr, "BR_DEAD_REPLY\n");
                    return -1;
                case BR_ERROR: {
                    int32_t err = 0;
                    if (pos + 4 <= bwr.read_consumed)
                        memcpy(&err, rbuf + pos, 4);
                    fprintf(stderr, "BR_ERROR %d\n", err);
                    return -1;
                }
                default:
                    fprintf(stderr, "Unexpected BR cmd 0x%x\n", cmd);
                    return -1;
            }
        }
    }
}

static size_t append_iface_token(uint8_t *buf, size_t cap, const char *iface) {
    size_t len = strlen(iface) + 1;
    size_t padded = ALIGN4(len);
    if (padded > cap) return 0;
    memset(buf, 0, padded);
    memcpy(buf, iface, len);
    return padded;
}

static int get_service(const char *fqname, const char *inst, uint32_t *handle_out) {
    uint8_t data[512];
    binder_size_t offsets[4];
    memset(data, 0, sizeof(data));

    size_t pos = append_iface_token(data, sizeof(data), "android.hidl.manager@1.0::IServiceManager");
    if (pos == 0 || pos + 4 * sizeof(struct binder_buffer_object) > sizeof(data))
        return -1;

    struct hidl_string s1 = { (uintptr_t)fqname, (uint32_t)strlen(fqname), 0 };
    struct hidl_string s2 = { (uintptr_t)inst, (uint32_t)strlen(inst), 0 };

    struct binder_buffer_object bbo[4];
    memset(bbo, 0, sizeof(bbo));

    bbo[0].hdr.type = BINDER_TYPE_PTR;
    bbo[0].buffer = (uintptr_t)&s1;
    bbo[0].length = sizeof(s1);

    bbo[1].hdr.type = BINDER_TYPE_PTR;
    bbo[1].flags = BINDER_BUFFER_FLAG_HAS_PARENT;
    bbo[1].buffer = (uintptr_t)fqname;
    bbo[1].length = strlen(fqname) + 1;
    bbo[1].parent = 0;
    bbo[1].parent_offset = 0;

    bbo[2].hdr.type = BINDER_TYPE_PTR;
    bbo[2].buffer = (uintptr_t)&s2;
    bbo[2].length = sizeof(s2);

    bbo[3].hdr.type = BINDER_TYPE_PTR;
    bbo[3].flags = BINDER_BUFFER_FLAG_HAS_PARENT;
    bbo[3].buffer = (uintptr_t)inst;
    bbo[3].length = strlen(inst) + 1;
    bbo[3].parent = 2;
    bbo[3].parent_offset = 0;

    for (int i = 0; i < 4; i++) {
        offsets[i] = pos;
        memcpy(data + pos, &bbo[i], sizeof(bbo[i]));
        pos += sizeof(bbo[i]);
    }
    size_t buf_sz = ALIGN8(sizeof(s1)) + ALIGN8(strlen(fqname) + 1)
                  + ALIGN8(sizeof(s2)) + ALIGN8(strlen(inst) + 1);

    struct binder_transaction_data rep;
    memset(&rep, 0, sizeof(rep));
    if (hwbinder_transact(0, 1, data, pos, offsets, sizeof(offsets), buf_sz, &rep) < 0)
        return -1;

    const uint8_t *rdata = (const uint8_t *)(uintptr_t)rep.data.ptr.buffer;
    const binder_size_t *roff = (const binder_size_t *)(uintptr_t)rep.data.ptr.offsets;
    int32_t st = -1;
    if (rep.data_size >= 4) memcpy(&st, rdata, 4);
    if (st != 0 || rep.offsets_size < sizeof(binder_size_t) ||
        roff[0] + sizeof(struct flat_binder_object) > rep.data_size) {
        fprintf(stderr, "IServiceManager::get failed status=%d offsets=%llu data=%llu\n",
                st, (unsigned long long)rep.offsets_size, (unsigned long long)rep.data_size);
        hwbinder_free_buf(rep.data.ptr.buffer);
        return -1;
    }
    struct flat_binder_object fbo;
    memcpy(&fbo, rdata + roff[0], sizeof(fbo));
    if (fbo.hdr.type != BINDER_TYPE_HANDLE) {
        fprintf(stderr, "Expected BINDER_TYPE_HANDLE, got 0x%x\n", fbo.hdr.type);
        hwbinder_free_buf(rep.data.ptr.buffer);
        return -1;
    }
    uint32_t h = fbo.handle;
    hwbinder_cmd_u32(BC_ACQUIRE, h);
    hwbinder_free_buf(rep.data.ptr.buffer);
    *handle_out = h;
    return 0;
}

static int do_dump(uint32_t h_composer) {
    uint8_t data[128];
    size_t pos = append_iface_token(data, sizeof(data), "android.hardware.graphics.composer@2.1::IComposer");

    struct binder_transaction_data rep;
    memset(&rep, 0, sizeof(rep));
    if (hwbinder_transact(h_composer, 2, data, pos, NULL, 0, 0, &rep) < 0)
        return 1;

    const uint8_t *rdata = (const uint8_t *)(uintptr_t)rep.data.ptr.buffer;
    const binder_size_t *roff = (const binder_size_t *)(uintptr_t)rep.data.ptr.offsets;
    int32_t st = -1;
    if (rep.data_size >= 4) memcpy(&st, rdata, 4);
    int rc = 1;
    if (st == 0 && rep.offsets_size >= sizeof(binder_size_t) &&
        roff[0] + sizeof(struct binder_buffer_object) <= rep.data_size) {
        struct binder_buffer_object bbo;
        memcpy(&bbo, rdata + roff[0], sizeof(bbo));
        if (bbo.hdr.type == BINDER_TYPE_PTR && bbo.length >= sizeof(struct hidl_string)) {
            const struct hidl_string *hs = (const struct hidl_string *)(uintptr_t)bbo.buffer;
            const char *s = (const char *)(uintptr_t)hs->buffer;
            if (s) {
                fwrite(s, 1, hs->size, stdout);
                if (hs->size == 0 || s[hs->size - 1] != '\n') putchar('\n');
            }
            rc = 0;
        }
    } else {
        fprintf(stderr, "dumpDebugInfo failed status=%d\n", st);
    }
    hwbinder_free_buf(rep.data.ptr.buffer);
    return rc;
}

static int do_set_power(uint32_t h_composer, uint64_t display, int32_t mode) {
    uint8_t data[128];
    size_t pos = append_iface_token(data, sizeof(data), "android.hardware.graphics.composer@2.1::IComposer");

    /* TX 3: IComposer::createClient */
    struct binder_transaction_data rep;
    memset(&rep, 0, sizeof(rep));
    if (hwbinder_transact(h_composer, 3, data, pos, NULL, 0, 0, &rep) < 0)
        return 1;

    const uint8_t *rdata = (const uint8_t *)(uintptr_t)rep.data.ptr.buffer;
    const binder_size_t *roff = (const binder_size_t *)(uintptr_t)rep.data.ptr.offsets;
    int32_t st = -1, err = -1;
    if (rep.data_size >= 8) {
        memcpy(&st, rdata, 4);
        memcpy(&err, rdata + 4, 4);
    }
    if (st != 0 || err != 0 || rep.offsets_size < sizeof(binder_size_t) ||
        roff[0] + sizeof(struct flat_binder_object) > rep.data_size) {
        fprintf(stderr, "createClient failed status=%d error=%d\n", st, err);
        hwbinder_free_buf(rep.data.ptr.buffer);
        return (st == 0 && err == HWC_ERR_NO_RESOURCES) ? HWC_ERR_NO_RESOURCES : 1;
    }
    struct flat_binder_object fbo;
    memcpy(&fbo, rdata + roff[0], sizeof(fbo));
    if (fbo.hdr.type != BINDER_TYPE_HANDLE) {
        fprintf(stderr, "createClient invalid binder type 0x%x\n", fbo.hdr.type);
        hwbinder_free_buf(rep.data.ptr.buffer);
        return 1;
    }
    uint32_t h_client = fbo.handle;
    hwbinder_cmd_u32(BC_ACQUIRE, h_client);
    hwbinder_free_buf(rep.data.ptr.buffer);

    /* TX 19 (0x13): IComposerClient::setPowerMode(uint64 display, PowerMode mode) */
    pos = append_iface_token(data, sizeof(data), "android.hardware.graphics.composer@2.1::IComposerClient");
    memcpy(data + pos, &display, 8); pos += 8;
    memcpy(data + pos, &mode, 4); pos += 4;

    memset(&rep, 0, sizeof(rep));
    int rc = 1;
    if (hwbinder_transact(h_client, 19, data, pos, NULL, 0, 0, &rep) == 0) {
        rdata = (const uint8_t *)(uintptr_t)rep.data.ptr.buffer;
        st = -1;
        err = -1;
        if (rep.data_size >= 8) {
            memcpy(&st, rdata, 4);
            memcpy(&err, rdata + 4, 4);
        }
        hwbinder_free_buf(rep.data.ptr.buffer);
        if (st == 0 && err == 0) {
            rc = 0;
        } else {
            fprintf(stderr, "setPowerMode(%llu, %d) failed status=%d error=%d\n",
                    (unsigned long long)display, mode, st, err);
        }
    }

    hwbinder_cmd_u32(BC_RELEASE, h_client);
    return rc;
}

int main(int argc, char **argv) {
    if (argc != 2 ||
        (strcmp(argv[1], "off") != 0 &&
         strcmp(argv[1], "on") != 0 &&
         strcmp(argv[1], "dump") != 0)) {
        fprintf(stderr, "Usage: %s {off|on|dump}\n", argv[0]);
        return 2;
    }

    alarm(5);

    if (hwbinder_open() < 0)
        return 1;

    uint32_t h_composer = 0;
    if (get_service("android.hardware.graphics.composer@2.1::IComposer", "default", &h_composer) < 0) {
        hwbinder_close();
        return 1;
    }

    int rc;
    if (strcmp(argv[1], "dump") == 0) {
        rc = do_dump(h_composer);
    } else if (strcmp(argv[1], "off") == 0) {
        rc = do_set_power(h_composer, 0, HWC_POWER_OFF);
    } else {
        rc = do_set_power(h_composer, 0, HWC_POWER_ON);
    }

    hwbinder_cmd_u32(BC_RELEASE, h_composer);
    hwbinder_close();
    return rc;
}
