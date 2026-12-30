# Desktop speedrunning

Status — manual timer, reset and retry, named timing profiles, local JSON autosplitters, game-time counters, run-mode assistance logging, Speedrun.com discovery, account connection, verified PBs and completed-run drafts included in the macOS and Linux desktop player. Build using `zig build desktop -Doptimize=ReleaseFast`. Zig fetches the pinned prebuilt LiveSplit core release for the desktop target.

### Try the timer

Open a cartridge and select **Speedrun → Show Timer…** on macOS or **Speedrun Timer…** in the Linux quick menu. The default profile loads the existing `Speedruns/<ROM hash>.lss` file in the application data directory. Use **Manage…** beside the Profile selector to create or rename a named profile. Each additional profile saves its split history and autosplitter under `Speedruns/<ROM hash>-<profile ID>.lss` and the corresponding `.autosplit.json` file. `Speedruns/<ROM hash>.profiles.json` remembers the profile list and last active profile. Reset an attempt before switching profiles. A second player cannot edit the same cartridge's profiles concurrently.

Choose **Import…** to select a local LiveSplit `.lss` file or paste a direct HTTPS file URL. Check **Route template** for splits from another runner when starting a fresh history. This clears imported attempt history, split times and comparisons while preserving the route's segment names. For your previous split files, import with the checkbox cleared to retain their history. Export a copy before replacing a profile with existing attempts. Downloads run in the background and are applied only while the original profile and attempt state are still current.

| Action | Default gameplay key |
| --- | --- |
| Start / Split | 1 |
| Reset | 0 |
| Undo | 2 |
| Skip | 3 |
| Pause / Resume timer | 4 |
| Show timer | 5 |
| Reset and retry | Unassigned |

Use the shortcuts while the game window has focus. Open the timer once before starting an attempt. In **Settings → Input → Configure Input…**, the Speedrun shortcuts section allows remapping each action for the keyboard or controller, for all games or the selected ROM. Controller actions start unassigned and trigger once per press. Existing gameplay bindings take precedence during layout migration. Choose **Retry** in the timer or assign **Reset and retry** to restart the cartridge, reset the attempt and keep the selected profile and enabled autosplitter. Existing battery saves and attempt history are preserved. The timer resets after a successful cartridge restart, and the first committed frame establishes a fresh autosplitter baseline.

The floating timer defaults to LiveSplit real-time timing, with an independent timer pause. Closing its window keeps the attempt and enabled autosplitter active. Reset saves the attempt and updates PB and segment history according to LiveSplit semantics. The timer supports one active profile per ROM at a time.

Select **Game time** in the timer while idle for a profile with an autosplitter that provides a game-time counter. Enable the autosplitter and let the game commit a frame before starting. Zaza updates LiveSplit's game time from the counter on committed frames, before evaluating automatic splits. Manual splits use the latest sampled value. Real time is also recorded, and a profile can choose which method to display and compare. If the counter is disabled during an attempt, the timer falls back to real time for the rest of that attempt. The profile retains its chosen timing method across resets, restarts and imported splits.

Enable **Run mode** before starting a competitive attempt. Automatic pause on focus loss is disabled while run mode is on. Zaza records state loads (including resumed game sessions), rewind, non-normal speed, turbo, cheats, run-ahead, frame advance and emulator pauses. The timer shows the recorded assists and the linked completed-run review and exported draft preserve the attempt's flags. Assists used since the cartridge started are included because they can affect the starting state. Reset and retry gives a fresh cartridge start. Category rules determine eligibility and emulator assists remain available for practice.

### Browse community records

Choose **Community…** in the timer. Search for the suggested cartridge title or enter a different title. Select a result after checking its name, release year and platforms. Choose a category, and a level for individual-level categories. The browser displays the published timing method, category and selected variable rules, and the leading verified runs. Use the variable selectors to filter the board. **View Website…** opens the selected leaderboard or game page in the browser, where guides and community resources are available.

The last successful community view, including game, category, level and variable IDs, is cached in `Speedruns/<ROM hash>.community.json`. It is available offline with the records' fetch timestamp. Search and refresh are explicit actions and make public API requests asynchronously. Community browsing also works during an active timer attempt, with the clock and timer controls visible. Choose **New Profile** after selecting a leaderboard to create a named linked profile, or **Link Current Profile** to associate it with your existing splits. The profile stores the game's stable IDs and selected variable values. **Browse Category** in Manage Profiles returns to the linked leaderboard, using cached results when available. Community timing methods are displayed with their rules so you can choose the appropriate local timing source.

### Connect a Speedrun.com account

