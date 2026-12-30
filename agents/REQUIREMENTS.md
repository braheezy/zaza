# Game Boy Advance Emulator
## Project Requirements Specification

**Status:** Playable macOS and Linux emulator, current hardware conformance pass complete<br>
**Language:** Zig  
**Target platforms:** macOS (Apple Silicon), Linux, web browsers<br>
**Graphics:** Mach / native GPU  
**Scope:** Full-featured, accuracy-focused GBA emulation

---

## Implementation status

Checked features have implementation evidence. Their notes list deferred checks
and known limitations. The hardware accuracy pass is complete for the currently
investigated discrepancies. Future hardware work follows specific compatibility
problems or new evidence. An open box can mean partial support or an unverified
acceptance criterion.

- The Mach player, headless CLI and Pallet Town example use the public Zig module `libzaza`. Hosts control pacing, inject input, inspect frames and restore checkpoints. [Embedding guide](./embedding.md)
- The macOS UI uses Zig with Mach and AppKit. It supports opening ROMs, pausing, advancing one frame, saving a native PNG and managing a quick state and three numbered slots. The documented state format validates the ROM, BIOS, save type and payload digest on load. Two builds exchanged states and produced identical subsequent saves in the IRQ timing experiment. [Player controls and state format](./input.md#save-states) · [Cross-build check](./performance-experiments.md)
- Desktop recordings capture a starting state and each frame’s buttons. Headless agent sessions wait between commands and can record steps, checkpoints, restores and starting configuration. CLI replay checks the final frame number and framebuffer digest. [Recording and replay](./input.md#operating-a-game-from-an-agent)
- Zeleste has been played on macOS. Recorded gameplay routes also cover LeafGreen’s Pallet Town and the Harvest Moon farmhouse. The same core runs ziggba demos and diagnostic ROMs. The build embeds the licensed emibios replacement and users supply commercial cartridges and any authentic BIOS. Linux shares the game library pages and several dialogs with macOS. It uses GTK 4 and WebKitGTK 6.0 to display them. Mach handles gameplay on Wayland or X11 with Vulkan rendering and audio. AppKit menus and the full set of macOS settings remain specific to macOS. [Gameplay routes](./profiling.md#gameplay-inputs) · [BIOS provenance](../THIRD_PARTY_NOTICES)
- Optimized ARM and Thumb execution paths have differential tests against timed stepping. All four timers implement prescaling, overflow, cascade and IRQs. Historical fresh-boot mGBA suite results were memory 1552/1552, timing 2020/2020, DMA 1244/1244, timer IRQ 90/90, timer count-up 936/936 and miscellaneous edge cases 8/12. Visual tests were inspected manually. [CPU comparisons](../src/core/machine.zig) · [Timer implementation and tests](../src/hardware/timers.zig) · [Hardware verification](./hardware-verification.md)
- The software renderer supports modes 0–5, sprite and background priorities, windows, mosaic, affine transforms, blending and brightness. The GPU presents the framebuffer and can apply MMPX scaling. All four PSG channels and both Direct Sound FIFOs produce samples. The hardware accuracy pass resolves the measured audio timing gap. Renderer equivalence remains a separate requirement. [Scanline compositor](../src/display/compositor.zig) · [Audio capture](./input.md#silent-audio-testing)

## 1. Project Objectives

Alongside hardware fidelity, Zaza has three product priorities. Agents should be able to operate the shipped emulator directly. Web applications should be able to embed the same emulation core efficiently. Native hosts should be able to embed the core and own their event loop. Section 15 defines the outcomes for each.

- [x] **REQ-001 — Competitive emulator**

The application shall be a production-quality Game Boy Advance emulator capable of competing with established emulators including mGBA, NanoBoyAdvance, and SkyEmu in accuracy, compatibility, performance, and features.

The [desktop and libzaza features](../README.md#features) include rewind, run-ahead, local and network multiplayer, supported cartridge peripherals, achievements, recording, embedding, and agent and TAS workflows. The [hardware accuracy closeout](./hardware-verification.md#hardware-accuracy-pass-closeout) establishes the current accuracy baseline. Across the 1,589 paired unattended startup/title-sequence results in [the benchmark corpus](../site/benchmarks.csv), Zaza is faster than mGBA on 1,513 ROMs, with a median per-ROM speed ratio of 1.48×. Continued performance and compatibility improvements are ongoing under their respective requirements.

- [x] **REQ-002 — Hardware fidelity**

The emulator shall reproduce observable GBA hardware behavior as accurately as possible, including cycle-level timing interactions.

The [hardware accuracy closeout](./hardware-verification.md#hardware-accuracy-pass-closeout) records the investigated CPU, memory, DMA, interrupt, timer, PPU and audio cases. Future corrections are driven by concrete discrepancies.

- [x] **REQ-003 — Performance**

The emulator shall prioritize efficient execution, low latency, minimal memory overhead, and hardware-accelerated graphics.
Hardware fidelity and deterministic replay take precedence over throughput.
ARM64 macOS builds and ARM64 and x86-64 Linux builds enable native translation of hot ARM sequences in internal work RAM by default. The portable interpreter handles other targets and instructions outside JIT coverage.
The long-term throughput goal is to exceed mGBA across the benchmark corpus with equivalent emulated work and output settings.
Use stock Zaza as the baseline for individual optimization trials and mGBA for periodic corpus comparisons.

The [benchmark baseline](./profiling-baseline.md) tracks throughput, CPU time and resident memory. The GPU presents frames, and players can adjust [audio buffering](./input.md) and VSync to reduce latency. [Optimization trials](./performance-experiments.md) compare output against stock Zaza. REQ-105 and REQ-106 track speed targets separately.

- [x] **REQ-004 — Complete desktop application**

The project shall deliver a polished, standalone desktop application rather than merely an emulation library or command-line frontend.

The macOS app opens games from Finder or the library and includes playback controls, settings, and save management. [Desktop guide](./input.md)

- [x] **REQ-005 — Extensibility**

The architecture shall support additional frontends, developer tools, automation, graphics enhancements, and potentially other Nintendo handheld systems without compromising the GBA implementation.

## 2. Language, Dependencies, and Build

- [x] **REQ-006 — Zig implementation**

The emulator core and native application logic shall use Zig. Web interfaces may use web technologies and project tooling may use languages suited to their tasks.

The macOS JIT uses [direct Zig calls to Darwin APIs](../src/core/jit/platform.zig) and pthread thread-exit cleanup.

- [x] **REQ-007 — Third-party dependencies**

Prefer Zig libraries where practical. Dependencies written in other languages are acceptable when they provide useful functionality, including rcheevos and the rarz ARM64 CRC implementation. Track their provenance and licensing under REQ-013.

- [x] **REQ-008 — Platform integration and portable features**

Platform backends may call native APIs for windowing, graphics, audio devices, controller input, and other operating-system integration. Share feature implementations across platforms where practical, using Zig and suitable third-party libraries.

The library uses Zig for ROM and patch fingerprints and preserves the SHA-1 values used by existing catalogs and player data. The library reads a versioned catalog snapshot and stores game-file associations in a locked, atomically replaced JSON file. The library reads stored and Deflate ZIP members with the Zig standard library and 7-Zip members with z7z. The library reads single-volume RAR4 and RAR5 archives with the statically linked rarz package.

- [x] **REQ-009 — Mach graphics stack**

The application shall use Mach for its graphics and windowing abstractions, avoiding SDL, Raylib, GLFW, Qt, and conventional cross-platform GUI frameworks.

- [x] **REQ-010 — GPU shaders**

GPU shader code shall use Zig through Mach's supported shader facilities where possible, without introducing an unrelated shader framework or compiled native-language dependency.

The Zig player creates Mach GPU shader modules from embedded WGSL for framebuffer presentation and the MMPX pass. [Framebuffer pipeline](../src/desktop/desktop.zig) · [MMPX pipeline](../src/desktop/mmpx_pass.zig)

- [x] **REQ-011 — Zig build system**

The entire project shall use Zig's native build system, with reproducible builds and pinned dependencies.

The [Zig build](../build.zig) applies the checked-in patches in the build cache. The [package manifest](../build.zig.zon) pins the Mach toolchain nomination and dependency hashes. [CI](../.github/workflows/ci.yml) builds and tests all three desktop targets.

- [x] **REQ-012 — Native executables**

The application shall produce native executables that run without a separate language runtime, interpreter, or development toolchain.

- [x] **REQ-013 — Dependency transparency**

The project shall maintain an auditable inventory of dependencies, their source languages, licenses, and platform requirements.

The [package manifest](../build.zig.zon), [build rules](../build.zig) and [notices](../THIRD_PARTY_NOTICES) document dependency versions, build linkage and licensing. These records are sufficient for the current dependency policy.

Manually review changes to foreign symbol imports, dynamic library loading, and build linkage, including transitive dependencies. Document the platform-integration purpose of new system dependencies under REQ-008. Review shared feature dependencies against REQ-007 and REQ-008.

## 3. CPU and Hardware Emulation

- [x] **REQ-014 — ARM7TDMI**

The emulator shall accurately implement the GBA's ARM7TDMI processor, including ARM and Thumb instruction sets.

The ARM and Thumb execution paths pass FuzzARM, Armwrestler and all SingleStepTests ARM7TDMI families except `thumb_undefined_bcc`. The [DE01 hardware trace](../test/hardware/trace.jpg) supports undefined exception entry. Hardware timing has separate acceptance criteria. [CPU test results](../README.md)

- [x] **REQ-015 — CPU execution correctness**

CPU emulation shall reproduce register behavior, processor modes, flags, exceptions, interrupts, pipeline behavior, instruction edge cases, and documented timing.

REQ-014 covers instruction results. The [hardware trace](./hardware-verification.md) confirms undefined exception entry for the measured reserved Thumb branch, and the hardware-backed IRQ and DMA timing regressions protect the corrected execution behavior. Other reserved offsets and BIOS-dependent IRQ entry cases remain deferred.

- [x] **REQ-016 — CPU optimizations**

The emulator shall support highly optimized execution without sacrificing observable accuracy or deterministic behavior.

- [x] **REQ-017 — Memory subsystem**

The emulator shall accurately implement the GBA memory map, memory mirroring, access restrictions, alignment behavior, open-bus behavior, and memory wait states.

[Save bus probes](./hardware-verification.md#original-gba-console-batch-2026-12-27) match all 12 read timings and byte replication on wider reads. The flashcart does not mirror at 32 KiB. All six [CPU/DMA open-bus ROMs](./hardware-verification.md#cartridge-prefetch-and-cpudma-open-bus) now pass, including IWRAM byte-lane retention, aligned OAM reads and odd-address signed halfword loads. Retail SRAM mapping remains a separate hardware question, deferred pending a cartridge-specific discrepancy.

- [x] **REQ-018 — Bus timing**

Memory operations shall reproduce access timings, sequential/nonsequential access behavior, cartridge prefetch, and hardware bus contention where observable.

The [FIFO sweep](./hardware-verification.md#timer-restart-overflow-and-fifo-phase-22) matches all 54 measurements after the timer startup overflow correction. The [Game Pak DMA burst and page-boundary tests](./hardware-verification.md#game-pak-dma-bursts-and-128-kib-boundaries) now match the expected data and timing measurements. [Alyosha's prefetch tests](./hardware-verification.md#cartridge-prefetch-and-cpudma-open-bus) now pass all 18 ROMs and match all 77 short timer comparisons after correcting active-head refills, full-buffer demand restart and the [initial halfword restart after an ARM/Thumb mode-switch history](./hardware-verification.md#mixed-width-prefetch-probe). The [completed PPU contention probe](./hardware-verification.md#video-memory-contention-probe) establishes hardware wait patterns for tiled and bitmap backgrounds, palette, object VRAM and OAM. The integrated background VRAM, primary indexed-palette and sprite evaluation contention matches all fourteen configurations. Additional pixel-dependent palette waits remain a deferred modeling question pending a concrete discrepancy.

- [x] **REQ-019 — DMA**

All four DMA channels shall be supported, including transfer modes, priorities, triggers, timing, and interactions with other hardware.

The reserved DMA source mode matches the console capture. HBlank, VBlank and DMA3 video capture match all three [community timer measurements](./hardware-verification.md#display-dma-request-timing). The [immediate DMA start probe](./hardware-verification.md#irq-enable-and-dma-start-timing) matches at 20 clocks after accounting for CPU internal-cycle overlap. The [Game Pak burst and page-boundary probes](./hardware-verification.md#game-pak-dma-bursts-and-128-kib-boundaries) pass all measurements. The [DMA pause probes](./hardware-verification.md#dma-preemption) match all seven readings at a common controlled cartridge entry phase. Display DMA can now arbitrate between CPU register transfers and instruction fetches using the measured request latencies. The [within-instruction ordering](./hardware-verification.md#display-dma-during-cpu-instructions) combines the hardware FIFO arbitration and display request evidence. The [physical Direct Sound routing probe](./hardware-verification.md#direct-sound-dma-routing-and-overflow-controls) confirms DMA1/A and DMA2/B request selection with arbitrary destinations. The [HALT phase probe](./hardware-verification.md#halt-restart-and-dma-completion-irq-timing) confirms the corrected completion IRQ latch and wake overlap. The [stereo refill boundary](./hardware-verification.md#timer-restart-overflow-and-fifo-phase-22) now matches hardware. Exact channel control timing and atypical nested grants remain unverified and deferred.

- [x] **REQ-020 — Timers**

All four hardware timers shall be implemented with accurate prescalers, cascading, overflow behavior, and interrupt generation.

- [x] **REQ-021 — Interrupt controller**

Interrupt enabling, requesting, servicing, acknowledgement, and timing shall match original hardware behavior.

The [keypad retrigger check](./hardware-verification.md) passed. The [community IRQ delay probe](./hardware-verification.md#irq-enable-and-dma-start-timing) now matches all three memory regions after a pending IRQ is enabled through IME. The [display IRQ ordering test](./hardware-verification.md#display-irq-event-ordering) now matches all nine flag and interrupt checks. The [complete VBlank polling capture](./hardware-verification.md#original-gba-console-batch-2026-12-27) supplies all eight reference rows. A phase-controlled [VBlank investigation](./hardware-verification.md#vblank-irq-delivery-phase) constrains the observed behavior but leaves several possible CPU delivery delays. All sixteen [IE/IF phase checks](./hardware-verification.md#ie-and-if-register-propagation) now match hardware, including acknowledgement on the overflow clock and delayed CPU IRQ deassertion. The [December 28 IRQ/DMA capture](./hardware-verification.md#phase-controlled-dma-and-irq-probe) selects the paused CPU synchronizer while DMA stalls the CPU, with internal execution continuing. The corrected core matches all 120 displayed cells. The [physical HALT phase probe](./hardware-verification.md#halt-restart-and-dma-completion-irq-timing) confirms the integrated delayed DMA IF latch and wake boundary across two grant lengths. BIOS-dependent IRQ entry and HALTCNT observations remain documented and deferred. Simultaneous-source timing beyond the measured cases remains unverified.

- [x] **REQ-022 — System control**

The emulator shall support BIOS calls, software interrupts, HALT, STOP, reset behavior, and power-management-related hardware states.

Tests exercise [BIOS reset and HALT wake](../src/tests/machine_timing_tests.zig), [software interrupts](../src/core/machine.zig), and [STOP across a save and restore](../src/state/state_file.zig). The [console run](./hardware-verification.md) confirmed keypad wake from STOP.

HALT and keypad-wake STOP are implemented. The [HALTCNT timing probe](./hardware-verification.md#halt-entry-and-bios-control-writes) now verifies BIOS wide stores, sticky POSTFLG and the HALT entry clock. DMA-induced HALT timing retains a one-clock difference that may depend on the replacement BIOS. The existing result is documented and deferred. The ziggba `stopWake` ROM exercises the BIOS call and wake combination. [Physical hardware checklist](./hardware-verification.md)

- [x] **REQ-023 — BIOS compatibility**

The emulator shall support user-provided authentic GBA BIOS images and an independently implemented replacement BIOS where feasible. Authentic BIOS execution shall remain available for maximum fidelity.

- [x] **REQ-024 — Cycle accuracy**

CPU, PPU, APU, timers, DMA, memory, and interrupts shall operate on a consistent emulated hardware timeline, preserving cycle-level ordering and observable timing interactions.

The [hardware closeout](./hardware-verification.md#hardware-accuracy-pass-closeout) covers measured DMA arbitration, IRQ propagation, HALT wake, display memory contention, prefetch and timer-driven FIFO interactions. The integrated core preserves the expected 40,800-frame hardware-verified SMA4 replay digest.

- [x] **REQ-025 — Deterministic execution**

Identical initial machine states and input sequences shall produce identical emulated machine states and outputs, independent of host operating system or rendering backend.

The [verifiable movie fixture](../test/wait.movie) is checked on macOS ARM64, Linux ARM64 and Linux x86-64 under REQ-151, and both rendering modes reproduce the same state hashes. The hardware-verified 40,800-frame SMA4 movie retains its expected digest. The sibling checkout `../zaza-tas` uses libzaza directly for in-memory checkpoint search, verifies repeated suffixes using RAM, pixel and input-poll digests, and publishes uninterrupted verified input movies. Its Land Before Time study records four stage-clear input boundaries and a verified route movie for revision 464 in `runs/land/verified464.json`. REQ-121 records the additional native-versus-WebAssembly comparisons.

## 4. Graphics and GPU Rendering

- [x] **REQ-026 — Complete PPU emulation**

All six GBA video modes shall be supported, including tiled, affine, and bitmap backgrounds.

- [x] **REQ-027 — Graphics hardware features**

The renderer shall reproduce sprites, background priorities, transparency, alpha blending, brightness effects, windows, mosaic, affine transformations, and applicable display restrictions.

- [x] **REQ-028 — Raster accuracy**

The PPU shall reproduce scanline timing, HBlank, VBlank, display-register changes, and observable mid-frame and mid-scanline effects.

[Display tests](../src/tests/machine_display_tests.zig) exercise HBlank changes to palette, VRAM and OAM. The [community PPU test](./hardware-verification.md#display-irq-event-ordering) matches status and interrupt transition timings. The [display DMA timing probe](./hardware-verification.md#display-dma-request-timing) matches all three request measurements. Display DMA requests are processed at CPU bus boundaries. Exact within-beat ordering and further mid-scanline effects outside measured cases are deferred. The [completed console contention sweep](./hardware-verification.md#video-memory-contention-probe) captures waits across fourteen configurations. Background VRAM, primary indexed-palette and OBJ/OAM evaluation timing match all fourteen measured configurations. Remaining palette and register-latch timing are deferred pending specific evidence.

- [x] **REQ-029 — Reference rendering**

The emulator shall provide a software-accurate rendering path suitable for validation, testing, and comparison.

- [x] **REQ-030 — GPU-accelerated rendering**

The application shall provide a hardware-accelerated rendering path capable of reproducing original GBA graphics while exploiting modern GPUs for presentation and enhancements.

The [desktop player](../src/desktop/desktop.zig) presents the software framebuffer through Metal or Vulkan and can run [MMPX 2×](../src/desktop/mmpx_pass.zig) on the GPU. REQ-031 records the rendering equivalence checks.

- [x] **REQ-031 — Renderer equivalence**

The accelerated renderer shall produce results equivalent to the reference renderer for supported accuracy modes, with automated detection of rendering discrepancies.

The core uses a common software scanline compositor for inline and threaded rendering. Both desktop GPU backends present its completed framebuffer. The [threaded video benchmark](./profiling.md#threaded-video) verified all 8,400 frames across native and enhanced modes against inline scanout, including affine samples and text fetch latches. The [machine display tests](../src/tests/machine_display_tests.zig) compare complete frames and enhanced samples through mid-frame DMA updates. The [processed screenshot tests](../src/media/processed_screenshot.zig) verify MMPX against the authors' reference and independent 2× affine samples. Additional GPU enhancement readback comparisons and Linux runtime measurements remain deferred unless a concrete presentation discrepancy is found.

- [x] **REQ-142 — Optional threaded video rendering**

On hosts with worker-thread support, Zaza shall offer an option to draw pixels concurrently with guest CPU execution. With identical inputs, both rendering modes shall produce identical frames, including mid-frame video changes, and preserve guest-visible timing for display events, DMA and interrupts. Single-threaded rendering shall remain available.

The [desktop player](input.md#threaded-video) saves a global default and
per-game overrides in Settings → Display. Both the player and CLI accept
`--threaded-video` for one launch.
[Native hosts](embedding.md) can bind a Zig worker for ordinary frame calls.
On Apple Silicon the [paired benchmark](profiling.md#threaded-video) verified
native and enhanced pixels. [Machine tests](../src/tests/machine_display_tests.zig)
compare mid-frame DMA, IRQ state, timing, audio and scanout. Linux runtime
verification remains open.

- [x] **REQ-032 — Original display output**

The emulator shall accurately render the original 240×160 display at native resolution, without mandatory filtering, interpolation, or color modification.

- [x] **REQ-033 — High-resolution graphics**

The renderer shall support enhanced internal resolutions for eligible graphics, preserving correct ordering, transparency, and game effects. Unsupported enhancements shall fall back to accurate rendering without corrupting the image.

The desktop player offers optional 2× sampling for transformed tiled affine backgrounds. It detects eligible layers per scanline and preserves native rendering for unsupported effects. [Affine background resolution](./input.md#affine-background-resolution)

- [x] **REQ-034 — Scaling**

Integer scaling, fractional scaling, nearest-neighbor, and high-quality filtered scaling shall be supported.

The macOS player supports [integer and fractional scaling](./input.md#window-scaling) with nearest-neighbor, bicubic, or MMPX 2× filtering. The game keeps its 3:2 aspect ratio. Any space left over is available for the optional background (REQ-143).

- [x] **REQ-035 — Shader effects**

The application shall support configurable post-processing effects, including LCD simulation, pixel-grid effects, color correction, and sharpness enhancement.

The desktop player offers Original GBA and GBA SP color profiles, adjustable LCD pixel grids, and sharpness controls. Each can be set globally or per game.

- [x] **REQ-036 — Color reproduction**

The application shall support selectable display profiles approximating original GBA and GBA SP screen characteristics, including appropriate color and gamma adjustments.

- [x] **REQ-037 — Advanced display features**

The renderer shall support borderless fullscreen and high-DPI displays.

The macOS player supports native borderless fullscreen through the View menu or Control–Command–F and sizes the game viewport in backing pixels on Retina displays.

- [x] **REQ-038 — Built-in graphics presets**

Users can apply a built-in combination of display profile, filtering, LCD grid, and sharpness to the global defaults or one game, then adjust the individual effects.

- [x] **REQ-143 — Desktop game background**

Players shall be able to choose a local image in **Settings → Display** to fill the unused space around the game. The default shall remain a plain background. A game can inherit the global choice, use a different image, or use a plain background. Players can preview the result while paused, cancel changes, and save their choice across launches.

Center the image behind the game and crop it to fill the window without stretching it. Use the same [game viewport](./input.md#window-scaling) as the plain background at every window size, in fullscreen and with either scaling mode. When the game fills the window, no artwork is visible. If the file is missing or unreadable, use the plain background and let play continue.

Verify with wide, tall and exact 3:2 windows. At the same frame and viewport size, toggling the background shall leave game pixels, native and processed screenshots, video recordings and replay checksums unchanged.

The [desktop background](./input.md#game-background) supports local PNG and JPEG files. The macOS player displayed an inherited image and a saved plain override with the same game viewport. Automated tests cover preference inheritance and crop calculations. Linux runtime and capture comparisons remain unverified.

## 5. Audio

- [x] **REQ-039 — Complete APU emulation**

The emulator shall accurately reproduce the GBA audio subsystem, including its four legacy programmable sound channels and two Direct Sound channels.

[APU tests](../src/audio/audio.zig) cover square waves, sweep, envelopes, wave RAM, noise, stereo routing and Direct Sound FIFO requests. The [published Direct Sound observations](./hardware-verification.md#published-direct-sound-fifo-evidence) support the corrected narrow register writes and seven-word queued capacity. The [physical routing and overflow controls](./hardware-verification.md#direct-sound-dma-routing-and-overflow-controls) confirm fixed request routing, the seven-word capacity for all write widths and a retained playing word after overflow. Independent audio waveform verification remains deferred pending a specific audio discrepancy.

- [x] **REQ-040 — Audio timing**

Sound registers, DMA-driven samples, timers, mixing, and channel behavior shall be synchronized with the emulated hardware timeline.

[Timer overflows clock Direct Sound alongside PSG and sample generation](../src/core/bus.zig). The [timer restart overflow correction](./hardware-verification.md#timer-restart-overflow-and-fifo-phase-22) resolves the history-dependent phase 22 discrepancy. Zaza matches all 54 original stereo FIFO DMA measurements, all 63 follow-up controls, the twelve FIFO history rows and all 48 combined-probe phase cells. The measured audio timing gap is resolved.

- [x] **REQ-041 — Audio output**

The application shall provide low-latency stereo output with configurable output devices, volume, and quality-preserving sample-rate conversion.

The macOS and Linux players support volume control, a global device choice with system fallback, and Low, Balanced or High buffering with per-game overrides. The [silent playback benchmark](./profiling.md#silent-desktop-audio-benchmark) checks that conversion to 44.1 and 48 kHz stays within 0.1 dB at 1, 8 and 12 kHz. It measures software queue delay and gaps under stalls. Physical device latency remains unmeasured.

- [x] **REQ-042 — Audio synchronization**

Audio shall remain synchronized with gameplay across normal speed, fast-forward, slowdown, pausing, and supported display refresh rates.

The desktop player scales the audio playback rate at ½×, 1× and 2×, silences live audio at 4×, and discards queued samples when the playback rate changes. Pausing lets buffered audio drain. [Player loop](../src/desktop/desktop.zig) · [Playback buffer](../src/desktop/playback_buffer.zig)

- [x] **REQ-043 — Audio enhancements**

The application shall support configurable audio filtering, channel muting, and per-channel level meters without modifying the underlying emulation state.

The desktop player supports independent muting and live peak meters for all six hardware channels. Settings → Audio offers a playback-only low-pass filter with Off, Light and Strong options, globally or per game.

- [x] **REQ-044 — Audio capture**

The application shall support recording audio output in a lossless format.

## 6. Cartridges, Saves, and Peripherals

- [x] **REQ-045 — Cartridge compatibility**

The emulator shall support standard commercial GBA cartridges, homebrew applications, and ROM images using supported cartridge layouts.

- [x] **REQ-046 — Save hardware**

SRAM, EEPROM, and Flash save hardware shall be accurately emulated, including relevant sizes, command protocols, and timing.

The [save implementation](../src/hardware/save_memory.zig) supports 32 KiB SRAM, 512 B and 8 KiB EEPROM, and 64 and 128 KiB Flash. Tests cover Flash unlock, programming and erase timing, [DMA3 transfers at both EEPROM sizes](../src/core/bus.zig) and [EEPROM busy polling](../src/core/machine.zig). All 12 [save bus read timings](./hardware-verification.md) matched the GBA. Flash erase duration is approximate. The flashcart run measured bus timing only. Revisit retail chip timing under REQ-120 if a game or trace exposes a discrepancy.

- [x] **REQ-047 — Save detection**

Cartridge save hardware shall be detected automatically where possible, with manual overrides for ambiguous titles.

- [x] **REQ-048 — Persistent saves**

Battery-backed saves shall persist independently of emulator save states, with protections against corruption or accidental overwriting.

- [x] **REQ-049 — Real-time clock**

Cartridge-based real-time clocks shall be supported, including configurable clock behavior for deterministic execution.

The cartridge GPIO clock supports a battery-backed wall clock in the desktop player and reproducible emulation-time clocks in headless sessions, recordings, and native hosts. [Clock options](./input.md#cartridge-clock)

- [x] **REQ-050 — Cartridge sensors**

The emulator shall support cartridge peripherals including solar sensors, tilt sensors, accelerometers, gyroscopes, and rumble where applicable.

The Boktai series has a live per-game sunlight control in the macOS player. The ZigGBA Solar Meter demo exercises the cartridge pins, and recorded sunlight changes replay headlessly. Yoshi-type tilt cartridges support a live mouse pad and right-stick input, verified with the Tilt Garden ZigGBA demo. On macOS, motion-capable controllers can also drive these axes relative to a calibrated neutral grip. Rumble cartridges drive the active gamepad when macOS exposes haptics. Per-game switches can override the detected rumble motor, solar sensor, tilt sensor, and gyroscope for homebrew and hacks. WarioWare: Twisted! reads angular velocity from controller motion, the right stick, or keyboard. [Gyroscope](./input.md#gyroscope) [Controller rumble](./input.md#controller-rumble) [Tilt pad](./input.md#tilt-pad) · [Solar sensor](./input.md#solar-sensor)

- [x] **REQ-051 — Specialized cartridges**

Supported cartridge-specific devices and behaviors shall include commercially relevant accessories and custom hardware, such as the BattleChip Gate.

The original Gate works in single-player Operation Battle. Verified headlessly with Battle Network 4: Red Sun by inserting Roll Navi and Cannon in Training. In Battle Network 5: Team ProtoMan, the Progress Chip Gate enabled OPSBATTLE, selected ProtoMan Navi, and delivered Cannon and Recover200 during battle. The Beast Link Gate supports Japanese and international handshakes. In headless checks, the US Gregar and Falzar ROMs both read HeatManV1 and ProtoManV1 chip IDs into game memory. [Player controls and session commands](./input.md#battlechip-gate)

- [x] **REQ-141 — Nintendo e-Reader**

The emulator shall accept user-provided e-Reader card images and raw dot-code files, emulate scanning one or more cards in sequence, and allow the emulated e-Reader to exchange data with compatible GBA games over an emulated Game Link Cable.

The US cartridge accepts short and long raw strips and monochrome dot-code bitmaps. Two linked headless instances verified that Super Mario Advance 4 can download its Level Card program to the US e-Reader, receive Airship’s Revenge and start the level. [Reproduction steps](./input.md#reproduce-the-super-mario-advance-4-transfer) [Scanning instructions](./input.md#nintendo-e-reader)

- [x] **REQ-052 — ROM patching**

The emulator shall support common patch formats, including IPS, UPS, and BPS, without requiring modification of the original ROM.

The desktop player applies classic IPS, UPS, BPS, and standard xdelta patches in memory.

- [x] **REQ-053 — External BIOS and ROM ownership**

The application shall not redistribute proprietary BIOS images, commercial ROMs, or copyrighted game assets without authorization.

## 7. Gameplay and Emulator Features

- [x] **REQ-054 — Save states**

Users shall be able to create, name, organize, load, and delete arbitrary emulator save states.

- [x] **REQ-055 — State portability**

Save states shall use a documented, versioned format with compatibility validation and backward compatibility across releases where practical.

- [x] **REQ-056 — Rewind**

The emulator shall support configurable real-time rewind with a navigable history of recent gameplay.

- [x] **REQ-057 — Fast-forward and slowdown**

Users shall be able to adjust emulation speed independently of the host display refresh rate.

The desktop player supports ½× playback, a 2×/4×/1× fast-forward cycle, and temporary 4× fast-forward while held.

- [x] **REQ-058 — Frame advance**

The emulator shall support advancing execution by individual frames while paused.

- [x] **REQ-059 — Run-ahead**

The emulator shall support configurable input-latency reduction through speculative execution, without altering committed emulation state.

The desktop player offers one-frame run-ahead for visible gameplay at normal speed. It defaults to off and supports per-game overrides. [Player controls](./input.md#one-frame-run-ahead)

- [x] **REQ-060 — Input configuration**

Players shall be able to remap keyboard and controller bindings, use shortcuts and turbo inputs, and connect or disconnect a controller during play.

The macOS keyboard and controller editors support remapping all ten GBA buttons, swapping bindings, restoring defaults, and remembering independent layouts per ROM. The controller editor identifies the active gamepad, highlights live input, and can remap the library, fast-forward, quick save, and quick load shortcuts. Holding the fast-forward and quick save controls together opens the rewind strip. Both editors offer optional hold-to-repeat Turbo A and Turbo B bindings, sampled per emulated frame and captured in input recordings. [Player controls](./input.md#game-controllers-on-macos)

- [x] **REQ-061 — Input recording**

The emulator shall support deterministic input recording and playback, including frame-exact reproduction where the initial machine state and configuration are identical.

Game Details exports finished replays as ZIPs with optional display settings. The replay viewer matches local ROMs by fingerprint. [Sharing a replay](./input.md#sharing-a-replay)

- [x] **REQ-062 — Screenshots and recordings**

Users shall be able to capture native-resolution screenshots, processed screenshots, and lossless gameplay recordings.

The macOS player saves native and display-processed PNG screenshots and lossless QuickTime gameplay movies with stereo audio. [Player controls](./input.md)

- [x] **REQ-063 — Cheats**

The emulator shall support memory-based cheats, memory freezing, and established GBA cheat-code formats where legally and technically applicable.

The desktop player supports named per-ROM groups of CodeBreaker cheats, including encrypted lists, ROM checksums and master hooks, conditional memory and button tests, arithmetic, slides and block writes, with deterministic recording and replay. The bundled catalog offers presets by exact ROM revision and stores user selections by stable ID. Custom groups also accept encrypted and raw GameShark Advance / Action Replay v1–2 and Pro Action Replay v3 memory codes, including reversible ROM patches in published master groups and writes triggered by a configurable cheat-device button. Supported operations and device-specific exclusions are documented in the player guide. [Cheats](./input.md#cheats)

- [x] **REQ-064 — Per-game configuration**

Games shall support independent settings for saves, controls, graphics, audio, emulation compatibility, and enhancements.

Desktop Settings supports independent per-ROM overrides for display profile, scaling, filtering, sharpness, LCD pixel grid, playback volume, master mute, channel mix, and keyboard layout. Each can inherit its global default. Game Details also lets users override save hardware per playable ROM, with automatic detection as the default and size checks for existing saves. Each game can independently select its BIOS and whether to show firmware startup. [BIOS startup](./input.md#bios-startup) · [Cartridge saves](./input.md#cartridge-saves) · [Display profiles](./input.md#display-profiles)

- [x] **REQ-065 — Game identification**

The application shall identify games using cartridge metadata and hashes, preserving compatibility across alternate regions and revisions.

The library checks the cartridge header or boot branch, then looks up the full ROM SHA-1 in its [regional and revision title catalog](../src/library/gba_titles.tsv). A saved patch pairing follows the exact base ROM when moved and distinguishes other revisions. [Implementation and pairing tests](../src/library/library.zig)

- [x] **REQ-066 — Error recovery**

Unexpected ROM behavior, malformed files, unsupported peripherals, and recoverable emulation errors shall not unnecessarily terminate the desktop application.

The macOS player can recover from failed cartridge opens, stop a faulted game with its on-disk saves protected, export a diagnostic replay, and continue silently after an audio capture failure. [Recovery controls](./input.md#recovering-from-a-stopped-game)

## 8. Multiplayer and Connectivity

- [x] **REQ-067 — Link cable**

The emulator shall implement GBA serial communication and link-cable modes with hardware-accurate observable behavior.

[Local link sessions](./input.md#local-link-cable) support two to four players. The [LeafGreen trade](./input.md#reproducing-the-leafgreen-trade) demonstrates a complete exchange with independent saves. Broader physical link timing verification is deferred under the [hardware accuracy closeout](./hardware-verification.md#hardware-accuracy-pass-closeout).

- [x] **REQ-068 — Local multiplayer**

The application shall support multiple linked GBA instances on one host, including multiplayer configurations supporting up to four players where applicable.

The macOS player connects two to four local instances with independent controls and saves. Guest ROM tests cover two-player normal transfers and multiplayer transfers across two, three, and four stations, including receive slots, player IDs, and serial interrupts. Physical link timing verification remains deferred pending a concrete compatibility issue. [Local link cable](./input.md#local-link-cable)

The [headless LeafGreen trade](./input.md#reproducing-the-leafgreen-trade) exercises independent saves from a shared starting point, linked spectator playback and verification of both parties after restart.

- [x] **REQ-069 — Network multiplayer**

Linked systems shall be capable of communicating across a network with synchronization and recovery mechanisms appropriate to the emulated protocol.

The [direct peer prototype and roadmap](./netplay.md) cover two cable players with paced input, configurable delay, stall detection and checkpoint replay after state divergence. [Desktop Host and Join](./input.md#desktop-netplay) support live controls, shared pause and resume, two-player reset approval, graceful departure, round-trip timing, stall counts and temporary, per-player or host-managed netplay saves on macOS and Linux. After a dropped connection, desktop peers retry for 20 seconds and restore a verified shared checkpoint. Tests cover loopback TCP and a missed confirmation. Physical LAN and VPN testing remains open.

- [x] **REQ-070 — Wireless Adapter**

The emulator shall support the GBA Wireless Adapter and games that depend on its communication behavior.

The [local adapter implementation](../src/core/wireless.zig) supports two to four cartridges. It models timed serial login, discovery, client slots, host-driven packet exchange, clock reversal and disconnects using the [documented adapter protocol](https://github.com/afska/gba-link-connection/blob/master/docs/wireless_adapter.md). On macOS, two copies of Classic NES Series Ice Climber reached the bonus stage with different inputs. [Desktop setup and optional ROM test](./input.md#local-wireless-adapter) · [Protocol tests](../src/tests/wireless.zig)

Wireless multiboot, five-player sessions, physical timing checks and broader game compatibility remain open.

- [x] **REQ-071 — Multiplayer determinism**

Linked sessions shall preserve correct hardware ordering and deterministic outcomes under equivalent inputs and communication events.

[Headless link checkpoints](./input.md#headless-link-sessions) restore all players, pending transfers and the shared timeline. The [CLI replay test](../test/link_checkpoint.py) compares every player’s screen after branching and replaying identical inputs with different step sizes. It covers two through four players in 8-bit normal, 32-bit normal and multiplayer modes. The [cable tests](../src/core/link_cable.zig) check word ordering, busy flags and interrupt deadlines at both normal clock speeds and all four multiplayer baud rates. Additional physical timing checks follow the evidence-driven hardware verification process.

- [x] **REQ-072 — Multiboot**

The emulator shall support GBA multiboot behavior and compatible software transfers through emulated communication interfaces.

The local Single-Pak session boots cartridge-free guests with the selected BIOS. Headless two-, three-, and four-player runs of *Kirby: Nightmare in Dream Land* (USA) transferred Bomb Rally from one cartridge and reached the round. [Single-Pak setup](./input.md#local-link-cable)

## 9. Desktop User Interface

- [x] **REQ-073 — Platform support**

The desktop application shall support macOS on Apple Silicon and Linux on x86-64 and ARM64 where the required graphics capabilities are available.

- [x] **REQ-074 — Linux display servers**

The application shall support both Wayland and X11 environments.

[CI](../.github/workflows/ci.yml) covers Apple Silicon and both Linux architectures. On Linux, Mach uses Vulkan with Wayland or X11. The player handles [window activation](../src/desktop/linux_activation.zig) and [file drops](../src/desktop/linux_drop.zig) on both display servers.

- [x] **REQ-075 — Native appearance**

The UI shall follow modern platform conventions for typography, window behavior, controls, menus, keyboard shortcuts, and visual layout without requiring native widget frameworks.

The [library](../src/library/library.css) uses system typography and adapts to narrow windows. The [macOS player](./input.md#macos-player) uses AppKit menus, standard shortcuts and file pickers. The [Linux player](./input.md#linux-player) uses GTK dialogs and an F1 quick menu. Both support [keyboard navigation in the library](./input.md#game-library).

- [x] **Desktop design and logo refresh** — The [Sunset icon](../src/desktop/branding/sunset.svg), [pixel wordmark](../src/desktop/branding/wordmark.svg) and library ridgeline take their colors and shapes from the [Pages player](../site/player.mjs). The library adapts to light and dark appearances. The artwork stays outside gameplay.

- [ ] **REQ-157 — Desktop accessibility**

Players shall be able to browse the library, launch a game and change settings using only the keyboard. Focus shall be visible, follow a logical order and return to the invoking control when a dialog closes. Controls shall expose their names, roles and states to screen readers. Verify these workflows with VoiceOver on macOS and Orca on Linux.

- [x] **REQ-076 — Custom Zig GUI**

The user interface shall be implemented in Zig using the project's permitted rendering and platform abstractions.

- [x] **REQ-077 — Theme support**

The application shall support light and dark themes, automatic system-theme selection, and configurable appearance.

Library settings offer Follow System, Light, Dark, and custom INI themes for the library and dialogs. The game background has a separate display setting (REQ-143). Runtime verification of live previews and named palettes on macOS is pending. [Appearance and custom themes](./input.md#appearance-and-custom-themes)

- [x] **REQ-078 — Game library**

The application shall provide a browsable game library with search, filtering, sorting, favorites, recently played games, and optional cover art and metadata.

The macOS library scans a folder recursively, displays regional packaging and cartridge scans for recognized ROMs, and launches paired IPS, UPS, BPS, and xdelta hacks, including members of ZIP, RAR, and 7-Zip archives. Users can search all games, favorites, or recently played titles and sort by title or last played. Favorites and play history follow each ROM or patch by content. [Game library](./input.md#game-library)

- [x] **REQ-139 — Single-window library settings**

All settings opened from the game library, including global preferences, per-game overrides, and their nested editors, shall appear as views within the library window. Back navigation shall return to the previous view and preserve the selected game, search, filters, and sort order.

- [x] **REQ-079 — Game management**

Game-specific saves, states, settings, screenshots, recordings, and metadata shall be accessible through a unified interface.

The macOS library’s **Game Details…** view shows metadata, opens per-game settings, and reveals saves, states, screenshots, and recordings in Finder. Existing PNG and QuickTime exports can also be linked to a game. [Game library](./input.md#game-library)

- [x] **REQ-080 — Session management**

Users shall be able to resume sessions, launch games directly, switch games, and manage multiple emulation instances.

The macOS player can stop or restart a cartridge, continue each game from its library checkpoint, resume the last session, and run independent games in separate player windows. Pause When Unfocused is optional. Each window can stay on top. The Window menu switches between running players. [Desktop player controls](./input.md#playing-and-replaying-input)

- [x] **REQ-081 — Controller-first usability**

Core gameplay and library operations shall remain usable with a controller without requiring a mouse.

On macOS a controller can open the quick menu, open the library, choose or change its folder, search with an on-screen keyboard, filter and sort games, toggle favorites, choose a patch base, launch a game, and return to gameplay. [Controller controls](./input.md#game-controllers-on-macos)

- [x] **REQ-082 — High-DPI UI**

The interface shall remain sharp and readable on Retina and other high-density displays, with scalable interface elements.

The macOS player uses the display’s backing pixels for game rendering. The library and desktop dialogs offer 100%, 125%, and 150% interface sizes and fit their initial windows to the active screen. [Window scaling](./input.md#window-scaling)

- [x] **REQ-083 — Keyboard navigation**

Players shall be able to open and browse the desktop game library, launch a game, and navigate, save, or dismiss Settings using the keyboard. [Keyboard navigation](./input.md#keyboard-navigation)

- [x] **REQ-084 — OS integration**

The application shall support native file dialogs, drag-and-drop ROM loading, file associations, system menus, and platform-appropriate application behavior.

The macOS app declares the GBA document type in its [bundle manifest](../src/desktop/branding/Info.plist) and provides [AppKit menus and native file dialogs](../src/desktop/macos_menu.zig). The player accepts a single `.gba` file dropped onto its window and handles Finder opens, including when it is already running.

- [x] **REQ-085 — Configuration persistence**

Application and per-game preferences shall persist across sessions using a documented, portable configuration format.

Desktop settings are saved to a user-level INI with global defaults and per-ROM overrides. [File location and format](./input.md#portable-desktop-settings)

## 10. Headless execution and automation

- [x] **REQ-094 — Headless execution**

The emulator shall operate without a graphical interface for automated tests, scripted execution, benchmarking, and external tooling.

- [x] **REQ-095 — Programmatic interface**

The emulation core shall expose a documented Zig API for machine control, input injection, memory access, state capture, and event observation.

The [native embedding guide](./embedding.md) covers frame stepping, button masks, checkpoints, work RAM inspection, and instruction callbacks.

- [x] **REQ-096 — Automation**

Developers shall be able to execute ROMs with predefined inputs and collect reproducible outputs, memory snapshots, screenshots, and diagnostic traces.

The headless CLI replays frame-indexed inputs, writes machine states and screenshots, and checks the final frame and framebuffer digest. Diagnostic bundles preserve the input sequence and failure context for replay. [Recording and replay](./input.md#operating-a-game-from-an-agent)

## 11. Novel Features

- [x] **REQ-101 — Reproducible bug reports**

The application shall support exporting portable diagnostic bundles containing relevant settings, logs, input recordings, state captures, and execution metadata without automatically including copyrighted ROM or BIOS data.

- [x] **REQ-103 — Library activity and custom collections**

The game library shall show playtime and last played and allow players to organize games into named collections. A game may belong to multiple collections.

The desktop library shows foreground playtime and last played. Playtime tracking is optional, follows games by content fingerprint, and is included in portable backups. Players can create, rename, delete, and filter custom collections. Membership follows each ROM or patch fingerprint and travels in portable backups. [Game library](./input.md#game-library)

- [x] **REQ-104 — Extensible tooling**

The project shall expose stable interfaces allowing external utilities to inspect or control emulation without modifying the core.

## 12. Performance and Reliability

- [x] **REQ-105 — Full-speed execution**

The emulator shall sustain the GBA's native operating speed and approximately 59.73 Hz video cadence on supported baseline hardware, including demanding commercial games.

[Zeleste on Linux](./profiling.md#linux-playback-during-gameplay) sustained 59.73 FPS across Wayland and X11. On an M3 Pro, [NASCAR Heat 2002](./performance-experiments-archive.md#reversing-against-a-divider-in-nascar-heat-2002) submitted every frame at 59.74 FPS in both 900-frame gameplay windows.

- [x] **REQ-106 — Performance headroom**

The emulation core shall support substantially faster-than-real-time execution when uncapped, targeting at least 10× native speed in headless benchmarks on representative supported desktop hardware. For agents exploring a game at uncapped speed, the goal is to beat PyBoy in emulated seconds per wall-clock second on the same host. Compare representative workloads for each console with matched input and observation intervals, and record the ROMs, emulator versions, and audio and video settings.

The [M3 Pro baseline](./profiling-baseline.md) exceeded the 10× target even on its slowest fresh-start workload, LeafGreen at 2,230 FPS (37×). The separate same-host PyBoy comparison remains outstanding.

- [x] **REQ-107 — Frame pacing**

The application shall minimize frame-time variance, visual stuttering, unnecessary frame duplication, and audio/video drift.

The player schedules frames against the previous deadline to compensate for polling jitter and bounds catch-up after a stall. Its hitch indicator measures render cadence. Physical display timing remains unmeasured. [Player scheduler](../src/desktop/desktop.zig) · [Frame timing](../src/desktop/fps.zig)

- [x] **REQ-108 — Input latency**

The application shall minimize host-side input-to-display latency and offer configurable synchronization options appropriate to high-refresh-rate displays.

The desktop player polls input before emulation and offers optional one-frame run-ahead (REQ-059). Frame pacing was reviewed under REQ-107. The player defaults to triple-buffered VSync. Players can switch to immediate presentation live, globally or per game. [Display settings](./input.md#window-scaling)

- [x] **REQ-109 — Resource efficiency**

Normal gameplay shall avoid excessive memory allocation, redundant frame copies, unnecessary GPU synchronization, and avoidable background CPU usage. An agent shall be able to branch from a checkpoint and run many independent instances on one machine. Keep CPU time per emulated frame and incremental memory per instance low so more branches can advance within a fixed CPU and memory budget.

The [branch benchmark](./profiling-baseline.md#headless-branch-scaling) scaled from 70.50× at 6.02 MiB peak RSS with one worker to 426.79× at 45.31 MiB with 32, with every path verified against serial replay. Across the 30 paired [headless memory measurements](../site/memory.csv), Zaza used less peak RSS than mGBA on every sampled game, with medians of 9.47 MiB and 11.72 MiB respectively. The desktop player skips covered-window rendering and unnecessary idle work under REQ-114. The sibling Zaza TAS project exercises fast in-process checkpoint branching in active use. Continue profiling desktop copies, GPU waits and background CPU usage when a measured bottleneck or regression warrants it.

- [x] **REQ-110 — Memory safety**

The application shall enforce explicit memory ownership and lifecycle management, with automated checks for leaks, invalid accesses, and resource lifetime errors.

[CI](../.github/workflows/ci.yml) runs Zig tests with Debug safety checks on macOS and Linux. The [display worker](../src/display/worker.zig) releases its allocation on startup failure or shutdown. Its [machine test](../src/tests/machine_display_tests.zig) uses the leak-checking test allocator. [Battery file tests](../src/state/battery_file.zig) check that a failed load releases the save lock.

- [x] **REQ-111 — Concurrency**

Concurrent rendering, audio, input, and emulation activities shall not introduce races, nondeterministic emulation results, or corrupted machine states.

The [scanline worker](../src/display/worker.zig) consumes ordered snapshots, and the [threaded display tests](../src/tests/machine_display_tests.zig) compare CPU and bus state, DMA, IRQs, scanout, enhanced pixels and every audio sample. The [branch benchmark](./profiling-baseline.md#headless-branch-scaling) checks all concurrent paths against serial replay. The [desktop PCM queue](../src/desktop/playback_buffer.zig) uses atomic producer and consumer cursors, and the [player](../src/desktop/desktop.zig) coordinates UI, input and emulation access with atomic settings and a machine-access mutex. Broader combined desktop race stress coverage remains deferred pending a concrete concurrency issue.

- [x] **REQ-113 — GPU resilience**

The application shall handle graphics-device initialization failures, device loss, and unsupported GPU capabilities gracefully.

The macOS player reports Metal startup failures, retries transient drawable misses, and falls back to nearest filtering when MMPX initialization fails. A terminal graphics error stops playback and leaves save controls available. `zig build test-desktop-gpu` exercises the device-loss callback offscreen. [Player recovery](./input.md#recovering-from-a-stopped-game)

- [x] **REQ-114 — Battery and idle efficiency**

The application shall avoid unnecessary GPU and CPU workloads while paused, minimized, or idle.

The macOS player redraws static views on demand, slows idle input polling, and parks the audio output after queued samples drain. Minimized or fully covered players skip display rendering while gameplay and recordings continue.

## 13. Accuracy, Compatibility, and Testing

- [x] **REQ-115 — Hardware conformance**

The emulator shall reproduce hardware behavior using evidence from applicable publicly available GBA test suites, including GBA Suite, Armwrestler, and FuzzARM, as well as documented console measurements. Investigate failing cases and record any justified deviations from suite expectations. Use hardware-backed results to decide corrections when emulator-generated references, BIOS assumptions, or test expectations differ. Suite scores are diagnostic indicators. Complete passes are desirable where the expectations reflect the applicable hardware behavior.

The [recorded scores](../site/scores.json) show full passes for FuzzARM and Armwrestler. SingleStepTests, the mGBA suite, and gba-tests have remaining suite differences. The [hardware accuracy closeout](./hardware-verification.md#hardware-accuracy-pass-closeout) records the evidence and deferred cases. The current mGBA suite run retains 6,988/6,998 with the same failure messages as the preceding build. Reopen investigation when hardware evidence or a compatibility issue identifies a concrete discrepancy. [Suite runner](../test/accuracy.py)

- [x] **REQ-116 — Commercial compatibility**

Assume every commercial GBA game is playable. Treat any commercial game that fails to boot or prevents the player from progressing as an emulator bug.

The maintainer reports exercising the full commercial game catalog in Zaza. The [recorded benchmark corpus](../site/benchmarks.csv) contains successful headless runs for all 1,589 benchmarked ROMs. [Library benchmarks](./profiling.md#benchmark-multiple-emulators) check startup and unattended execution for crashes. Game-specific progress and compatibility reports remain ordinary bugs to reproduce and fix.

- [x] **REQ-117 — Homebrew compatibility**

The emulator shall support hardware-compliant homebrew software, demos, and diagnostic ROMs without commercial-game-specific assumptions.

- [x] **REQ-118 — Regression testing**

Previously verified hardware behaviors and game compatibility results shall be protected by automated regression tests.

[CI](../.github/workflows/ci.yml) runs unit and differential tests. When a game exposes a hardware bug, a focused test can reproduce it without the ROM. For example, Carrera Power Slide exposed an early EEPROM write completion. The [DMA3 test](../src/core/bus.zig#L2022) checks both EEPROM sizes one cycle before completion and on the exact cycle the device becomes ready. Periodic [library benchmarks](./profiling.md#benchmark-multiple-emulators) check for crashes across more games.

- [x] **REQ-119 — Differential validation**

The project shall support comparing deterministic execution results against trusted emulator references and documented real-hardware captures.

The [CPU runner](../test/cputest.zig) compares instruction results with [reference vectors](../test/CPU-TEST-RESOURCES.md). The [hardware log](./hardware-verification.md) compares the same probes in Zaza and on a GBA, including register values and cycle counts.

- [x] **REQ-120 — Hardware verification**

Timing-sensitive behavior and emulator discrepancies shall be evaluated against real GBA hardware evidence when available.

The [console captures](./hardware-verification.md) informed fixes for DMA source mode 3, reserved Thumb branches, keypad interrupts, memory contention, prefetch, DMA and HALT timing, and Direct Sound FIFO behavior. Hardware verification continues as needed. Reuse existing captures first and batch new probes when a specific discrepancy requires a console measurement.

- [x] **REQ-121 — Cross-platform consistency**

Emulated machine behavior shall be identical across supported operating systems and CPU architectures for equivalent configurations.

Native and [WebAssembly](./web.md) frontends import the same libzaza module and bundled BIOS. Target-specific JIT backends fall back to the shared interpreter when unavailable, and the state codec uses explicit little-endian fields and excludes host pointers. The [native CI matrix](https://github.com/braheezy/zaza/actions/runs/52068983153) passed on macOS ARM64, Linux ARM64 and Linux x86-64, including the shared movie fixture under REQ-151. A local ReleaseFast comparison of the native CLI and its embedded WebAssembly package built from the `da39a62` core sources used Node.js 26.15.1 and identical 180-frame input tracks for Sunset, Zeleste, the synthetic Direct Sound ROM and an input-driven SRAM probe. All 720 native RGB frames and 393,136 stereo sample pairs matched exactly. The SRAM probe also produced identical 32 KiB battery saves. The scripts and reports are in the local `zig-out/cross-platform-check/` directory. Full portable-state comparisons across browser and native hosts and broader workload coverage remain deferred pending specific inconsistencies.

- [x] **REQ-123 — Fuzz testing**

ROM parsing, save-state loading, instruction decoding, memory access, cartridge handling, and other relevant inputs shall be subject to automated robustness testing.

`zig build test` replays the [fuzz corpus](../src/tests/fuzz.zig) for ROM initialization, save chip detection, ARM and Thumb execution, bus accesses, save-state decoding and EEPROM commands. The state tests also recompute the payload digest to reach the decoder and check that rejected loads leave the running state unchanged.

On macOS, `zig build test -Dtest-filter=fuzz --fuzz=1K` explores new inputs. Use a narrower filter such as `-Dtest-filter='fuzz bus'` to focus on one target. Check the fuzzing report for crashes even when the pinned Zig build runner exits successfully. The first run exposed a crash on an unused I/O write at `0x04B01C1C`, now covered by a [bus regression test](../src/core/bus.zig#L1642).

- [x] **REQ-124 — Performance regression testing**

CPU performance, rendering throughput, startup time, memory consumption, and frame pacing shall be benchmarked against reproducible baselines. For branching workloads, report aggregate emulated seconds per wall-clock second and peak resident memory as the number of concurrent instances increases on a fixed host.

The [profiling guide](./profiling.md) covers startup, playback, memory, and throughput. The [branch benchmark](../test/bench_branches.zig) measures 32 branches. The [headless scaling baseline](./profiling-baseline.md#headless-branch-scaling) records aggregate throughput and peak RSS for 1–32 concurrent instances using a generated cartridge.

## 14. Distribution and Project Quality

- [x] **REQ-125 — Open source**

The project shall be openly developed and distributed under a license compatible with its dependency and contribution policies.

The [public GitHub repository](https://github.com/braheezy/zaza) is identified as Apache-2.0 licensed. It includes the [Apache 2.0 license](../LICENSE), [NOTICE](../NOTICE), [third-party notices](../THIRD_PARTY_NOTICES), public issue tracking, releases and [source build instructions](../README.md#build-from-source). Dependency provenance and license notices are maintained under REQ-013.

- [x] **REQ-126 — Homebrew and source installation**

The project shall provide a Homebrew formula that builds Zaza from source on macOS and document how to build and install Zaza directly from source on supported platforms.

The [Homebrew formula](https://github.com/braheezy/homebrew-tap/blob/main/Formula/zaza.rb) builds the macOS app with Zig. The [source instructions](../README.md#build-from-source) cover the toolchain, desktop build, and installation prefix on macOS and Linux.

- [x] **REQ-127 — Self-contained runtime**

End users shall not need to install Zig, Mach, an SDK, or a development toolchain to run the application.

- [x] **REQ-128 — Portable configuration**

Users shall be able to relocate or back up their game library metadata, saves, recordings, states, and configuration without proprietary cloud services.

The desktop File menu exports and restores a versioned ZIP containing game data, settings, and library associations. [Portable backups](./input.md#portable-backups)

- [x] **REQ-129 — Local-first operation**

All core emulation, local multiplayer, library management, and gameplay functionality shall operate without an internet connection.

The player opens local ROMs, patches, saves, and linked games. The library reads a bundled catalog and local user data. Online artwork retrieval is optional. [Library catalog](../src/library/catalog.zig) · [Player guide](./input.md)

- [x] **REQ-130 — Privacy**

The application shall not collect telemetry, upload ROM contents, or transmit user data without explicit user consent.

- [x] **REQ-131 — Documentation**

The project shall maintain user-facing documentation, supported-platform information, compatibility data, and technical documentation for its public interfaces.

The README covers platforms and conformance results. The player guide documents controls and workflows, the profiling baseline records game-specific results, and the embedding guides describe the native and browser interfaces. [README](../README.md) · [Player guide](./input.md) · [Game benchmarks](./profiling-baseline.md) · [Native API](./embedding.md) · [Web API](./web.md)

- [x] **REQ-132 — Diagnostic build identification**

Diagnostic bundles shall identify the Zaza revision that produced the report and record the Zig version, optimization mode, operating system, and CPU architecture.

The desktop player writes the build revision to `settings.revision` in `diagnostic.json`. [Build revision](../build.zig) · [Diagnostic fields](../src/desktop/diagnostic.zig)

- [x] **REQ-133 — Feature parity**

The completed product shall offer a competitive superset of the most useful established GBA emulator capabilities, combining hardware fidelity, gameplay enhancements, peripheral compatibility, developer tooling, and modern desktop usability in a single application.

The [desktop player and libzaza feature list](../README.md#features) cover save states, rewind, run-ahead, cheats, input recording, playback speed controls, display and audio enhancements, ROM patches, a managed library, peripheral emulation and multiplayer. Developer and agent workflows add memory inspection, instruction hooks, deterministic movies, checkpoint search, TAS playback, browser execution and native embedding. REQ-001 covers competitive performance and REQ-002 covers the hardware accuracy baseline. Feature acceptance is based on these shipped capabilities, with new feature requests handled as separate improvements.

- [x] **REQ-135 — RetroAchievements support**

The desktop player shall support RetroAchievements for compatible games, including account sign-in, achievement progress, and submission of unlocks. The integration should identify games from their ROM data using the service's supported hashes, evaluate achievement logic against emulated memory and frame events, and send unlock and progress events through the service API. Network access and account use shall be optional; offline play shall continue normally.

The [desktop integration](../src/desktop/achievements.zig) uses the MIT-licensed rcheevos 12.5.0 C runtime under REQ-007 and REQ-008. Zig generates bindings, links rcheevos statically for desktop builds and tests, and handles HTTPS. The [credential store](../src/desktop/achievement_keychain.zig) uses the macOS Security framework or dynamically loads libsecret on Linux to save login tokens through the OS under REQ-008. The [desktop session tests](../src/desktop/game_session.zig) use mocked server responses. Live account verification remains open. [Sign-in and softcore behavior](./input.md#retroachievements)

## 15. Agent operation and web and native embedding

- [x] **REQ-134 — First-class agent operation**

The released application shall expose a documented, stable interface for an agent to start a ROM, observe the screen, apply GBA buttons for an exact number of frames, and inspect the result in the same session. Emulated time shall wait while the agent decides. An evaluation harness shall be able to record the inputs and starting configuration so another user can reproduce the attempt. Use `zaza-cli session <rom> --record <transcript>` to record an attempt and `zaza-cli replay-session` to verify it.

- [x] **REQ-136 — Efficient web embedding**

A web application shall be able to embed Zaza, load a user-supplied ROM, deliver controller input, and present video and audio using the same emulation core as the desktop player. Zeleste’s website pins the Zaza web package and uses it for ROM loading, keyboard input, canvas video, Web Audio, and battery saves. [Web embedding guide](./web.md)

- [x] **REQ-137 — Native Zig embedding**

A Zig host can import libzaza, supply in-memory cartridge and BIOS images, advance frames from button state, consume RGB frames and PCM, and manage saves and in-process checkpoints. The CLI and desktop player use that interface. The host owns presentation, storage and pacing. See [Embedding libzaza](./embedding.md).

- [x] **REQ-138 — Libretro core**

The project shall provide a loadable libretro core backed by libzaza. A frontend such as RetroArch shall be able to load a GBA ROM, supply controller input, present video and audio, persist cartridge saves, and create and restore save states through the libretro API. Verified with a C frontend loading the macOS shared core. See the [build instructions](./embedding.md#libretro).

- [x] **REQ-140 — Render only the observation frame in headless sessions**

Headless sessions shall offer an opt-in `--render=last` mode. For a multi-frame step, compose pixels only for the final frame. Given the same starting state and inputs, the observed framebuffer, guest state and audio shall match full rendering at each step boundary. Preserve display timing, interrupts, DMA and mid-frame effects throughout the step.

[Headless sessions](./input.md#operating-a-game-from-an-agent) accept `--render=last`. [Machine tests](../src/tests/machine_display_tests.zig) compare CPU and bus state, audio samples, and observed frames with HBlank DMA active. A [CLI test](../test/session_cli.py) checks STOP, wake, checkpoint restore, and recording without a commercial ROM.

## 16. Tool-assisted speedrunning (TAS) and headless agent control

Prioritize the controls, observations and replay capabilities shared by TAS authors and agents. An agent shall be able to learn how an unfamiliar game works through play without requiring a human to script the game or supply a memory map.

### Shared controls, exploration and replay

- [x] **REQ-144 — Input polling and lag frames**

Zaza shall report which frames the game polled for input and identify lag frames. A poll alone shall not imply that the game can act on input.

Native hosts can check `inputPolled()` after each frame. The [headless session](./input.md#input-polling-and-lag-frames) reports each step’s polling history and cumulative lag count. The [CLI test](../test/session_cli.py) checks both rendering modes, checkpoint restores and replay.

- [x] **REQ-148 — Selectable observations**

Authors and agents shall be able to compare screens and inspect read-only GBA state across frames and branches, including tilemaps, sprites, scrolling and changes in RAM. Evaluation harnesses shall be able to restrict observations to visuals, allow hardware inspection or include optional game-specific information.

[Graphics observations](./input.md#inspecting-graphics-and-tilemaps), [work RAM search](./input.md#finding-addresses-by-comparing-work-ram), screenshots and contact sheets support visual and hardware-aware branch comparisons. The sibling checkout `../zaza-tas` adds ROM-specific profiles and named read-only watches for game-aware observations. Evaluation harnesses select which tools and information to expose. Strict isolation of a restricted evaluation agent belongs in the external harness.

- [x] **REQ-145 — Event-driven execution**

Authors and agents shall be able to apply input until a selected event occurs or a frame limit is reached. Events shall include input polling, screen changes, visual stability and changes to watched memory. Zaza shall report why execution stopped and how many frames elapsed.

[Headless sessions](./input.md#waiting-for-an-input-poll) support bounded waits for input polling, [screen changes and visual stability](./input.md#waiting-for-the-screen-to-change-or-settle), and [changes in work RAM](./input.md#reading-and-watching-work-ram). The [CLI test](../test/session_cli.py) verifies stop reasons, elapsed frames and replay in both rendering modes.

- [x] **REQ-146 — Persistent checkpoints and branches**

Authors and agents shall be able to name checkpoints, revisit earlier decisions and resume alternative input histories across sessions without losing other branches.

[Headless sessions](./input.md#named-checkpoints-and-branches) can save, list, restore and drop named checkpoints. The [CLI test](../test/session_cli.py) resumes a recorded session, compares two branches at the same frame and verifies the continued recording.

- [x] **REQ-147 — Batched exploration**

Authors and agents shall be able to try multiple input sequences from the same checkpoint in one request, compare their outcomes and continue from a selected result. Trying alternatives shall leave the active game unchanged until selection.

[Headless sessions](./input.md#comparing-candidate-actions) can preview multiple routes, inspect candidate screens and work RAM, and commit one result. The [CLI test](../test/session_cli.py) checks isolation and replay of the selected inputs in both rendering modes.

- [x] **REQ-149 — Compact visual comparisons**

Authors and agents shall be able to request visual summaries of changes over time or across branches, including highlighted differences, keyframes and side-by-side outcomes.

[Candidate contact sheets](./input.md#candidate-contact-sheets) show the starting screen and each alternative with optional pixel highlighting. The [keyframes command](./input.md#keyframes-over-time) summarizes transitions during steps and event waits. The [CLI test](../test/session_cli.py) compares panels with individual screenshots in both rendering modes.

- [x] **REQ-153 — Compact action language**

The headless interface shall let authors and agents express movement and other actions concisely using timed button combinations, waits, repetition and named sequences. They shall be able to compose, replay and shorten sequences while checking that they still reach the intended outcome.

[Headless actions](./input.md#composing-and-shortening-actions) support named sequences, repeats and frame prefixes in both execution and exploration. The [CLI test](../test/session_cli.py) compares shortened candidates and verifies replay from expanded inputs.

- [x] **REQ-151 — Verifiable input movies**

Authors and agents shall be able to export a selected route as uninterrupted frame-by-frame inputs, excluding discarded attempts and session commands. A documented movie format shall specify initial conditions and input timing so users can calculate duration independently and reproduce a run from power-on. Automated replay checks shall compare machine state at regular intervals across supported platforms and report the first mismatch.

The [headless movie commands](./input.md#verifiable-input-movies) export the final controller route and verify portable state hashes at startup, every 60 frames and at the end. [Session tests](../test/session_cli.py) compare the same [movie fixture](../test/wait.movie) on the CI matrix. [CI at 590bde5](https://github.com/braheezy/zaza/actions/runs/52068983153) passed the session step on macOS ARM64, Linux ARM64 and Linux x86-64. Both rendering modes verify the same 61-frame fixture. Altered inputs and hashes trigger mismatches at frames 60 and 61 respectively.

### Headless agent learning and memory

- [x] **REQ-154 — Learning from play**

An agent shall be able to relate actions to changes in graphics and memory, test its interpretations by replaying alternative actions and define reusable movements from the results. For example, it could learn how to move one tile and distinguish a blocked path from a change in facing direction.

[Movement probes](./input.md#probing-movement) compare four directional trials against idle play. The [CLI test](../test/session_cli.py) checks movement timing, a possible obstruction, coordinate candidates and reproduction with a named action.

- [x] **REQ-152 — Persistent maps and game knowledge**

An agent shall be able to build, query and revise maps, landmarks, routes and learned game rules as it plays. It shall be able to retain discoveries across restores and sessions while distinguishing what it learned on other branches from the current game state.

[Exploration maps](./input.md#building-an-exploration-map) retain agent annotations, directed paths and observation sources in ROM-specific JSON files. The [CLI test](../test/session_cli.py) checks candidate discoveries, checkpoint restores, route queries, revisions and cross-session loading.

- [x] **REQ-155 — Spectating agent play**

Viewers shall be able to follow the active game and see the observations behind an agent’s decisions during play. The presentation shall distinguish speculative outcomes from committed progress without controlling the session. Each viewer shall be able to pause, replay from any retained point at different speeds and return to live play independently.

The [local spectator page](./input.md#watching-an-agent-play) shows the active screen, inputs, candidate outcomes, agent messages and map discoveries. The [spectator test](../test/spectator_cli.py) checks that previews stay separate until committed and commentary stays out of replays.

- [x] **REQ-156 — Remote spectating and session history**

An operator shall be able to publish an agent run to a separate viewer host without exposing emulator controls. Viewers shall be able to replay from the beginning with synchronized observations and commentary. A publishing interruption shall not interrupt play or prevent later catch-up.

The [spectator log and publisher](./input.md#publishing-and-replaying-a-spectator-session) support live and recorded viewing. The [relay test](../test/spectator_relay.py) checks interrupted transfers, session mismatches and historical observations.

### Desktop TAS playback

- [x] **REQ-150 — TAS replay support**

Users shall be able to import frame-aligned GBI inputs, package them with the required starting state and watch the game run in Zaza through Open Replay.

The [GBI playback guide](./input.md#importing-frame-aligned-gbi-inputs) documents the supported timing and the tested Super Mario Advance 4 route. Hardware verification applies to the original run. Further TAS support is ongoing. A desktop timeline editor for inspecting lag frames, editing inputs, rerecording and comparing branches is deferred.

Foreign movie compatibility must preserve hardware-accurate default emulation. Any deliberate deviation to reproduce a source emulator's behavior requires an explicitly selected compatibility mode, scoped to the movie session and recorded in its replay metadata. Hardware measurements determine changes to the default core.
