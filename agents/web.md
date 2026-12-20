# Embedding Zaza on a static site

Run `zig build web -Doptimize=ReleaseFast` with the repository's Zig toolchain.
The output at `zig-out/web/` contains a stock player, `zaza.wasm`,
`zaza.mjs`, and `THIRD_PARTY_NOTICES` (including emibios). The WASM build targets
`wasm32-freestanding` and links the same libzaza core used by the desktop and CLI.
The package runs without Emscripten, WASI, a JS bundler, or an emulator CDN.

## Preview the Zaza Pages site

```sh
sh site/build.sh
python3 -m http.server --bind 127.0.0.1 --directory zig-out/pages/web
```

Open http://127.0.0.1:8000/. The site uses the desktop appearance tokens
and the WebAssembly package. Its saves are keyed by ROM contents.

Select **GitHub Actions** under **Settings → Pages → Source** once. CI
publishes the site after a successful main build. Each **Surprise me** click
has a 10% chance of fetching the bundled Zeleste prologue build
(`site/zeleste.gba`, built with the Zeleste start override `-- 0 -1`).
Otherwise the browser samples the live [Homebrew Hub GBA database](https://github.com/gbadev-org/games)
and downloads the chosen game directly. Zeleste is a separate fan project.
The Zaza license does not cover its ROM or assets.

## Play a ROM with the stock page

Put your built ROM at `zig-out/web/game.gba` and serve the directory:

```sh
cp path/to/your-rom.gba zig-out/web/game.gba
python3 -m http.server --bind 127.0.0.1 --directory zig-out/web
```

Open `http://127.0.0.1:8000/` and click **Play**. The stock page includes
keyboard input, canvas video, Web Audio, and battery saves in local storage.
Saves are scoped to the game URL, so use a separate site directory for each ROM.

## Use Zaza as a Zig dependency

Declare `zaza` in your project's `build.zig.zon`. For local development,
use `.{ .path = "../zaza" }` under `.dependencies`, adjusting the relative
path for your checkout. Once the web build is available at a published
revision, pin its URL and package hash instead.

In your `build.zig`, make your website step install the dependency's web
directory alongside your page and ROM:

```zig
const zaza = b.dependency("zaza", .{ .optimize = .ReleaseFast });
const web = b.step("web", "Build the static website");
web.dependOn(&b.addInstallDirectory(.{
    .source_dir = zaza.namedLazyPath("web"),
    .install_dir = .prefix,
    .install_subdir = "website/web",
}).step);
```

Zig builds the WASM when the consumer runs its web step. The directory
contains the WASM, JavaScript module, and `THIRD_PARTY_NOTICES`.

To ship the stock player, use `zaza.namedLazyPath("web_player")` as the
source directory instead. Install your ROM to `website/web/game.gba` beside
the supplied `index.html`. If your ROM build exposes a generated
`std.Build.LazyPath`, pass it to `b.addInstallFile(rom, "website/web/game.gba")`
and add that install step to `web`. Zig then builds both the ROM and the
player when you run your project's web step. Serve `zig-out/website/web/`
to play it.

## Wire up the player

Zeleste’s site loads `./roms/zeleste.gba` with `createZaza`. Its host implementation lives in the Zeleste repository at `website/player.mjs`. This shorter example wires up keyboard input and video. Serve the page over HTTP.

```html
<canvas id="game" width="240" height="160"></canvas>
<script type="module">
    import { Buttons, createZaza } from "./web/zaza.mjs";

    const response = await fetch("./roms/zeleste.gba");
    if (!response.ok) throw new Error("Could not fetch Zeleste");
    const emulator = await createZaza(new Uint8Array(await response.arrayBuffer()));
    const context = document.querySelector("#game").getContext("2d");
    const keys = new Map([
        ["KeyZ", Buttons.A], ["KeyX", Buttons.B],
        ["Backspace", Buttons.SELECT], ["Enter", Buttons.START],
        ["ArrowLeft", Buttons.LEFT], ["ArrowRight", Buttons.RIGHT],
        ["ArrowUp", Buttons.UP], ["ArrowDown", Buttons.DOWN],
        ["KeyA", Buttons.L], ["KeyS", Buttons.R],
    ]);
    let held = 0;
    addEventListener("keydown", event => {
        const button = keys.get(event.code);
        if (button === undefined) return;
        event.preventDefault();
        held |= button;
    });
    addEventListener("keyup", event => {
        const button = keys.get(event.code);
        if (button === undefined) return;
        event.preventDefault();
        held &= ~button;
    });
    addEventListener("blur", () => { held = 0; });

    let nextFrame = performance.now();
    function draw(now) {
        nextFrame = Math.max(nextFrame, now - 3 * emulator.framePeriodMs);
        let frame;
        while (now >= nextFrame) {
            frame = emulator.step(held);
            nextFrame += emulator.framePeriodMs;
        }
        if (frame) {
            context.putImageData(new ImageData(frame.rgba, 240, 160), 0, 0);
        }
        requestAnimationFrame(draw);
    }
    requestAnimationFrame(draw);
</script>
```

- Each `createZaza(rom, { wasmUrl, save })` call creates one independent emulator.
  Both `rom` and optional battery `save` are `Uint8Array` values. Choose a new
  instance to reload or switch games. The bundled replacement BIOS is used.
- Call `step(heldButtons)` with the full held-button mask at the cadence given by
  `framePeriodMs`. The returned `rgba` is a 240 × 160 RGBA8 view. The `pcm`
  view contains interleaved stereo signed 16-bit samples at `sampleRate`.
  Consume or copy both views before the next step, including audio from each
  step in a catch-up batch. The example renders only the latest frame.
- The host owns audio playback, input mapping, and pacing. Start Web Audio
  from a user gesture and queue the PCM with bounded buffering.
- `readSave()` returns an owned copy of the battery save, or an empty array for
  cartridges without save storage. Persist it by game and supply it on the
  next boot, or use `loadSave(bytes)` on the current instance.

The Zeleste player also queues Web Audio and persists battery saves.