In **Community…**, expand **Connect Speedrun.com** and choose **Get API Key…** to open the Speedrun.com API key settings. Sign in if needed, copy the key, paste it into Zaza and choose **Connect**. The API key settings are also available from your Speedrun.com user profile under `/users/<username>/settings/api`. The connected username appears in the account section. Zaza verifies saved credentials when opening the timer after a restart. If verification fails because the service is offline, **Retry Saved Key** tries again. **Disconnect** clears the session and removes the key from the operating system credential store.

### Review completed runs

Link the active timing profile to a Speedrun.com game, category, level and variable selection. The timer displays your **Speedrun.com PB** as a verified final time for that selection, alongside the local LiveSplit PB. Use **Refresh** to fetch updated records and **View** to open the verified run. The Speedrun.com PB uses the linked leaderboard timing method.

Finish a linked attempt, then choose **Review Completed Run…** below the timer summary. Zaza retains the latest completion for each linked profile, including its real time, measured game time if available, date, attempt number, ROM hash, timer pauses and run-mode assistance flags. The completion survives timer reset and reopening the player. Undoing the final split invalidates it. Review the category rules, platform, region, selected values and video evidence. A sampled game time is prefilled for review when the category allows it. Enter loadless time or a separately measured game time explicitly. The review flags recorded assistance, a published emulator restriction and timer pauses. Eligibility and evidence still depend on the category rules.

**Export Draft…** saves a JSON document with the captured attempt, connected runner, Zaza revision and the prepared Speedrun.com `run` request. Use **View Category…** to visit the leaderboard. Exporting the draft is a local action. Publishing any PB or run is entirely optional and will require a separate explicit submission action. Local timing, history, imported movies and replay viewing never submit a run. Direct submission and moderation status tracking are subsequent work.

### Try the autosplitter

Run `zig build speedrun-fixture` to install three demo files under `zig-out/roms/`.

1. Open `autosplitter-demo.gba`, and open the speedrun timer.
2. Import `autosplitter-demo.lss` to create the two-split route.
3. Expand **Autosplitter**, choose `autosplitter-demo.json`, and select **Enable**. The ROM status should say Compatible ROM.
4. Return to gameplay. Press GBA A to start, B to split at Checkpoint, and Select to finish. Press the timer reset shortcut to repeat the attempt. Manual shortcuts continue to work.

The test cartridge writes the pressed button bits to EWRAM. The autosplitter reads that byte after each committed frame. To test a mismatch, edit the copy of the JSON file and change `game_code` to a different four-character code, then choose the file again. Enable remains available. Removing the `rom` object gives an unknown compatibility status.

The timer retains a local copy of the selected file next to the active profile's `.lss` history. Enable it explicitly when opening a timer session or switching profiles. Editing or importing splits disables automatic timing until it is enabled again. A version 1 splitter must have the same number of ordered split rules as the timer route. Version 2 splitters reuse a split event for the active segment.

### Zaza autosplitter format (version 1)

See [the demo file](../src/desktop/speedrun/fixture.json) for a complete example. The JSON object contains `version`, `name`, an optional `rom` object, an optional `start` rule, and an ordered array of `splits` rules. The ROM object can contain a 64-digit `blake3` hash, a four-character `game_code`, and a numeric `revision`. Each condition takes an `address` string (hexadecimal or decimal), `type` (`u8`, `u16`, or `u32` in little-endian order), `equals`, and an optional numeric `mask`. The supported guest address ranges are `0x02000000`–`0x0203ffff` (EWRAM) and `0x03000000`–`0x03007fff` (IWRAM).

The first committed frame establishes the baseline. A false-to-true condition starts an idle timer or advances the currently active split. All conditions are sampled each frame, including during a timer pause. State loads, rewinds and cartridge restarts establish a fresh baseline. The format is limited to 128 split conditions and 128 KiB per file. LiveSplit ASL and WebAssembly scripts require further integration.

### Zaza autosplitter format (version 2)

Version 2 files use an `events` object with required `split` and optional `start` and `reset` conditions. Each event contains `any`, an array of alternative groups. Each group is an array of memory predicates that must all match. The optional `edge: true` makes the event fire only on a false-to-true transition. Otherwise the condition is evaluated on every committed frame, allowing consecutive changed-value events. A predicate uses the same `address`, `type`, and optional `mask` as version 1, with one or more comparisons (`equals`, `not_equals`, `greater_than`, `previous_greater_than`, `changed: true`). Previous-value checks use the preceding committed frame. Version 2 supports up to 128 predicates across all events. Reset takes priority over split, and split applies to the active segment until the timer finishes.

