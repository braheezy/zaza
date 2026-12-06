# Performance experiments

Use the [profiling guide](profiling.md) for commands. Search the [experiment archive](performance-experiments-archive.md) by ROM, guest PC or subsystem before revisiting a hotspot. Its opening table records rejected experiments and the evidence needed to reconsider them.

## Where to profile next

Island Xtreme’s writable IRQ wrapper can now replay its flag tests and branches. Together with sequential cartridge Thumb fetches, this closed 30% of the remaining CPU-time gap in frames 301–400. Passing the deadline across runner boundaries was flat. [IRQ replay and comparison with mGBA](performance-experiments-archive.md#replaying-irq-selection-in-island-xtremes-internal-work-ram)

Trace Zaza’s handling of the WarioWare RAM poll at `0x08000F62` in frames 11–50. Switching off mGBA idle detection more than erased its 6.30 ms advantage across frames 2–100. [Window timings and host samples](performance-experiments-archive.md#warioware-idle-detection-during-frames-2100)

## Recent results on ARM64 macOS

| Opening | Finding |
| --- | --- |
| Cubix – Clash ’N Bash | Direct register-bank lookup raised 3,000-frame boot throughput from 3,812 to 3,898 FPS against mGBA’s 4,492. Frames 2,601–3,000 improved in eight of eight pairs (156.25 to 153.05 ms median CPU). Doom II and ziggba interrupts lost 0.7% and 0.9% in three-run controls. Earlier measurements follow. Frames 2,601–3,000 took 152.6 ms on Zaza and 106.1 ms on mGBA. Zaza entered 92,000 IRQs against 91,600. On frame 2,701 both selected the same handlers, with 228 HBlanks on Zaza and 227 on mGBA. The dispatcher accounted for roughly 14 ms of the 46.5 ms gap. Across the six return instructions, only 1,266 batch entries occurred after the first pop. Each status-register write used the scalar path about 90,700 times inside the batch. The three stack loads accounted for 21 host samples in the mapped block-transfer helper. Counting ordinary IF writes misses flag changes applied by IRQ replay. Running MSR SPSR directly in the mapped loop passed scalar checks. Two 12-pair trials gained 1–2% over frames 2–3,000, but neither improved median time in frames 2,601–3,000. Dropped the trial. |
| WarioWare | Native signed ROM reads and MLA raised boot throughput from 2,933 to 3,328 CPU FPS (94.6% of mGBA). [Measurements](performance-experiments-archive.md#translating-signed-rom-reads-and-mla-in-warioware) |
| Dora and Bratz | Translating counted EWRAM lookup loops with two output streams raised boot throughput 15.6% in Dora and 13.2% in Bratz. [Measurements](performance-experiments-archive.md#translating-work-ram-lookup-loops-in-dora-and-bratz) |
| Crash Bandicoot | Translating the signed sample loop took frames 1,001–3,000 from 679 to 340 ms against mGBA’s 428 ms. Boot throughput reached 106.4% of mGBA. [Measurements](performance-experiments-archive.md#compiling-the-full-irq-sample-mixing-iteration) |
| Yu-Gi-Oh! Dungeon Dice Monsters | A recognized Thumb RAM poll returned to the scheduler at every LCD edge. Batching through quiet scanlines took Zaza from 17,679 to 29,153 FPS against mGBA’s 25,868. Excluding startup, frames 2–3,000 reached 95.4% of mGBA. [Measurements](performance-experiments-archive.md#batching-work-ram-polls-in-yu-gi-oh-dungeon-dice-monsters) |
| Cartoon Network Speedway | The ROM compiled no ARM memory loop in the diagnostic run. Following its RAM record updates exposed a separate target. Speedway reached 109.2% of mGBA in the later Yu-Gi-Oh! control runs. [Investigation](performance-experiments-archive.md#following-ram-record-updates-in-cartoon-network-speedway) |
| The Ant Bully | Translating complete ARM memory loops raised frames 2–3,000 from 3,237 to 3,612 FPS against mGBA’s 4,044. Frames 10–40 stayed flat. [Measurements](performance-experiments-archive.md#translating-arm-memory-loops-in-iwram) |

Record future findings here with the workload, frame range, baseline and outcome. Keep detailed timing tables, correctness checks and rejected variants in the archive.
