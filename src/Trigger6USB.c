#include "Trigger6USB.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/usb/IOUSBLib.h>
#include <CoreFoundation/CoreFoundation.h>

#define T6_CMD_FLIP_PRIMARY 3
#define T6_FMT_NV12         6
#define T6_FMT_BGR24        9
#define T6_FMT_JPEG         13
#define T6_FLAG_RESET       0x80
#define T6_JPEG_PADDING     1024
#define T6_ALIGN32(x)       (((x) + 31) & ~31)

typedef struct __attribute__((packed)) {
    uint32_t pixel_clock_khz;
    uint16_t refresh_rate_hz;
    uint16_t line_total_pixels;
    uint16_t line_active_pixels;
    uint16_t line_active_plus_fp;
    uint16_t line_sync_width;
    uint16_t frame_total_lines;
    uint16_t frame_active_lines;
    uint16_t frame_active_plus_fp;
    uint16_t frame_sync_width;
    uint16_t unk8;
    uint16_t unk9;
    uint16_t unk10;
    uint8_t sync_pol0;
    uint8_t sync_pol1;
    uint16_t unk11;
} trigger6_mode_t;

typedef struct __attribute__((packed)) {
    uint32_t signature;
    uint32_t payload_length;
    uint32_t payload_address;
    uint32_t packet_length;
    uint32_t bytes_written;
    uint32_t output_index;
    uint32_t reserved[2];
} t6_bulk_header_t;

typedef struct __attribute__((packed)) {
    uint32_t command;
    uint32_t payload_size;
    uint32_t fence_id;
    uint32_t target_format;
    uint16_t y_pitch;
    uint16_t uv_pitch;
    uint32_t y_fb_offset;
    uint32_t u_offset;
    uint32_t v_offset;
    uint32_t source_format;
    uint8_t padding[11];
    uint8_t flag;
} t6_flip_header_t;

struct Trigger6Context {
    IOUSBDeviceInterface320 **dev;
    IOUSBInterfaceInterface300 **intf;
    trigger6_mode_t mode;
    int panel_w;
    int panel_h;
    uint32_t ram_mb;
    uint32_t cmd_base_addr;
    uint32_t cmd_limit_addr;
    uint32_t cmd_cursor_addr;
    uint32_t fb_slots[3];
    int fb_slot_index;
    uint64_t frame_seq;
    uint8_t *frame_buf;
    size_t frame_buf_size;
    uint32_t seq;
};

static int ctrl_in(IOUSBDeviceInterface320 **dev, uint8_t req, uint16_t val, uint16_t idx, void *buf, uint16_t len) {
    IOUSBDevRequest r = {0};
    r.bmRequestType = USBmakebmRequestType(kUSBIn, kUSBVendor, kUSBDevice);
    r.bRequest = req;
    r.wValue = val;
    r.wIndex = idx;
    r.wLength = len;
    r.pData = buf;
    IOReturn kr = (*dev)->DeviceRequest(dev, &r);
    return (kr == kIOReturnSuccess) ? (int)r.wLenDone : -1;
}

static int ctrl_out(IOUSBDeviceInterface320 **dev, uint8_t req, uint16_t val, uint16_t idx, void *buf, uint16_t len) {
    IOUSBDevRequest r = {0};
    r.bmRequestType = USBmakebmRequestType(kUSBOut, kUSBVendor, kUSBDevice);
    r.bRequest = req;
    r.wValue = val;
    r.wIndex = idx;
    r.wLength = len;
    r.pData = buf;
    IOReturn kr = (*dev)->DeviceRequest(dev, &r);
    return (kr == kIOReturnSuccess) ? 0 : -1;
}

