# Direct peer play (REQ-069)

## First milestone — two headless cable players

Each computer runs both cartridges in player order. Player 1 listens once
on a TCP address and player 2 connects directly. The listener closes after
accepting one connection. No account, lobby, discovery service or relay is
required. Use loopback for testing, or a trusted private LAN or VPN with
a reachable host. This prototype has no authentication, encryption or timeouts.
Keep it off the public Internet.

Build with `zig build cli`. In separate terminals, run these commands from
the checkout. Replace the loopback address on both sides with the host's
private IPv4 address for two computers. Each side supplies local files.

```sh
zig-out/bin/zaza-cli netplay host 127.0.0.1 8765 p1.gba p2.gba
zig-out/bin/zaza-cli netplay join 127.0.0.1 8765 p1.gba p2.gba
```

Use the same build and startup options. Type `step 60 A` on the host and
`step 60 B` on the joining peer. Both should print `ok 60`. Each step waits
for both players to submit the same frame count. Buttons can differ. Use
`none` to release all buttons. Each side can independently capture either
screen with `screen 1 host.bmp` or `screen 2 guest.bmp`. Enter `quit` on
both sides to finish. Persistent saves, threaded video, card scans and
checkpoint commands are unavailable in this mode.

## Boundaries and protocol v1

- The CLI owns local files and commands. The peer module owns TCP and wire
  validation. The existing LinkCable scheduler owns transfer timing and IRQs.
  All serial traffic stays within the local simulation, even for games that
  transfer many words per frame.
- Both peers send before reading in each phase. The hello is seven ASCII
  bytes `ZAZALNK`, version byte 1 and a 32-byte BLAKE3 fingerprint of the two
  ordered transcript header digests. This covers ROM, BIOS, boot, initial
  save type and contents, and active RTC epoch. No ROM or save data is sent.
- A step carries little-endian start frame (u64), duration (u32) and local
  buttons (u16, low ten bits). Reject mismatched ranges before advancing.
  Both run the same ordered inputs, then exchange a 32-byte BLAKE3 digest
  of the ordered RGB frame digests. This detects visible divergence only.
  A mismatch or stream failure ends the run. A stalled peer can block a step.
- Run `python3 -B test/netplay.py zig-out/bin/zaza-cli` to compare independent
  peers with a local cable in all three serial modes and test mismatches.

## Roadmap

1. Add a cancellable network worker with bounded input queues, deadlines and
   explicit disconnect events. Pipeline frame-numbered inputs a few frames
   ahead and move verification to periodic intervals. Measure stalls under
   injected delay and jitter before selecting a default input delay.
2. Add deterministic state checks covering CPU, memory, peripherals and cable
   state. Retain local checkpoints and agreed input history. Test resuming from
   the last common checkpoint, replay and clean abort if agreement fails.
3. Add desktop Host and Join to the link window, assign one local controller
   and display per peer, and show connection health. Coordinate pause and
   reset. Keep saves isolated until ownership and commit rules are defined.
4. Evaluate authenticated encrypted Internet sessions and IPv6 separately.
   Manual addresses need a reachable host. Automatic NAT traversal can use
   discovery and rendezvous services. Networks that prevent direct connections
   need a relay or user-provided tunnel. Keep direct LAN play independent.
   Defer additional players and Wireless Adapter sessions until recovery works.
