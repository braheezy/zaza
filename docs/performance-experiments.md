# Performance experiments

Use this log when choosing a hotspot to revisit. Record the workload, what changed, and what evidence would justify another pass. A faster instruction probe alone tells us little about a whole replay.

| Experiment | Workload and outcome | Reason to revisit |
| --- | --- | --- |
| Specialize the Thumb to ARM switch at `BX PC` | On the parent of `9071671`, a four-million-transition probe saved about 4.8 ns per transition. The shortcut gave no whole-game improvement. | A replay spends a substantial share of host CPU time switching instruction sets. |
| Fuse the two instructions in an ARM linker veneer | The isolated probe ran 17% faster. SM64 was flat and Zeleste room (1, 4) ran about 3% slower. We dropped the fusion. | A profile shows substantial time in these exact veneers across more than one workload. |
| Extend paired ARM refill reads to IWRAM | The cartridge-only version reduced SM64 host CPU time by 2.4% over 3,000 frames. Including IWRAM gave no clear additional benefit. The cartridge version shipped in `9071671`. | An IWRAM branch-heavy workload shows refill cost separately from instruction execution. |
| Cache decoded Thumb blocks or fuse common instruction pairs | An 11 KiB block cache, two-ALU pairs, and ROM-specific fused blocks failed to earn their cost in the Thumb runner experiments. | Measure the fraction of execution each proposal covers and the time available to save before building another cache. |
| Fast path for ordinary sequential ARM ROM fetches | On `9071671`, tried letting a continuing cartridge prefetch supply the word and its wait cost directly, as the Thumb fetcher does. Across six paired 3,000-frame ReleaseFast replays, median paired host CPU time increased 1.77% on SM64 and 0.50% on Zeleste (1, 4). All ten sampled frames per ROM matched. Dropped the change. | Count eligible fetches outside the existing ROM batch runner on a different workload before adding another branch to the shared fetch path. |
