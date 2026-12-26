# Direct peer play (REQ-069)

## Direct connections

Each computer runs both cartridges in player order. Player 1 listens once
on a TCP address and player 2 connects directly. The listener closes after
accepting one connection. No account, lobby, discovery service or relay is
required. Use loopback for testing, or a trusted private LAN or VPN with
a reachable host. This prototype has no authentication or encryption.
Keep it off the public Internet.

## Desktop sessions

Follow the [Host and Join instructions](./input.md#desktop-netplay). Both
desktops use the same [live worker](../src/netplay/live.zig). It advances
the cable on a background thread, samples local controls and publishes
the latest local frame and buffered PCM to the UI. The UI stays responsive
during setup and can cancel the worker before freeing the machines.
Desktop peers use a separate hello fingerprint covering both cartridge
and BIOS identities, save hardware families, input delay and save mode.
They verify the initial machine state after synchronizing battery data.
Connect desktop to desktop. CLI sessions use a separate command protocol.

### Save ownership

The [desktop setup guide](./input.md#desktop-netplay) describes all three
modes. Temporary sessions skip file access and save exchange. For persistent
sessions the [link session](../src/desktop/link_session.zig) locks just the
local writer’s netplay files. Each lock lasts until shutdown. A second
writer cannot open a locked slot.

After the hello matches, [save synchronization](../src/netplay/saves.zig)
visits Player 1 then Player 2. For each cartridge with save hardware,
the designated writer sends a little-endian u32 length and the initial
battery contents. The receiver checks the size against the local cartridge
before reading into its fixed storage. EEPROM may start undetected with
zero bytes or resolve to 512 or 8,192 bytes. Both peers need the same
starting bytes because each simulates both machines.

Reconnect uses the local checkpoint history without repeating the save
exchange. Before releasing the machines, the worker restores its latest
confirmed checkpoint. The UI joins the worker, atomically replaces each
changed local file and releases its lock. A crash before exit can lose
session progress. File writes are atomic per slot. There is no transaction
spanning the two players or a guarantee that both computers write the same
checkpoint if the final confirmation is lost and reconnection fails.

### Desktop controls and timing

Both peers need the same desktop build. The desktop hello identifies
revision 5 so earlier peers reject the session before reading input.
The [control layer](../src/netplay/control.zig) extends the 10-byte input
record with three little-endian u64 values in microseconds. Each packet
carries its local send time, the latest received peer timestamp and the
time that packet waited locally before the reply. A peer subtracts that
wait from elapsed time on its local monotonic clock. Each fresh echo
contributes one eighth of the smoothed RTT after the first measurement.
A gap of at least 250 ms between packets counts as one stall on recovery.

Bits 10 and 11 of the button word request pause and resume respectively.
Peers apply the request at its numbered tick. Network ticks continue while
paused, so the watchdog still detects disconnects. Only running ticks
advance the GBAs and enter the checkpoint input log. The peers compare
state every 60 network ticks even if both machines are paused.

### Shared reset and departure

Bit 12 carries one reset vote. Both players must vote during the same pause.
Resuming or reconnecting clears pending votes. At the next confirmed state
check after approval, both peers restore the local startup checkpoint,
preserve each cartridge’s battery contents and clock, and advance a neutral
frame. That frame has a distinct checkpoint number so a lost confirmation
can fall back to the pre-reset state. Peers verify the new digest before
committing the checkpoint and remain paused.

Bit 13 signals an intentional departure. The receiver recognizes it as soon
as the packet arrives, even if earlier inputs are still queued. The sender
allows about 300 ms for the worker to finish before shutting down the socket.
A peer that receives the departure exits directly. A broken connection
without a departure packet still triggers recovery.

### Desktop reconnection

At launch both peers contribute random values to a session identifier.
The [reconnect handshake](../src/netplay/reconnect.zig) checks this identifier
so unrelated sessions with the same cartridges cannot accidentally join.
Anyone observing the unencrypted traffic can see the handshake. Use a
trusted LAN or VPN.

After initial state agreement, a dropped stream or watchdog timeout starts a
20-second retry window. The host listens on the original address and port.
The guest retries automatically. Each connection attempt has a one-second
deadline including the handshake. Closing the player cancels outstanding work.

Each peer retains its two latest distinct confirmed frames in memory.
The digest exchange is a barrier, so a dropped reply can leave one peer
one confirmation ahead. Both offer their latest confirmed frame and select
the lower frame number. Each must have that checkpoint and agree on the
restored state digest. No checkpoint bytes cross the network. If verification
fails, the session ends. Reconnection discards speculative inputs and queued
audio, clears timing samples and starts a fresh input queue with both GBAs
paused. Either player can resume. Closing a window loses the in-memory session.

Run `zig build test -Dtest-filter=netplay` to cover a forced TCP drop, paused
restoration, resuming across another state check, a missed confirmation,
an unrelated session, retry expiry, shared reset, battery preservation and
intentional departure.

## Headless sessions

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

## Timed input

Use `play <samples> <delay> [local input file]` on both peers. Start both
commands within five seconds. For example, the host can enter
`play 120 3 host.txt` and the guest `play 120 3 guest.txt`. A file uses
zero-based replay rows such as these.

```text
0 Start
2 none
30 Right A
90 none
```

Omitting the file holds no buttons. Each run starts with neutral controls.
The delay is 0–8 frames, roughly 16.74 ms each. The scheduler samples both
players for 120 frames in this example. It plays three neutral frames while
the first inputs travel, then applies every sample in order, finishing at
`ok 123` from a fresh boot. Each new play command adds its delay again.
Use a single run for continuous input. The CLI uses scripted controls. Desktop sessions sample live input continuously.

The [scheduler](../src/netplay/scheduler.zig) targets the GBA frame period
using a monotonic clock. Late input pauses progression until it arrives.
The scheduler rebases its deadline after a stall. A receiver worker fills
a nine-record queue. The simulation thread keeps the corresponding local
records in a ring. Neither peer predicts missing buttons. During play,
roughly five seconds without frame progress shuts down the stream and
returns `NetplayTimeout`. A closed connection returns `NetplayDisconnected`.
Initial connection, hello and manual steps can still wait indefinitely.

## Headless protocol v3

- The CLI owns local files and commands. The peer module owns TCP and wire
  validation. The existing LinkCable scheduler owns transfer timing and IRQs.
  All serial traffic stays within the local simulation, even for games that
  transfer many words per frame.
- Both peers send before reading in each phase. The hello is seven ASCII
  bytes `ZAZALNK`, version byte 3 and a 32-byte BLAKE3 fingerprint of the two
  ordered transcript header digests. This covers ROM, BIOS, boot, initial
  save type and contents, and active RTC epoch. The CLI sends neither ROMs nor save files.
- A step carries little-endian start frame (u64), duration (u32) and local
  buttons (u16, low ten bits). Reject mismatched ranges before advancing.
  Both run the same ordered inputs, then exchange a 32-byte BLAKE3 digest
  of the ordered RGB frame digests. This detects visible divergence only.
  A mismatch or stream failure ends the run.
- Timed runs use the same 14-byte negotiation record with bit 15 set in the
  button field and delay in the low byte. Peers must agree on mode, delay,
  start and count. Each 10-byte input record carries the absolute application
  frame (u64) and local buttons (u16). Version 3 requires both peers to upgrade.
- Timed play starts by comparing 32-byte BLAKE3 digests of both machines and
  the cable. A mismatch stops the run before either player advances. The
  [state codec](../src/state/codec.zig) encodes CPU, RAM, display, audio,
  cartridge hardware, serial port state, pending transfer and cable clocks
  without host pointers or struct padding.
- Every 60 emulated frames and at the end of a shorter interval, both peers
  wait for a digest comparison. This synchronization point can add network
  delay. The digest covers the state, absolute frame and all applied input
  pairs since the last check. Queued future inputs stay outside the replay.
- On disagreement, [recovery](../src/netplay/recovery.zig) restores each
  peer's last agreed local checkpoint and replays the recorded input pairs
  once. A matching second digest allows play to resume. Otherwise both
  restore the checkpoint and exit with `NetplayRecoveryFailed`. This handles
  transient divergence while connected. It cannot repair conflicting input
  histories. Desktop sessions handle connection loss separately.
- Run `python3 -B test/netplay.py zig-out/bin/zaza-cli` to compare independent
  peers with a local cable in all three serial modes. Timed multiplayer tests
  cover delays of 0, 3 and 8 frames, mismatched delay, burst delivery,
  recovery, conflicting digests, disconnect and timeout. Run
  `zig build test -Dtest-filter="netplay recovery"` to exercise invisible
  RAM and clock drift, replay and rollback after conflicting input.

## Roadmap

1. Measure actual input stalls and jitter across LAN and VPN connections
   to tune the initial three-frame default.
2. Show the latest confirmed save in the UI and verify a final checkpoint
   before a graceful exit.
3. Evaluate authenticated encrypted Internet sessions and IPv6 separately.
   Manual addresses need a reachable host. Automatic NAT traversal can use
   discovery and rendezvous services. Networks that prevent direct connections
   need a relay or user-provided tunnel. Keep direct LAN play independent.
   Test recovery on physical networks before extending it to additional players.