Trigger6Context *t6_open(void) {
    CFMutableDictionaryRef matching = IOServiceMatching(kIOUSBDeviceClassName);
    SInt32 vid = 0x03f0, pid = 0x0182;
    CFNumberRef vN = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &vid);
    CFNumberRef pN = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &pid);
    CFDictionarySetValue(matching, CFSTR(kUSBVendorID), vN);
    CFDictionarySetValue(matching, CFSTR(kUSBProductID), pN);
    CFRelease(vN);
    CFRelease(pN);

    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, matching);
    if (!svc) {
        fprintf(stderr, "[T6] HP Engage 6.6 (03f0:0182) not found\n");
        return NULL;
    }

    IOCFPlugInInterface **plug = NULL;
    SInt32 score = 0;
    IOReturn kr = IOCreatePlugInInterfaceForService(svc, kIOUSBDeviceUserClientTypeID, kIOCFPlugInInterfaceID, &plug, &score);
    IOObjectRelease(svc);
    if (kr != kIOReturnSuccess || !plug) return NULL;

    IOUSBDeviceInterface320 **dev = NULL;
    HRESULT hr = (*plug)->QueryInterface(plug, CFUUIDGetUUIDBytes(kIOUSBDeviceInterfaceID320), (LPVOID *)&dev);
    (*plug)->Release(plug);
    if (hr != 0 || !dev) return NULL;

    if ((*dev)->USBDeviceOpen(dev) != kIOReturnSuccess) {
        fprintf(stderr, "[T6] Failed to open USB device (already in use?)\n");
        (*dev)->Release(dev);
        return NULL;
    }
    (*dev)->SetConfiguration(dev, 1);

    trigger6_mode_t mode0 = {0};
    if (ctrl_in(dev, 0x89, 0, 0, &mode0, sizeof(mode0)) != sizeof(mode0)) {
        fprintf(stderr, "[T6] Failed to read panel mode\n");
        (*dev)->USBDeviceClose(dev);
        (*dev)->Release(dev);
        return NULL;
    }

    uint8_t vram_mb = 48;
    if (ctrl_in(dev, 0x88, 0, 0, &vram_mb, 1) != 1 || vram_mb < 32) {
        vram_mb = 48;
    }

    ctrl_out(dev, 0x03, 0, 1, NULL, 0);
    ctrl_out(dev, 0x12, 0, 0, &mode0, sizeof(mode0));

    IOUSBFindInterfaceRequest ifReq = {
        kIOUSBFindInterfaceDontCare, kIOUSBFindInterfaceDontCare,
        kIOUSBFindInterfaceDontCare, kIOUSBFindInterfaceDontCare
    };
    io_iterator_t ifIter = 0;
    if ((*dev)->CreateInterfaceIterator(dev, &ifReq, &ifIter) != kIOReturnSuccess) {
        (*dev)->USBDeviceClose(dev);
        (*dev)->Release(dev);
        return NULL;
    }
    io_service_t ifSvc = IOIteratorNext(ifIter);
    IOObjectRelease(ifIter);
    if (!ifSvc) {
        (*dev)->USBDeviceClose(dev);
        (*dev)->Release(dev);
        return NULL;
    }

    IOCFPlugInInterface **ifPlug = NULL;
    IOCreatePlugInInterfaceForService(ifSvc, kIOUSBInterfaceUserClientTypeID, kIOCFPlugInInterfaceID, &ifPlug, &score);
    IOObjectRelease(ifSvc);
    if (!ifPlug) {
        (*dev)->USBDeviceClose(dev);
        (*dev)->Release(dev);
        return NULL;
    }

    IOUSBInterfaceInterface300 **intf = NULL;
    (*ifPlug)->QueryInterface(ifPlug, CFUUIDGetUUIDBytes(kIOUSBInterfaceInterfaceID300), (LPVOID *)&intf);
    (*ifPlug)->Release(ifPlug);
    if (!intf || (*intf)->USBInterfaceOpen(intf) != kIOReturnSuccess) {
        if (intf) (*intf)->Release(intf);
        (*dev)->USBDeviceClose(dev);
        (*dev)->Release(dev);
        return NULL;
    }

    Trigger6Context *ctx = calloc(1, sizeof(Trigger6Context));
    ctx->dev = dev;
    ctx->intf = intf;
    ctx->mode = mode0;
    ctx->panel_w = mode0.line_active_pixels;
    ctx->panel_h = mode0.frame_active_lines;
    ctx->ram_mb = vram_mb;

    // Triple-buffered JPEG->NV12 VRAM layout (48MB -> cmd 30..36MB, fb 36/40/44MB)
    uint32_t tmp = ctx->ram_mb - 18;
    ctx->cmd_base_addr = tmp * 1024u * 1024u;
    ctx->fb_slots[0] = (ctx->ram_mb - 12u) * 1024u * 1024u;
    ctx->fb_slots[1] = (ctx->ram_mb - 8u) * 1024u * 1024u;
    ctx->fb_slots[2] = (ctx->ram_mb - 4u) * 1024u * 1024u;
    ctx->cmd_limit_addr = ctx->fb_slots[0];
    ctx->cmd_cursor_addr = ctx->cmd_base_addr;
    ctx->fb_slot_index = 1;
    ctx->frame_seq = 0;

    ctx->frame_buf_size = sizeof(t6_flip_header_t) + (size_t)ctx->panel_w * ctx->panel_h * 3 + T6_JPEG_PADDING;
    ctx->frame_buf = calloc(1, ctx->frame_buf_size);
    ctx->seq = 1;

    fprintf(stderr, "[T6] Opened HP Engage 6.6 panel: %dx%d @ %uHz (VRAM %u MB)\n",
            ctx->panel_w, ctx->panel_h, mode0.refresh_rate_hz, ctx->ram_mb);
    return ctx;
}

