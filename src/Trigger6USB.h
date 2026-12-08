#ifndef TRIGGER6_USB_H
#define TRIGGER6_USB_H

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct Trigger6Context Trigger6Context;

Trigger6Context *t6_open(void);
void t6_close(Trigger6Context *ctx);
int t6_panel_width(Trigger6Context *ctx);
int t6_panel_height(Trigger6Context *ctx);
bool t6_set_power(Trigger6Context *ctx, bool on);
bool t6_send_bgra_frame(Trigger6Context *ctx, const uint8_t *bgra, int src_w, int src_h, int src_stride, int rotate_deg);
bool t6_send_jpeg_frame(Trigger6Context *ctx, const uint8_t *jpg, size_t jpg_len);

#ifdef __cplusplus
}
#endif

#endif
