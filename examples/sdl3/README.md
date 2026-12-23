# SDL3 player

This standalone Zig package uses the checkout two directories above it.
Install SDL3 development headers and pkg-config (on macOS, `brew install sdl3 pkg-config`).
Use the Mach Zig version pinned in [build.zig.zon](build.zig.zon).

```sh
cd examples/sdl3
zig build run -Doptimize=ReleaseFast -- ../../site/sunset.gba
```

Pass a raw GBA ROM. The bundled emibios is included. When distributing a
binary, include the [license and notices](../../THIRD_PARTY_NOTICES).

### Package fetching

If the parent checkout already has its dependencies, reuse them with
`zig build run --system ../../zig-pkg -Doptimize=ReleaseFast -- ../../site/sunset.gba`.

On a fresh fetch, the pinned Zig build can report a hash mismatch for Mach's
transitive zigimg package. The archive unpacks with an extra directory.
If the reported hash starts with `N-V-__8AAHaZFwD`, run the following from
this folder and retry the build. This hashes the inner directory against
the existing dependency pin on the next build.

```sh
zig fetch ./zig-pkg/N-V-__8AAHaZFwD*/zigimg-204076da6e0cce50ca19c46570793deda6c2b8cb
```

### Controls

| Action | Keyboard | Gamepad |
| --- | --- | --- |
| Move | Arrow keys | D-pad |
| A / B | X / Z | East / South |
| L / R | A / S | Shoulders |
| Start / Select | Return / Backspace | Start / Back |
| Pause or resume | Space | |
| Advance one frame and pause | Period | |
| Fast-forward up to 4× without audio | Hold Tab | |
| Quick save / load | F5 / F9 | |
| Save / load by name | F6 / F10 | |
| Toggle mute / fullscreen | M / F11 | |
| Quit | Escape | |

The first connected gamepad and keyboard can be used together. Losing focus
pauses play. For named states, type up to 48 letters, digits, hyphens or
underscores in the window title prompt. Return confirms and Escape cancels.
Saving again under the same name replaces that state. The terminal reports
state operations and errors.

Files live under `.zaza-sdl3/<cartridge identity>/` in the working directory.
Battery data is written atomically when dirty, once per second and on exit.
Loading a state also restores battery memory, so it can replace later in-game
progress. Keep one player per cartridge in this directory.

### What the host had to supply

[main.zig](main.zig) passes one held-button mask to `runFrame` and uploads
`snapshotFrame` directly as RGB24. SDL handles scaling, device audio conversion,
input events and the window. The host sets deadlines using `frame_period_ns`.

Two parts are worth reviewing for future clients.

- **State bytes.** Public checkpoints borrow the ROM and BIOS. For persistent
  states [build.zig](build.zig) imports the desktop codec by source path.
  A public encode/decode API with identity validation would let a TUI, web host
  or desktop player choose storage, filenames and overwrite policy independently.
- **Audio batches.** The host creates a fixed writer, attaches a capture,
  runs one frame, detaches it and queues the bytes. A documented maximum
  buffer size and a helper returning the filled slice would remove the
  buffer-size guess and sink lifetime management. Queue depth, muting and
  resampling can stay with the host.
