export const Buttons = Object.freeze({
    A: 1, B: 2, SELECT: 4, START: 8, RIGHT: 16, LEFT: 32,
    UP: 64, DOWN: 128, R: 256, L: 512,
});

export async function createZaza(rom, {
    wasmUrl = new URL("./zaza.wasm", import.meta.url),
    save,
} = {}) {
    const response = await fetch(wasmUrl);
    if (!response.ok) throw new Error(`Could not fetch Zaza WASM (HTTP ${response.status})`);
    const { instance } = await WebAssembly.instantiate(await response.arrayBuffer());
    const core = instance.exports;
    const bytes = (address, length) => new Uint8Array(core.memory.buffer, address, length);
    const romAddress = core.zaza_rom_allocate(rom.byteLength);
    if (!romAddress) throw new Error("Could not allocate ROM memory");
    bytes(romAddress, rom.byteLength).set(rom);
    if (!core.zaza_boot()) throw new Error("Invalid GBA ROM");

    const emulator = {
        width: 240,
        height: 160,
        sampleRate: core.zaza_audio_rate(),
        framePeriodMs: core.zaza_frame_period_ns() / 1e6,
        step(buttons = 0) {
            if (!Number.isInteger(buttons) || buttons < 0 || buttons > 1023) {
                throw new RangeError("Expected a 10-bit GBA button mask");
            }
            if (!core.zaza_step(buttons)) throw new Error("Zaza frame failed");
            return {
                rgba: new Uint8ClampedArray(core.memory.buffer, core.zaza_video(), 240 * 160 * 4),
                pcm: new Int16Array(core.memory.buffer, core.zaza_audio(), core.zaza_audio_size() / 2),
            };
        },
        readSave() {
            return bytes(core.zaza_save_data(), core.zaza_save_size()).slice();
        },
        loadSave(data) {
            if (data.byteLength > 128 * 1024) throw new Error("Invalid battery save size");
            bytes(core.zaza_save_input(), data.byteLength).set(data);
            if (!core.zaza_save_load(data.byteLength)) throw new Error("Invalid battery save size");
        },
    };
    if (save !== undefined) emulator.loadSave(save);
    return emulator;
}