void t6_close(Trigger6Context *ctx) {
    if (!ctx) return;
    if (ctx->intf) {
        (*ctx->intf)->USBInterfaceClose(ctx->intf);
        (*ctx->intf)->Release(ctx->intf);
    }
    if (ctx->dev) {
        (*ctx->dev)->USBDeviceClose(ctx->dev);
        (*ctx->dev)->Release(ctx->dev);
    }
    free(ctx->frame_buf);
    free(ctx);
}

int t6_panel_width(Trigger6Context *ctx) { return ctx ? ctx->panel_w : 0; }
int t6_panel_height(Trigger6Context *ctx) { return ctx ? ctx->panel_h : 0; }

bool t6_set_power(Trigger6Context *ctx, bool on) {
    if (!ctx || !ctx->dev) return false;
    if (!on) {
        int r = ctrl_out(ctx->dev, 0x03, 0, 0, NULL, 0);
        fprintf(stderr, "[T6] Display power OFF (ret=%d)\n", r);
        return r == 0;
    } else {
        int r1 = ctrl_out(ctx->dev, 0x03, 0, 1, NULL, 0);
        int r2 = ctrl_out(ctx->dev, 0x12, 0, 0, &ctx->mode, sizeof(ctx->mode));
        ctx->frame_seq = 0;
        ctx->cmd_cursor_addr = ctx->cmd_base_addr;
        fprintf(stderr, "[T6] Display power ON (r1=%d, r2=%d)\n", r1, r2);
        return (r1 == 0 && r2 == 0);
    }
}

bool t6_send_jpeg_frame(Trigger6Context *ctx, const uint8_t *jpg, size_t jpg_len) {
    if (!ctx || !jpg || jpg_len == 0) return false;

    uint32_t total_payload = (uint32_t)(sizeof(t6_flip_header_t) + jpg_len + T6_JPEG_PADDING);
    if (total_payload > ctx->frame_buf_size || total_payload > 3u * 1024u * 1024u) {
        return false;
    }

    uint32_t cmd_step = 1024u * 1024u;
    if (total_payload > 2u * 1024u * 1024u) cmd_step = 3u * 1024u * 1024u;
    else if (total_payload > 1024u * 1024u) cmd_step = 2u * 1024u * 1024u;

    bool wrapped = false;
    uint32_t cmd_addr = ctx->cmd_cursor_addr;
    if (cmd_addr + cmd_step > ctx->cmd_limit_addr) {
        cmd_addr = ctx->cmd_base_addr;
        wrapped = true;
    }

    int slot = (ctx->fb_slot_index + 1) % 3;
    uint32_t fb_addr = ctx->fb_slots[slot];
    uint8_t flag = (ctx->frame_seq < 10 || wrapped) ? T6_FLAG_RESET : 0;

    uint16_t y_pitch = (uint16_t)T6_ALIGN32(ctx->panel_w);
    uint32_t y_block_size = (uint32_t)y_pitch * (uint32_t)T6_ALIGN32(ctx->panel_h) + T6_JPEG_PADDING;

    t6_flip_header_t fh;
    memset(&fh, 0, sizeof(fh));
    fh.command = T6_CMD_FLIP_PRIMARY;
    fh.payload_size = total_payload - (uint32_t)sizeof(fh);
    fh.target_format = T6_FMT_NV12;
    fh.y_pitch = y_pitch;
    fh.uv_pitch = y_pitch;
    fh.y_fb_offset = fb_addr;
    fh.u_offset = fb_addr + y_block_size;
    fh.source_format = T6_FMT_JPEG;
    fh.flag = flag;

    memcpy(ctx->frame_buf, &fh, sizeof(fh));
    memcpy(ctx->frame_buf + sizeof(fh), jpg, jpg_len);
    memset(ctx->frame_buf + sizeof(fh) + jpg_len, 0, T6_JPEG_PADDING);

    t6_bulk_header_t bch;
    memset(&bch, 0, sizeof(bch));
    bch.signature = 0;
    bch.payload_length = total_payload;
    bch.payload_address = cmd_addr;
    bch.packet_length = total_payload;
    bch.bytes_written = 0;
    bch.output_index = 0;

    IOReturn kr = (*ctx->intf)->WritePipe(ctx->intf, 2, &bch, sizeof(bch));
    if (kr != kIOReturnSuccess) return false;
    kr = (*ctx->intf)->WritePipe(ctx->intf, 2, ctx->frame_buf, total_payload);
    if (kr != kIOReturnSuccess) return false;

    ctx->frame_seq++;
    ctx->cmd_cursor_addr = cmd_addr + cmd_step;
    ctx->fb_slot_index = slot;
    return true;
}

