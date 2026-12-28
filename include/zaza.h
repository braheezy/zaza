#ifndef ZAZA_H
#define ZAZA_H
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define ZAZA_API_VERSION 1
#define ZAZA_WIDTH 240
#define ZAZA_HEIGHT 160
#define ZAZA_SAMPLE_RATE 32768

enum zaza_button {
    ZAZA_A = 1, ZAZA_B = 2, ZAZA_SELECT = 4, ZAZA_START = 8,
    ZAZA_RIGHT = 16, ZAZA_LEFT = 32, ZAZA_UP = 64, ZAZA_DOWN = 128,
    ZAZA_R = 256, ZAZA_L = 512
};

typedef struct zaza zaza_t;
uint32_t zaza_api_version(void);

/* Use each handle on one thread, including destruction. Creation returns
   NULL on failure. Destroy accepts NULL and invalidates all borrowed data. */
zaza_t *zaza_create(void);
void zaza_destroy(zaza_t *emu);

/* All int results are zero on success and -1 on failure. Load copies the
   ROM and starts a fresh cartridge. Reset preserves cartridge save data.
   Pass the complete held button mask each frame, or zero to release all. */
int zaza_load_rom(zaza_t *emu, const uint8_t *data, size_t len);
int zaza_reset(zaza_t *emu);
int zaza_run_frame(zaza_t *emu, uint16_t buttons);

/* Borrowed output from the last successful frame, NULL before the first.
   Copy before running again, resetting, loading a ROM or restoring state.
   Pixels are packed RGBA bytes in top-to-bottom row order. Audio is native
   signed 16-bit interleaved L,R. frames counts stereo pairs and may be zero. */
const uint8_t *zaza_framebuffer(const zaza_t *emu);
const int16_t *zaza_audio(const zaza_t *emu, size_t *frames);

/* Mutable battery bytes, NULL and zero size if absent. EEPROM reserves 8 KiB.
   Restore after ROM load before stepping. Requery after reset or state/ROM load.
   Never free borrowed pointers. */
uint8_t *zaza_save_data(zaza_t *emu, size_t *size);

/* Allocate capacity bytes. Save returns the actual portable state length
   or zero on failure. Pass only the written bytes back to load. */
size_t zaza_state_capacity(void);
size_t zaza_save_state(zaza_t *emu, uint8_t *out, size_t capacity);
int zaza_load_state(zaza_t *emu, const uint8_t *data, size_t len);

#ifdef __cplusplus
}
#endif
#endif
