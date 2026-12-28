#include "zaza.h"
#include <assert.h>
#include <stdlib.h>
#include <string.h>

int main(void) {
    /* ARM branch to self followed by an SRAM marker. */
    uint8_t rom[1024] = "\xfe\xff\xff\xeaSRAM_V";
    assert(zaza_api_version() == ZAZA_API_VERSION);
    zaza_t *a = zaza_create(), *b = zaza_create();
    assert(a && b);
    assert(zaza_run_frame(a, 0) < 0);
    assert(zaza_load_rom(a, NULL, sizeof rom) < 0);
    assert(zaza_load_rom(a, rom, sizeof rom) == 0);
    assert(zaza_load_rom(b, rom, sizeof rom) == 0);
    memset(rom, 0, sizeof rom);
    assert(zaza_load_rom(a, rom, 1) < 0);
    assert(!zaza_framebuffer(a));
    assert(zaza_run_frame(a, 1024) < 0);
    assert(zaza_run_frame(a, ZAZA_RIGHT | ZAZA_A) == 0);
    const uint8_t *rgba = zaza_framebuffer(a);
    assert(rgba && rgba[ZAZA_WIDTH * ZAZA_HEIGHT * 4 - 1] == 255);
    size_t frames, len;
    assert(zaza_audio(a, &frames) && frames > 0 && frames <= 1024);
    assert(!zaza_framebuffer(b));
    uint8_t *ram = zaza_save_data(a, &len);
    assert(ram && len == 32768);
    ram[0] = 42;
    assert(zaza_save_data(b, &len)[0] != 42);
    assert(zaza_reset(a) == 0);
    assert(zaza_save_data(a, &len)[0] == 42);
    assert(!zaza_audio(a, &frames) && frames == 0);

    size_t capacity = zaza_state_capacity();
    uint8_t *state = malloc(capacity);
    assert(state && !zaza_save_state(a, state, 1));
    size_t n = zaza_save_state(a, state, capacity);
    assert(n > 0 && n <= capacity);
    assert(zaza_load_state(b, state, n - 1) < 0);
    assert(zaza_load_state(b, state, n) == 0);
    assert(zaza_save_data(b, &len)[0] == 42);
    free(state);
    zaza_destroy(a);
    assert(zaza_run_frame(b, 0) == 0);
    zaza_destroy(b);
    zaza_destroy(NULL);
    return 0;
}
