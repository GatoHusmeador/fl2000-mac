// Ask an FL2000 to read the 4 ID bytes of an HDMI bridge (IT66121 expected: 54 49 12 x6)
// through its I2C command registers. Touches only 0x8020 (I2C command/status) and 0x8024
// (I2C read data). Never reads 0x8000 (read-to-clear) and never touches SPI/EEPROM.
// Register layout from github.com/klogg/fl2000_drm (read for documentation only).
#include <libusb.h>
#include <stdint.h>
#include <stdio.h>
#include <unistd.h>

#define REG_I2C_SC 0x8020
#define REG_I2C_RD 0x8024
#define SC_I2C_DONE (1u << 31)
#define SC_I2C_STATUS_MASK (0xFu << 24)
#define SC_MONITOR_DETECT (1u << 28)
#define SC_EDID_DETECT (1u << 30)

static libusb_device_handle *h;

static int rd(uint16_t reg, uint32_t *v) {
    unsigned char b[4];
    int r = libusb_control_transfer(h, 0xC0, 0x40, 0, reg, b, 4, 1000);
    if (r != 4) return r < 0 ? r : -1;
    *v = b[0] | b[1] << 8 | b[2] << 16 | (uint32_t)b[3] << 24;
    return 0;
}
static int wr(uint16_t reg, uint32_t v) {
    unsigned char b[4] = {v, v >> 8, v >> 16, v >> 24};
    int r = libusb_control_transfer(h, 0x40, 0x41, 0, reg, b, 4, 1000);
    return r == 4 ? 0 : (r < 0 ? r : -1);
}

static int i2c_read_dword(unsigned addr, unsigned off, uint32_t *out) {
    // Same command word the Linux driver builds: addr[6:0], read=bit7, offset[15:8],
    // plus the two detect-enable bits (they read back clear, so they're set every time).
    uint32_t cmd = SC_MONITOR_DETECT | SC_EDID_DETECT | (addr & 0x7f) | (1u << 7) | ((off & 0xff) << 8);
    int r = wr(REG_I2C_SC, cmd);
    if (r) return r;
    uint32_t st = 0;
    for (int i = 0; i < 100; i++) {
        usleep(10000);
        if ((r = rd(REG_I2C_SC, &st))) return r;
        if (st & SC_I2C_DONE) break;
    }
    printf("  addr 0x%02x: status reg = 0x%08x (done=%d i2c_status=%u)\n", addr, st,
           !!(st & SC_I2C_DONE), (st & SC_I2C_STATUS_MASK) >> 24);
    if (!(st & SC_I2C_DONE) || (st & SC_I2C_STATUS_MASK)) return -2;
    return rd(REG_I2C_RD, out);
}

int main(void) {
    libusb_context *ctx;
    if (libusb_init(&ctx)) return 1;
    h = libusb_open_device_with_vid_pid(ctx, 0x1d5c, 0x2000);
    if (!h) { puts("cannot open FL2000 (is it plugged in?)"); return 2; }
    unsigned addrs[] = {0x4c, 0x4d};
    for (int i = 0; i < 2; i++) {
        uint32_t v;
        int r = i2c_read_dword(addrs[i], 0x00, &v);
        if (r) { printf("  addr 0x%02x: read failed (%d: %s)\n", addrs[i], r, r < 0 ? libusb_error_name(r) : "i2c"); continue; }
        printf("  addr 0x%02x: ID bytes %02x %02x %02x %02x%s\n", addrs[i], v & 0xff, (v >> 8) & 0xff,
               (v >> 16) & 0xff, v >> 24,
               ((v & 0xff) == 0x54 && ((v >> 8) & 0xff) == 0x49) ? "   <- ITE ('TI') vendor ID" : "");
    }
    libusb_close(h);
    libusb_exit(ctx);
    return 0;
}
