// Minimal libretro v1 frontend. Only the guest startup and reporting need an OS.
#include <stdbool.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdint.h>

struct game_info {
    const char *path;
    const void *data;
    size_t size;
    const char *meta;
};

extern unsigned retro_api_version(void);
extern void retro_set_environment(bool (*)(unsigned, void *));
extern void retro_set_video_refresh(void (*)(const void *, unsigned, unsigned, size_t));
extern void retro_set_audio_sample_batch(size_t (*)(const int16_t *, size_t));
extern void retro_set_input_poll(void (*)(void));
extern void retro_set_input_state(int16_t (*)(unsigned, unsigned, unsigned, unsigned));
extern void retro_init(void);
extern bool retro_load_game(const struct game_info *);
extern void retro_run(void);
extern void retro_unload_game(void);
extern void retro_deinit(void);

static unsigned frames, lit_frames, audio_frames;
static bool shutdown_requested, invalid_video, xrgb;
static void report(const char *message);

// Zaza formats messages before calling the frontend with a single %s.
static void core_log(int level, const char *format, ...) {
    if (format[0] != '%' || format[1] != 's' || format[2]) {
        report(format);
        return;
    }
    va_list args;
    va_start(args, format);
    report(va_arg(args, const char *));
    va_end(args);
}

struct log_callback {
    void (*log)(int, const char *, ...);
};

static bool environment(unsigned command, void *data) {
    switch (command) {
    case 7: // RETRO_ENVIRONMENT_SHUTDOWN
        shutdown_requested = true;
        return true;
    case 10: // RETRO_ENVIRONMENT_SET_PIXEL_FORMAT
        xrgb = *(unsigned *)data == 1;
        return xrgb;
    case 27: // RETRO_ENVIRONMENT_GET_LOG_INTERFACE
        ((struct log_callback *)data)->log = core_log;
        return true;
    default:
        return false;
    }
}

static void video(const void *pixels, unsigned width, unsigned height, size_t pitch) {
    if (!xrgb || !pixels || width != 240 || height != 160 || pitch < width * 4) {
        invalid_video = true;
        return;
    }
    frames++;
    for (unsigned y = 0; y < height; y++) {
        const uint32_t *row = (const void *)((const uint8_t *)pixels + y * pitch);
        for (unsigned x = 0; x < width; x++) {
            if (row[x] & 0xffffff) {
                lit_frames++;
                return;
            }
        }
    }
}

static size_t audio(const int16_t *pcm, size_t count) {
    if (pcm) audio_frames += count;
    return count;
}

static void poll(void) {}
static int16_t input(unsigned port, unsigned device, unsigned index, unsigned id) {
    return 0;
}

// QEMU virt guest. Semihosting supplies console output and process exit.
static void report(const char *message) {
    register unsigned command asm("r0") = 4;
    register const char *text asm("r1") = message;
    asm volatile("svc 0x123456" : "+r"(command) : "r"(text) : "memory");
}

static void number(unsigned value) {
    char digits[11];
    char *p = digits + 10;
    *p = 0;
    do {
        *--p = '0' + value % 10;
        value /= 10;
    } while (value);
    report(p);
}

__attribute__((noreturn)) static void finish(unsigned status) {
    unsigned args[] = {0x20026, status};
    register unsigned command asm("r0") = 0x20;
    register unsigned *ptr asm("r1") = args;
    asm volatile("svc 0x123456" : "+r"(command) : "r"(ptr) : "memory");
    __builtin_unreachable();
}

__attribute__((noreturn)) void fail(const char *reason) {
    report(reason);
    report("\n");
    finish(1);
}

// The core's page allocator queries AT_PAGESZ then calls Linux mmap2/munmap.
__attribute__((section(".aux"))) unsigned getauxval(unsigned key) {
    if (key != 6) fail("Unexpected auxv request");
    return 4096;
}

unsigned syscall_handler(unsigned syscall, unsigned address, unsigned length, unsigned flags) {
    static unsigned next = 0x48000000;
    if (syscall == 91) return 0; // munmap: monotonic allocation for this one run
    if (syscall != 192 || !(flags & 0x20)) {
        report("Unexpected syscall ");
        number(syscall);
        fail("");
    }
    if (length > 0x50000000 - next) fail("Guest heap exhausted");
    unsigned allocation = next;
    next += (length + 4095) & ~4095u;
    return allocation;
}

extern const unsigned char rom_start[], rom_end[];

void run(void) {
    report("Cortex-A7: starting libretro\n");
    if (retro_api_version() != 1) fail("Unexpected API version");
    retro_set_environment(environment);
    retro_set_video_refresh(video);
    retro_set_audio_sample_batch(audio);
    retro_set_input_poll(poll);
    retro_set_input_state(input);
    retro_init();
    struct game_info game = {"test.gba", rom_start, rom_end - rom_start, NULL};
    if (!retro_load_game(&game)) fail("retro_load_game failed");
    report("Loaded ROM\n");
    for (unsigned i = 0; i < 120; i++) {
        retro_run();
        if (shutdown_requested) fail("Core requested shutdown");
        if (invalid_video) fail("Invalid framebuffer");
    }
    report("Video frames: ");
    number(frames);
    report(", nonblack: ");
    number(lit_frames);
    report(", stereo samples: ");
    number(audio_frames);
    retro_unload_game();
    retro_deinit();
    if (frames != 120 || !lit_frames || !audio_frames) fail("\nMissing output");
    report("\nPASS\n");
    finish(0);
}