### Game-time counters

Either autosplitter version can include an optional `game_time` object. A version 2 file can omit events entirely to provide game time with manual start and split controls. For example, a game with a 32-bit counter of elapsed hundredths of a second in EWRAM could use:

```json
{
  "version": 2,
  "name": "Game time counter",
  "game_time": {
    "address": "0x02001234",
    "type": "u32",
    "ticks_per_second": 100
  }
}
```

The address and type use the same read-only work RAM ranges and optional mask as split predicates. The masked unsigned counter divided by `ticks_per_second` gives the game's elapsed time in seconds. Choose an address that represents the category's complete elapsed game time. A game-specific counter that wraps, resets between levels or encodes hours and minutes separately needs a more capable splitter. Emulated duration and host time are separate timing sources.

Make Zaza a complete real-time speedrunning environment. A runner should be able to select a game and category in the library, open a timer, complete an attempt, review the result and prepare a leaderboard submission. The timer should also be useful for offline practice and games without an autosplitter or leaderboard.

## Runner experience

- Add a **Speedrun…** action to the game details and a Speedrun menu in the player. Remember the selected category and splits for each game. The same game can have several routes and timing methods.
- Provide a compact, resizable, non-modal timer window with elapsed time, current and upcoming splits, completed times, deltas against PB, best segments, and sum of best. Start with a floating companion window that can also be captured by OBS. A player-side dock and a local browser-source overlay can follow.
- Allow runners to create, rename, reorder and remove splits. Provide remappable Start/Split, Undo Split, Skip Split, Reset and Pause/Resume actions, including controller bindings that work without leaving gameplay. Closing the timer view keeps the attempt available.
- The remappable reset-and-retry shortcut restarts the cartridge and records the previous attempt. Game resets and timer resets remain individually controllable because some routes require in-game resets.
- After an attempt, review the splits, compare with previous attempts, and save a new PB when applicable. Include abandoned attempts in history and preserve best segment times according to the timer's normal semantics.

## Timer and storage

