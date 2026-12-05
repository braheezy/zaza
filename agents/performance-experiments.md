# Performance experiments

Use the [profiling guide](profiling.md) for commands. Search the [experiment archive](performance-experiments-archive.md) by ROM, guest PC or subsystem before revisiting a hotspot. Its opening table records rejected experiments and the evidence needed to reconsider them.

## Where to profile next

Dora’s World Adventure reached 76.9% of mGBA and lost 4.2% against stock in the Crash controls. Profile its opening and check whether it pays for IRQ trace lookup. Yu-Gi-Oh! had the largest control regression at 4.8%. [Control timings](performance-experiments-archive.md#compiling-the-full-irq-sample-mixing-iteration)

## Recent results on ARM64 macOS

| Opening | Finding |
| --- | --- |
| Crash Bandicoot | Translating the signed sample loop took frames 1,001–3,000 from 679 to 340 ms against mGBA’s 428 ms. Boot throughput reached 106.4% of mGBA. [Measurements](performance-experiments-archive.md#compiling-the-full-irq-sample-mixing-iteration) |
| Yu-Gi-Oh! Dungeon Dice Monsters | A recognized Thumb RAM poll returned to the scheduler at every LCD edge. Batching through quiet scanlines took Zaza from 17,679 to 29,153 FPS against mGBA’s 25,868. Excluding startup, frames 2–3,000 reached 95.4% of mGBA. [Measurements](performance-experiments-archive.md#batching-work-ram-polls-in-yu-gi-oh-dungeon-dice-monsters) |
| Cartoon Network Speedway | The ROM compiled no ARM memory loop in the diagnostic run. Following its RAM record updates exposed a separate target. Speedway reached 109.2% of mGBA in the later Yu-Gi-Oh! control runs. [Investigation](performance-experiments-archive.md#following-ram-record-updates-in-cartoon-network-speedway) |
| The Ant Bully | Translating complete ARM memory loops raised frames 2–3,000 from 3,237 to 3,612 FPS against mGBA’s 4,044. Frames 10–40 stayed flat. [Measurements](performance-experiments-archive.md#translating-arm-memory-loops-in-iwram) |

Record future findings here with the workload, frame range, baseline and outcome. Keep detailed timing tables, correctness checks and rejected variants in the archive.