bool t6_send_bgra_frame(Trigger6Context *ctx, const uint8_t *bgra, int src_w, int src_h, int src_stride, int rotate_deg) {
    if (!ctx || !bgra) return false;
    const int pw = ctx->panel_w;
    const int ph = ctx->panel_h;
    const size_t total = sizeof(t6_flip_header_t) + (size_t)pw * ph * 3;

    t6_flip_header_t *hdr = (t6_flip_header_t *)ctx->frame_buf;
    memset(hdr, 0, sizeof(*hdr));
    hdr->command = T6_CMD_FLIP_PRIMARY;
    hdr->payload_size = (uint32_t)total;
    hdr->fence_id = ctx->seq++;
    hdr->target_format = T6_FMT_BGR24;
    hdr->y_pitch = (uint16_t)(pw * 3);
    hdr->uv_pitch = 0;
    hdr->y_fb_offset = 0x60;
    hdr->u_offset = 0x60;
    hdr->source_format = T6_FMT_BGR24;

    uint8_t *dst = ctx->frame_buf + sizeof(t6_flip_header_t);

    if (rotate_deg == 90 && src_w == ph && src_h == pw) {
        for (int py = 0; py < ph; py++) {
            uint8_t *drow = dst + (size_t)py * pw * 3;
            for (int px = 0; px < pw; px++) {
                int sx = py;
                int sy = (pw - 1) - px;
                const uint8_t *sp = bgra + (size_t)sy * src_stride + (size_t)sx * 4;
                drow[px * 3 + 0] = sp[0];
                drow[px * 3 + 1] = sp[1];
                drow[px * 3 + 2] = sp[2];
            }
        }
    } else if (rotate_deg == 270 && src_w == ph && src_h == pw) {
        for (int py = 0; py < ph; py++) {
            uint8_t *drow = dst + (size_t)py * pw * 3;
            int sx = (ph - 1) - py;
            for (int px = 0; px < pw; px++) {
                int sy = px;
                const uint8_t *sp = bgra + (size_t)sy * src_stride + (size_t)sx * 4;
                drow[px * 3 + 0] = sp[0];
                drow[px * 3 + 1] = sp[1];
                drow[px * 3 + 2] = sp[2];
            }
        }
    } else {
        for (int py = 0; py < ph; py++) {
            uint8_t *drow = dst + (size_t)py * pw * 3;
            int sx = (py * src_w) / ph;
            for (int px = 0; px < pw; px++) {
                int sy = ((pw - 1 - px) * src_h) / pw;
                const uint8_t *sp = bgra + (size_t)sy * src_stride + (size_t)sx * 4;
                drow[px * 3 + 0] = sp[0];
                drow[px * 3 + 1] = sp[1];
                drow[px * 3 + 2] = sp[2];
            }
        }
    }

    const size_t MAX_CHUNK = 0x19000;
    for (size_t offset = 0; offset < total; offset += MAX_CHUNK) {
        size_t len = (total - offset < MAX_CHUNK) ? (total - offset) : MAX_CHUNK;
        t6_bulk_header_t bch;
        memset(&bch, 0, sizeof(bch));
        bch.signature = 0;
        bch.payload_length = (uint32_t)total;
        bch.payload_address = 0x30;
        bch.packet_length = (uint32_t)len;
        bch.bytes_written = (uint32_t)offset;
        bch.output_index = 0;

        IOReturn kr = (*ctx->intf)->WritePipe(ctx->intf, 2, &bch, sizeof(bch));
        if (kr != kIOReturnSuccess) return false;
        kr = (*ctx->intf)->WritePipe(ctx->intf, 2, ctx->frame_buf + offset, (UInt32)len);
        if (kr != kIOReturnSuccess) return false;
    }
    return true;
}