Use [livesplit-core](https://github.com/LiveSplit/livesplit-core) as the timer engine. The prototype statically links the official [0.13.0 release](https://github.com/LiveSplit/livesplit-core/releases/tag/v0.13.0) with its supplied C header. The Rust library supports timer state, comparisons, run editing and file parsing, with MIT or Apache-2.0 licensing. Reusing it gives compatibility with established timer behavior and avoids implementing the timing and split-history algorithms from scratch. Its [timer API](https://docs.rs/livesplit-core/latest/livesplit_core/timing/struct.Timer.html) includes skip, undo, reset, pause, comparison selection and game-time control.

The desktop build translates the supplied header with Zig and links the matching platform archive. The macOS ARM64 player build and timer integration tests pass. The Linux ARM64 player cross-build and both Linux timer test cross-links pass. Linux runtime verification is pending. Review package size, system linkage and notices under REQ-007 through REQ-013 in [requirements](./REQUIREMENTS.md). Building and running the application requires no Rust tooling.

Keep timer state and command handling in a shared desktop module. The existing [game session](../src/desktop/game_session.zig) is used by both desktop hosts and already provides per-frame and assist-control integration points. AppKit and GTK/WebKit can share a small timer view that receives snapshots of native timer state. The timer should remain accurate while its window is hidden, the emulation thread stalls, or the UI is busy. Bind attempts to an individual player window when multiple games are open.

Track three distinct timing sources.

| Source | Meaning |
| --- | --- |
| Real time (RTA) | Monotonic host elapsed time between start and finish. Emulator pauses, focus changes and rendering stalls do not automatically stop the clock. Explicit timer pauses are recorded. |
| Game time / loadless time | Values or pause/resume events supplied by a game-specific autosplitter, when the category uses this timing. |
| Emulated duration | Count committed guest frames or cycles using GBA timing. Useful for practice, replay and diagnostics. Only use it as the submitted time when the category specifies equivalent timing. |

The GBA runs at 16,777,216 cycles per second and 280,896 cycles per full frame (approximately 59.7275 FPS). Use the existing [timing constants](../src/core/timing.zig) and integer timestamps. Start and split events should capture time at the event, independent of the rate at which the view updates.

Use LiveSplit `.lss` files as a portable split and history format. Import and export files with segment names, splits, PB, best segments, comparisons, timing methods and available history. Imported files can also create a route template with another runner's times as a comparison. Keep local profile metadata for Zaza settings, ROM identity, category IDs, and selected autosplitter version. Store the latest file atomically with the rest of the player's local data. Two windows must not silently overwrite the same run history.

## Premade routes and autosplitters

There are two independent resources to discover. A split file defines a route and its timing history. An autosplitter defines when specific events occur during play.

For premade routes, start with local `.lss` files, drag and drop, and direct file URLs. Link to the game's community resources and offer curated, attributed templates for popular GBA categories. Index those templates by game, category, subcategory variables and region or supported ROM revision. Use the existing library catalog for title suggestions and explicitly confirm ambiguous matches, especially hacks and translations.

The public [speedrun.com run API](https://github.com/speedruncomorg/api/blob/master/version1/runs.md) supplies final times and may contain legacy Splits.io references. [Splits.io has shut down](https://github.com/glacials/splits-io), so automatic downloads of split files from every leaderboard entry are no longer a practical dependency. A direct file URL, community resource or curated template can still provide split-by-split data. Consider [TheRun.gg](https://github.com/therungg/LiveSplit.TheRun) as a separate later integration for statistics and sync.

### Automatic timing

The [LiveSplit autosplitter catalog](https://github.com/LiveSplit/LiveSplit.AutoSplitters) offers ASL scripts, WebAssembly modules and .NET components. Its [current registry](https://github.com/LiveSplit/LiveSplit.AutoSplitters/blob/master/LiveSplit.AutoSplitters.xml) includes Pokémon Emerald and Ruby/Sapphire ASL scripts with mGBA/GSE support. Existing scripts often obtain addresses through emulator-specific process-memory helpers. Each needs a compatibility assessment for Zaza on macOS and Linux.

- The [local autosplitter implementation](../src/desktop/speedrun/autosplitter.zig) observes work RAM at guest addresses. Expand to additional regions as supported games require. Both hosts sample completed, committed frames from `Session.runFrame`, excluding run-ahead previews, rewind reconstruction and replay playback. Keep future reset and load/IGT events timestamped and ordered with start and split events.
- The JSON formats support typed memory watches, rising-edge equality conditions, ordered split milestones, compound conditions, repeatable split events and optional start/reset rules. The homebrew fixture and synthetic event tests exercise the full workflow. Expand settings and game-time rules as real routes require.
- Investigate the [LiveSplit Auto Splitting Runtime](https://github.com/LiveSplit/livesplit-core) and its [GBA helper](https://github.com/LiveSplit/asr/tree/master/src/emulator/gba). The helper already supports several other GBA emulators. A Zaza adapter or guest-memory host interface could make rebuilt WebAssembly scripts portable. Existing binaries will need to be tested individually. The bundled macOS 0.13.0 release exposes the auto-splitting C API with a disabled runtime, so WebAssembly execution requires a runtime with that feature enabled as well as a guest-memory integration.
- Defer an ASL/.NET interpreter. ASL can execute C# and invoke emulator-specific helpers. The compatibility cost is substantial for a native cross-platform GBA emulator. Provide a migration guide for script authors and support upstream sandboxed scripts where practical.

In the timer window, let the player select a local autosplitter file, review its compatibility with the running cartridge, and enable or disable it. Remember the selected file with the route profile. Compare declared ROM fingerprints, game codes and revisions with the loaded cartridge when available. Show a compatibility warning for known mismatches and an unknown compatibility status when identifying metadata is unavailable. Allow the player to enable the splitter in either case, including with hacks, translations and other ROM revisions. Validate the file format and runtime capabilities independently of the ROM match.

For automatic discovery, keep a small manifest of compatible autosplitters and template links, with source, author, version, ROM fingerprints, supported category, capabilities and content hash. The upstream catalog can help discover candidates. Apply the same advisory compatibility check when the player selects a discovered splitter. Resolve the display title independently of the exact ROM image used in execution.

An autosplitter may observe the active cartridge and issue timer actions. Limit it to these capabilities, with no arbitrary host memory, file access, network access, game writes or input injection. Bound execution time and memory for scripts. On a script failure, retain the active attempt and allow manual splits. Provide a developer view for watched values and event logs, and test splitter behavior against recorded inputs.

## Speedrun.com

The [documented v1 API](https://github.com/speedruncomorg/api) supports the following workflow.

- Browse games, categories, levels, variables, leaderboard times, individual runs and the user's verified PBs without requiring an account. Save stable IDs and the user's selected ruleset in the route profile. Treat remote times as final-time comparisons unless actual split data is separately available.
- Display the current category rules and selected timing method alongside records and links to guides and resources. The [game ruleset](https://github.com/speedruncomorg/api/blob/master/version1/games.md) describes timing and general emulator eligibility. Detailed [category rules](https://github.com/speedruncomorg/api/blob/master/version1/categories.md) can specify approved emulators or versions.
- The timer’s Community view includes **Connect Speedrun.com**. The [authentication flow](https://github.com/speedruncomorg/api/blob/master/authentication.md) uses a user-provided API key in the `X-API-Key` header. Zaza opens the service's [API key settings](https://www.speedrun.com/settings/api) in the browser, accepts the pasted key, and validates it with [`GET /profile`](https://github.com/speedruncomorg/api/blob/master/version1/profile.md). The [credential store](../src/desktop/achievement_keychain.zig) uses macOS Keychain or Linux Secret Service, with a distinct service identity from RetroAchievements. Disconnect removes the stored key, revoked keys require reconnecting, and session-only authentication is available if the vault is unavailable. Account state persists across ROM changes.
- Completed linked attempts can be reviewed and exported as local drafts with category, level if applicable, variable values, region, platform, date, accepted time sources, player identity, emulator declaration, video URL and notes. The next step is to let the user review and submit via authenticated [`POST /runs`](https://github.com/speedruncomorg/api/blob/master/version1/runs.md#post-runs) or visit the website. Save the returned run URL and show its verification status. On an ambiguous response, check for an existing submission before offering another attempt.

Perform requests asynchronously, cache public metadata and respect API rate limits. Timer operation, split editing and history must work offline. Validate network integration with recorded responses before enabling submissions.

## Practice, evidence and leaderboard eligibility

Practice is a first-class workflow. Allow normal emulator tools and let runners select individual segments to rehearse from named save states. Keep a practice comparison and records that are distinct from complete attempts. A future practice mode could attach timer checkpoints to named game states and reset to a segment start with one shortcut.

Run mode currently logs the categories of assistance shown in the timer and linked completed-run draft, and turns off pause-on-focus-loss. Route-specific assist restrictions and per-event evidence are further work. Preserve ordinary cartridge saves and resets where permitted. The existing RetroAchievements assist gate offers a useful integration point, although speedrun eligibility depends on individual category rules.

Record the Zaza build, effective ROM and BIOS hashes, relevant emulator settings, starting conditions, split source and timing method, and any assist events. Preserve manual and automatic timer actions. Allow export of the attempt with a split file, event log and Zaza input recording. Use [recording and replay](./input.md) for reproducibility. Existing [video capture](../src/desktop/desktop_movie.zig) is paced by emulated frames. A real-time evidence recording or OBS window capture must account for stalls and pauses, with the timer visible where required by the community.

Eligibility is the largest nontechnical dependency. Even if a game's metadata allows emulators, it may require a particular emulator. Pokémon Emerald, for example, has a [history of restricting emulator versions](https://www.speedrun.com/pkmnemerald/forums/g3pc6). Confirm current rules with a community before presenting Zaza as eligible. Display known restrictions when preparing an attempt and distinguish local PBs from leaderboard-verified runs. Zaza's accuracy results and reproducible replays can support discussions with moderators.

## Implementation order

| Milestone | Completion criteria |
| --- | --- |
| 1. Manual timer | Validate the LiveSplit library integration. Open the compact timer on macOS and Linux, create/import and export `.lss` splits, operate the timer from gameplay, compare with PB, reset and retain history. Timing is independent of UI refresh and emulator focus. |
| 2. One complete autosplitter | Introduce local file selection, advisory ROM matching, read-only frame observation and the catalog/profile model. Implement a homebrew fixture and one popular GBA route, with start, ordered splits, finish and manual fallback. Test overrides for mismatched and unknown ROMs, run-ahead and reset behavior. |
| 3. Community discovery | Match library games to speedrun.com IDs, browse categories and variables, show rules and records, and offer compatible templates and autosplitters. Keep network activity off the frame path. |
| 4. Run records and submission | Integrate run-mode controls and attempt evidence, connect a speedrun.com account and prepare and submit runs with an explicit review. Cover revoked credentials, rate limits, ambiguous submission failures and moderation status. |
| 5. Expanded compatibility and practice | Investigate the ASR guest-memory adapter, expand supported categories and add segment practice, OBS browser source, optional external timer protocol and further community integrations. |

For milestone 1, compare a representative `.lss` round trip against LiveSplit's semantics. Exercise timer lifecycle and history with a controlled clock and verify start/split/reset bindings and timer window behavior in both desktop hosts. For later milestones, use deterministic input replays to assert matching autosplit events and guest state, and check that frame pacing is unaffected. The project should continue to ship without requiring a network connection for gameplay or timing.
