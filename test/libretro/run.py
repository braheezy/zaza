"""Run a trusted Zaza ARM Android shared object on QEMU virt, without a guest OS."""
import argparse
from pathlib import Path
import struct
import subprocess
import tempfile
import sys

HERE = Path(__file__).resolve().parent
BASE = 0x41000000
AUX = 0x40010000
ROM = 0x44000000


def load_core(path, directory):
    """Map the Zig-produced ELF32 segments and resolve its two relocation types."""
    data = path.read_bytes()

    def read(fmt, offset):
        return struct.unpack_from("<" + fmt, data, offset)

    if data[:6] != b"\x7fELF\x01\x01" or read("HH", 16) != (3, 40):
        raise ValueError("expected an ARM32 ELF shared library")
    if read("I", 36)[0] & 0x600 != 0x200:
        raise ValueError("build with -Dtarget=arm-linux-androideabi")
    phoff, shoff = read("II", 28)
    phsize, phnum, shsize, shnum = read("HHHH", 42)
    image = bytearray()
    for index in range(phnum):
        kind, offset, addr, _, size, memory = read("6I", phoff + index * phsize)
        if kind != 1:
            continue
        if addr + memory > ROM - BASE:
            raise ValueError("core exceeds guest mapping")
        # QEMU zeroes the rest of RAM, including .bss, at reset.
        if size:
            image.extend(bytes(max(0, addr + size - len(image))))
            image[addr:addr+size] = data[offset:offset+size]

    sections = [read("10I", shoff + i * shsize) for i in range(shnum)]
    exports = []
    def symbol_name(table, index):
        name_offset = read("I", table[4] + index * table[9])[0]
        start = sections[table[6]][4] + name_offset
        return data[start:data.index(0, start)].decode()

    for section in sections:
        kind, offset, size, link, stride = section[1], section[4], section[5], section[6], section[9]
        if kind not in (9, 11):
            continue
        for pos in range(offset, offset + size, stride):
            if kind == 11:  # SHT_DYNSYM
                symbol = symbol_name(section, (pos - offset) // stride)
                value = read("I", pos + 4)[0]
                if symbol.startswith("retro_"):
                    exports.append(f"{symbol} = {BASE + value:#x};")
                continue
            dest, info = read("II", pos)
            if info == 23:  # R_ARM_RELATIVE
                value = BASE + struct.unpack_from("<I", image, dest)[0]
            elif info & 255 == 22:  # R_ARM_JUMP_SLOT
                symbol = symbol_name(sections[link], info >> 8)
                if symbol != "getauxval":
                    raise ValueError(f"unsupported Android import: {symbol}")
                value = AUX
            else:
                raise ValueError(f"unsupported ARM relocation {info:#x}")
            struct.pack_into("<I", image, dest, value)
    (directory / "core.bin").write_bytes(image)
    return "\n".join(exports)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("rom", type=Path)
    parser.add_argument("--core", type=Path, help="test an existing .so instead of building")
    args = parser.parse_args()
    size = args.rom.stat().st_size
    if not 0 < size <= 32 * 1024 * 1024:
        parser.error("expected a raw GBA cartridge of at most 32 MiB")
    if args.core is None:
        subprocess.run(["zig", "build", "libretro", "-Dtarget=arm-linux-androideabi",
                        "-Dcpu=cortex_a7", "-Doptimize=ReleaseFast"], check=True)
        args.core = Path("zig-out/lib/libzaza_libretro.so")
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        exports = load_core(args.core, work)
        (work / "guest.ld").write_text(f"""
ENTRY(_start)
{exports}
rom_start = {ROM:#x};
rom_end = {ROM + size:#x};
SECTIONS {{
    . = {AUX:#x};
    .text : {{ *(.aux) *(.startup) *(.text*) }}
    ASSERT(getauxval == {AUX:#x}, "unexpected getauxval address")
    .rodata : {{ *(.rodata*) }}
    .data : {{ *(.data*) }}
    .bss : {{ *(.bss*) }}
}}
""")
        subprocess.run(["zig", "cc", "-target", "arm-freestanding-eabi", "-mcpu=cortex_a7",
                        "-marm", "-Os", "-ffreestanding", "-nostdlib", "-fno-stack-protector",
                        HERE / "start.S", HERE / "smoke.c", "-Wl,-T," + str(work / "guest.ld"),
                        "-o", work / "guest.elf"], check=True)
        (work / "rom.gba").symlink_to(args.rom.resolve())
        subprocess.run(["qemu-system-arm", "-M", "virt", "-cpu", "cortex-a7", "-m", "256M",
                        "-display", "none", "-serial", "none", "-monitor", "none", "-nic", "none",
                        "-semihosting", "-kernel", "guest.elf",
                        "-device", f"loader,file=core.bin,addr={BASE:#x},force-raw=on",
                        "-device", f"loader,file=rom.gba,addr={ROM:#x},force-raw=on"],
                       cwd=work, timeout=45, check=True)


if __name__ == "__main__":
    try:
        main()
    except subprocess.CalledProcessError as error:
        sys.exit(f"{error.cmd[0]} failed with status {error.returncode}")
    except (OSError, ValueError, subprocess.TimeoutExpired) as error:
        sys.exit(str(error))
