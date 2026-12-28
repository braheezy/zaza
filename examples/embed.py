"""Run one frame and write a native-resolution PPM using the Zaza C API."""
import ctypes as c
from pathlib import Path
import sys


def main(library, rom_path, output):
    lib = c.CDLL(library)
    handle = c.c_void_p
    lib.zaza_api_version.restype = c.c_uint32
    if lib.zaza_api_version() != 1:
        raise RuntimeError("Expected Zaza ABI v1")
    lib.zaza_create.restype = handle
    lib.zaza_destroy.argtypes = [handle]
    lib.zaza_destroy.restype = None
    lib.zaza_load_rom.argtypes = [handle, c.c_char_p, c.c_size_t]
    lib.zaza_run_frame.argtypes = [handle, c.c_uint16]
    lib.zaza_framebuffer.argtypes = [handle]
    lib.zaza_framebuffer.restype = c.c_void_p

    rom = Path(rom_path).read_bytes()
    emu = lib.zaza_create()
    if not emu:
        raise MemoryError()
    try:
        if lib.zaza_load_rom(emu, rom, len(rom)):
            raise ValueError("Could not load ROM")
        if lib.zaza_run_frame(emu, 0):
            raise RuntimeError("Frame failed")
        rgba = c.string_at(lib.zaza_framebuffer(emu), 240 * 160 * 4)
    finally:
        lib.zaza_destroy(emu)

    rgb = bytearray(rgba)
    del rgb[3::4]
    Path(output).write_bytes(b"P6\n240 160\n255\n" + rgb)


if __name__ == "__main__":
    main(*sys.argv[1:])
