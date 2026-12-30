# Playing and replaying input

## RetroAchievements

With a game open, choose **Emulation → RetroAchievements…** on macOS or
**F1 → RetroAchievements…** on Linux. Sign in with your RetroAchievements
username and password. A resizable window opens and updates during play.
Click the player to keep playing with the list visible. Search titles and
descriptions, or choose **Locked** or **Earned** to narrow the list. Close
the window to hide it and reopen it from the same menu.

After a successful sign-in, Zaza stores your username and the login token
issued by RetroAchievements in macOS Keychain or Linux Secret Service.
Zaza never saves your password. Opening another game automatically signs
you in and starts tracking, even with the achievement window closed.
**Sign out** stops tracking in this player and removes the saved login.
If the token expires, open RetroAchievements again to sign in.

Linux needs `libsecret-1.so.0` and a running Secret Service provider for
automatic sign-in. If the credential store is unavailable, you can still
sign in for the current game. Zaza keeps credentials out of settings,
backups and recordings.

The **In-game overlay** briefly shows newly active challenges, measured progress and
unlocks in the upper-left corner, below any speed or save-state notices. Challenge
notifications expire after four seconds, even when the challenge remains active.
Turn it off in the achievement window to hide notices
without stopping tracking. The overlay stays out of video recordings.

Sign-in is optional. While signed in, Zaza sends credentials
over HTTPS, identifies the loaded ROM by its MD5 hash and sends activity and
unlocks through rcheevos. Patches change the hash. If the game is unrecognized,
check that the ROM revision matches a supported version.

If the connection drops after tracking starts, rcheevos keeps evaluating
achievements and retries pending unlocks. Zaza stores unconfirmed Softcore
awards in a separate keychain entry for each account. Signing out leaves
these awards pending. The next successful login to that account retries
them with the original game hash and unlock time, even in another game.
If the keychain is unavailable, keep the game open until the unlocks sync.

Starting a game offline allows browsing a cached list. Tracking begins when
Zaza reconnects and loads the achievement set. Earlier gameplay is not
evaluated retroactively.

Zaza currently supports Softcore only. Hardcore and leaderboard submissions
are disabled pending [RetroAchievements verification](https://docs.retroachievements.org/general/hardcore-compliance-requirements).
Previously saved Hardcore settings have no effect.

Choose **Leaderboards** in the RetroAchievements window to search available
boards. **Top 10** and **Near me** fetch rankings on demand and highlight
your row.

In Softcore, rewind checkpoints and the last 32 distinct saved states retain achievement
counters in memory during the login. Loading another state resets those
counters. Earned achievements stay on the account. Run-ahead previews, replay
viewers and headless sessions do not submit unlocks.

## Threaded video

Open **Settings → Display → Threaded video**, choose **On** or **Off** and
select **Save Changes**. The player applies the change between frames.
Set it for all games or just the current game. Choose **Use default** to
remove a game override. The initial default is **Off**.

Pass `--threaded-video` before the ROM path to force it on for that player
process, even if the saved setting is off. The CLI uses only the launch flag,
which goes before the command.

```sh
zig build run -Doptimize=ReleaseFast -- --threaded-video game.gba
zig-out/bin/zaza-cli --threaded-video replay game.gba 3000 frame.png
```

The worker draws software scanlines while the emulated CPU runs. GPU
presentation and the playback speed limit stay unchanged. The benefit
depends on the scene. Use [bench-video](profiling.md#threaded-video) to
compare the two modes on the same frames.

## Linux player

Run `zig build run -Doptimize=ReleaseFast` to start Zaza. The first time the library opens, choose a local folder. Zaza scans it for cartridges, patches and supported archives. Press / to search and Enter to play. Use Settings to edit graphics presets, scaling, VSync, one-frame run-ahead, keyboard and controller bindings, audio and playtime tracking. During play, press F1 and choose Settings to change defaults or override them for this game. The quick menu also lets you pause automatically when the window loses focus. The launcher also offers Settings through `zaza --settings`. Linux stores preferences in `$XDG_CONFIG_HOME/zaza/zaza.ini` or `~/.config/zaza/zaza.ini`.

To change settings before you launch a game, select it in the library and choose Actions → Game details… → Game Settings. Choose the game or the defaults at the top of the window. During play, expand Preview paused frame at 2× to see how the display settings affect the current frame. Press Ctrl+Enter to save. If you press Escape with unsaved changes, choose Keep editing or Discard changes.

Game details also lets you choose a BIOS, show or skip BIOS startup, change cartridge sensors and rumble, and select the save hardware for each playable version. These changes take effect the next time you open the game. Zaza rejects a save type that conflicts with the size of an existing battery save.

Drop one local `.gba` file or replay `.zip` onto the library or player window. A ROM opens in the current player. A replay opens in a separate window. If you drop a ROM onto a replay viewer, Zaza starts another player and keeps the replay open. Zaza ignores drops with multiple files.

Press Ctrl+O in the library or during play to choose a local `.gba` file. You can also choose Open ROM in the library or the F1 menu. The picker leaves your library folder unchanged. If you cancel or Zaza cannot load the cartridge, the current game stays open. When you switch games, Zaza saves a checkpoint for the previous game and starts the new game from its battery save.

During play, choose F1 → Apply ROM Patch and select an `.ips`, `.ups`, `.bps` or `.xdelta` file for your ROM revision. The game restarts with the patch applied. Each new patch builds on the current image. The window title shows the first patch and the number of additional patches. Zaza leaves the original ROM unchanged. Open it again to play without patches.

Automatic battery saves and state slots follow the patched image. Patch combinations with the same first patch share a library checkpoint. Keep the original ROM and all patches in place so Zaza can restore the session.

Press Ctrl+N or choose F1 → New Player Window to open the library in a separate process. Choose another game there. To switch players, choose Player Windows in the library or press F1 and choose Player Windows in a game. During replay or local link play, F1 opens the list directly. Each player has independent playback and recording controls. Only one player can use a given battery save at a time. For a second copy of the same game, run `zaza --new-window --save second.sav game.gba`.

With the matching game open, press Ctrl+I or choose F1 → Import mGBA State. Select a raw or PNG-wrapped mGBA 0.10.x GBA state. Zaza validates the state before it stops input recording and replaces the current game state. If the file includes a battery save, that save replaces the current one. Otherwise, Zaza keeps the current save.

To skip the library, run `zig build run -Doptimize=ReleaseFast -- path/to/game.gba`. Mach tries Wayland first. To select X11, set `MACH_FORCE_BACKEND=x11`. Both use Vulkan.

Use the arrow keys for the D-pad, X and Z for A and B, A and S for L and R, Enter for Start, and left Shift for Select. The player also reads the first accessible Linux joystick with a gamepad south button among `/dev/input/js0` through `js15`. Use the left stick or D-pad to move. The south and east buttons map to A and B. Tap the west button to open the library or hold it for the quick menu. Hold the left trigger to fast-forward. Hold the right trigger for half a second to save. Click the left stick to load. Hold both triggers and press Left or Right to browse rewind checkpoints. Release the triggers to resume.

In Settings → Library, use App appearance to preview the system, light, dark, or custom themes. Select Save Changes to apply the theme to the library and dialogs.

Press F1 and choose Cartridge Accessories to connect a Battle Chip Gate, Progress Chip Gate, or Beast Link Gate. Search by chip name or exact ID. Select a chip and choose Insert, or press Enter in the search field to insert the selected result. Choose Connect Empty to connect a gate without a chip. Eject removes the chip and keeps the gate connected. Disconnect removes the gate. To change sunlight or motion controls without changing the gate, choose Apply sensor changes only.

In Boktai, drag the Sunlight slider beside the game to change the light without pausing. The game reads the new level on its next measurement. Zaza saves the level for this ROM when you release the mouse. Choose Reset to 50% to restore the default. Press Ctrl+T or use the F1 menu to hide or show the panel.

Games with a tilt sensor or gyroscope open a pad beside the game. Drag its title bar to move it over the game. Choose Dock to put it back. Press Ctrl+T or use the F1 menu to hide or show the pad. Hiding the pad releases held input.

On the Tilt Pad, drag toward the edge you want to lower. On the Gyroscope pad, drag left or right to set the turn rate. Select Hold tilt or Hold rate to keep the value after you release the mouse. Center or Stop clears it. The sliders in Cartridge Accessories set the resting tilt.

The right stick overrides the pad. For gyroscope games, you can also hold [ or ] to turn. Recordings include sensor changes.

If the active controller exposes motion sensors, open F1 → Cartridge Accessories in a compatible game. For tilt games, select Controller motion and hold the controller in its resting position as you select Apply. Use Recenter to change that position. For gyroscope games, Zaza uses the controller gyroscope by default. Clear Use controller gyroscope to use the right stick instead.

Choose F1 → Test Rumble to play a quarter-second pulse. Linux needs write access to the controller’s force feedback device for rumble. Motion input needs a readable sensor device that reports axis resolution. If those devices are unavailable, Zaza keeps the keyboard and joystick controls active.

To choose a movie filename and folder, press F1 and choose Start Video Recording. To record to the default folder, press Ctrl+V. Choose Stop Video Recording or press Ctrl+V again to finish. Both methods work during gameplay and replay playback. Zaza finishes the movie when you close the game. To export a copy, open Game details in the library and choose Export Copy beside the movie.

By default, Zaza writes uncompressed QuickTime movies to the `movies` folder under `$XDG_DATA_HOME/zaza` or `~/.local/share/zaza`. Allow about 420 MB per minute of game time. The movie contains the original 240×160 frames and 32,768 Hz stereo audio. It uses the selected audio channels even when playback is muted. Pauses add no time. Fast-forward records every frame at normal speed.

The player saves a checkpoint every 1.5 seconds of game time. The default rewind window is about 10 seconds. Set `rewindSeconds` under `[ports.qt]` in `zaza.ini` to a value from 0 to 60. Zero disables rewind. To change the hold keys, set `fastForward` and `rewind` under `[shortcutKey]`.

On macOS and Linux, choose **Settings → Audio → Audio buffer** for all games or a single game. Low (24 ms) starts sooner. Balanced (34 ms) is the default. Try High (55 ms) if audio skips. These times describe the amount of audio Zaza waits for at normal speed. Games supply whole batches and the output device adds delay. Changing the setting during play briefly clears and refills the queue.

The player mutes audio during rewind and at 4× speed. In Settings → Audio, choose a device for all games or follow the system default. If the selected device disconnects, Zaza uses the default device until the selected device returns. Pass `--mute` or `--volume 0..100` before the ROM path to change playback.

Linux playback adjusts the resampling rate by up to about 0.25%. The target queue depth after each callback follows **Settings → Audio → Audio buffer**. Link sessions with three or four players reserve an extra 17 ms. The emulator keeps its normal frame rate.

To measure playback, run `./zig-out/bin/zaza --audio-stats game.gba` and close the window normally. The player prints a summary each time an audio stream closes, including when you switch devices. The mean queue depth covers completed audio requests. An underrun starts when the queue runs out during playback. Missing output frames include the silence while the queue refills. The count excludes initial buffering and silence from the game. Dropped source frames are samples that did not fit in the queue. These numbers cover the emulator queue only. The audio server and hardware can add latency or lose samples separately.

| Key | Action |
| --- | --- |
| F1 | Open the quick menu |
| Ctrl+F or F2 | Cycle through 2×, 4×, and normal speed |
| F3 | Toggle the FPS counter |
| Ctrl+J or F4 | Toggle half speed |
| Ctrl+M | Toggle audio channel meters |
| [ / ] | Rotate left or right in games with a gyroscope |
| Grave accent | Start or stop an input recording |
| F11 | Save a diagnostic replay of recent gameplay |
| F12 / Shift+F12 | Save a native or processed PNG screenshot |
| Ctrl+Shift+1 through 3 | Save to a numbered slot |
| Ctrl+1 through 3 | Load a numbered slot |
| Hold Tab | Play at 4× until you release Tab |
| Hold Backspace | Rewind. Use Left and Right to select a checkpoint. Release Backspace to resume from it |
| Ctrl+P or Space | Pause or resume |
| Ctrl+] or F10 | Advance one frame while paused |
| Ctrl+S or F5 | Quick save |
| Ctrl+L or F8 | Quick load |
| F6 | Manage quick, numbered and named states |
| F7 | Edit cheats |
| Ctrl+Shift+L or F9 | Return to the library |
| Ctrl+, | Open settings |
| Ctrl+R | Restart the game |
| Ctrl+. | Stop the game |
| Ctrl+W | Close the player window |

Press Escape or close the game window to write battery memory. Zaza returns to the library if you started there. A direct launch exits instead. Press Escape in the library to quit. The player opens a fresh library window on return, so the search and selected row reset.

When you close a game, Zaza saves the current frame, pause state and speed. Start Zaza without a ROM to resume the last game you closed. Pass a ROM path to start that game normally, or use `zaza --new-window` to open the library.

Choose Sessions in the library or press F1 and choose Sessions during play. Open Recent lists the last ten standalone ROMs, newest first. Turn off Resume on Launch to start in the library. F1 → Power Off also skips automatic resume for that session. Choose Resume Last Session or run `zaza --resume-last` to restore it. Keep the ROM, archives, patches and custom BIOS at their original paths.

Zaza also saves a checkpoint and preview for each game, including games you launch from the command line. Choose Continue to restore the game, pause state and speed. Choose Play game for a fresh start. If the battery file changed since the checkpoint, Zaza refuses to restore it.

Press F6 to see which slots contain saves. Choose Save or Load beside a slot. Quick Save replaces the quick state immediately. For numbered slots, Zaza asks before it replaces or deletes a state. Choose New state to save a named state with a thumbnail.

Zaza keeps states, cheats and playtime under `$XDG_DATA_HOME/zaza` or `~/.local/share/zaza`. Saves use the ROM digest as the filename under `$XDG_DATA_HOME/zaza/saves`. The default directory is `~/.local/share/zaza/saves`. To use a specific file, pass `--save path/to/game.sav` before the ROM path.

For games with a real-time clock, Zaza uses the system clock and saves the cartridge clock settings beside the battery file or in the state directory. Pass `--rtc-start` with a Unix timestamp for a fixed starting time.

To choose a filename and folder, press F1 and choose Save Screenshot, Save Processed Screenshot or Save Diagnostic Report. For automatic filenames, use F12, Shift+F12 or F11, respectively. These shortcuts save PNG images in `screenshots/` and diagnostic ZIP files in `reports/` under the data directory.

Zaza stores input recordings in `recordings/` under the same directory. A recording includes a starting state and input transcript. When recording stops, Zaza writes a replay ZIP alongside the recording folder. Rewinding, loading a state or restarting ends the recording. If the emulator stops on a game error, you can save a diagnostic report or load a state.

Choose Open Replay in the library or F1 → Open Replay during play. Select a replay ZIP. You can also run `./zig-out/bin/zaza recording.zip`. Zaza searches the library for the exact ROM revision, including a matching base ROM and patch. If Zaza cannot find a match, choose Locate ROM and select the playable `.gba` with all patches applied. Choose Play Replay to watch in a separate window. If prompted, select the BIOS used for the recording.

To skip the picker, run `./zig-out/bin/zaza --replay recording.zip game.gba` with the exact playable ROM. The viewer checks the final frame digest and exits. It does not open your battery save. Space, F2, F4, F10, Tab and screenshot shortcuts work during playback. Press F1 to pause or resume the replay, mute or unmute audio, save screenshots, record video, switch players or close the replay. If you close the replay early, Zaza skips the final frame check.

## macOS player

On macOS, build the player and open a cartridge.

```sh
zig build desktop -Doptimize=ReleaseFast
./zig-out/bin/zaza
```

Choose **File → Open ROM…** or press **⌘O** to pick a `.gba` file. You can
also pass a ROM path at launch. Opening another ROM starts it in the same
window. Canceling the picker or selecting a file that fails to load keeps the
current cartridge running. **File → Open Recent** lists the last ten successfully
opened ROMs, newest first, across launches. Opening a ROM from the command
line also adds it to the list.

Choose **File → New Player Window** (**⌘N**) to start an empty player alongside
the current game. Open a ROM or the library in that window. The **Window** menu
lists the players from this copy of Zaza by game title and checks the current one.
Select a title to switch. Keyboard and controller input follow the focused player.
Each player runs in its own process, with independent pause, speed, and recording
controls. Close one with **⌘W**. Other players keep running.

Players share per-game save files and state slots. Only one player can open
a given battery save at a time. To run two copies of a cartridge with battery
saves, launch the second with its own path, for example
`zaza --new-window --save second.sav game.gba`. From a terminal,
`zaza --new-window` opens an empty player even when automatic resume is enabled.

Quit Zaza normally to save the current frame, pause status, and playback speed.
Reopen Zaza without a ROM to continue. To start with an empty window instead,
uncheck **File → Resume on Launch**. **File → Resume Last Session** also works
when another game is open. Opening a specific ROM always starts it normally.
With several players, the last game closed normally supplies the checkpoint.
The checkpoint lives at `~/Library/Application Support/Zaza/Last Session.zaza`.
Keep the original ROM, archives, patches, and any custom BIOS at their original
paths. If the cartridge's battery save has changed since quitting, Zaza leaves
that save intact. Open the ROM normally to play from it.

**File → Power Off** (⌘.) finishes recordings, flushes the cartridge save,
releases the cartridge and opens the game library. The last image loses color and fades
with horizontal streaks over roughly three seconds. Turn off **Settings → Display → LCD power-off fade** for
all games or a single game to skip it. The effect approximates charge decay
and different residual voltages along LCD rows. Timing and tint are estimates.
Closing a window or quitting skips the fade. Dismiss the library to keep
an empty player. **File → Resume Last Session** can still restore the stopped
game. Launching Zaza will skip a deliberately stopped session, even with
**Resume on Launch** enabled. **Emulation → Restart Game** (⌘R) boots the
same cartridge and patches again with the current battery save.

Stopping, switching or closing a game saves a checkpoint and preview under
`~/Library/Application Support/Zaza/Sessions/`. The library shows **Continue**
with the last frame beside **Play game**. Continue restores the saved frame,
speed and pause state. Play game boots normally. A moved ROM can continue
from its new location. A patched game needs the original base and patch paths.
Patch combinations sharing the same primary patch share one library checkpoint.
If the battery save changed, choose **Play game** to use the newer save.

Enable **Emulation → Pause When Unfocused** to suspend gameplay while another
window has focus. This preference defaults to off. Returning to the player
preserves a manual pause. **View → Always on Top** floats just this player
until you turn it off or close the window. **View → Show FPS** toggles the
frame-rate display.

With a ROM running, choose **File → Apply ROM Patch…** and select a classic
`.ips`, `.ups`, `.bps`, or `.xdelta` file for that ROM revision. The game restarts and the window title shows
the patch name. Zaza applies each patch to the current in-memory cartridge.
Reopen the original ROM to play the unpatched game. Automatic battery saves and
save states follow the resulting cartridge image.

Choose **Emulation → Pause** or press **⌘P** to freeze the game. Choose
**Resume** or press **⌘P** again to continue from the same frame. Opening a
new cartridge starts it running. **Space** also toggles pause unless you assigned it to another control.

Press **⌘F** or choose **Emulation → Cycle Fast Forward** to cycle through
**2× → 4× → 1×**. The selected speed appears briefly in the upper-left corner.
At 2×, audio plays at double speed and pitch. At 4×, playback is silent.
Hold **Tab** for temporary 4× speed and release it to resume the selected
speed. Recordings keep every emulated frame. Remap the hold key with
`fastForward` in `[shortcutKey]`.

Toggle **Emulation → Half Speed** with **⌘J** to run at ½× with lower-pitched
audio. Press ⌘J again for normal speed. Holding Tab temporarily overrides half
speed. Releasing Tab restores it. Selecting Fast Forward replaces Half Speed.

While paused, choose **Emulation → Advance One Frame** or press **⌘]**.
Each command advances one frame, samples the game controls, and leaves the
game paused on the resulting frame.

Choose **Capture → Save Screenshot…** to capture the current game frame as a
240×160 PNG. Zaza captures the frame before opening the save dialog. The image
contains the game pixels without the FPS overlay or window scaling.

Choose **Capture → Save Processed Screenshot…** to export the game at its current
viewport size in backing pixels, including the active internal resolution, display profile, filtering, sharpness,
and LCD pixel grid. Letterboxing and player overlays are
excluded. Both screenshot commands capture the frame before the save dialog opens.

Choose **Capture → Record Video…** to save a QuickTime movie. **Capture → Stop Video Recording** finishes it. A coral dot and **VIDEO REC** appear in the player while capturing. **VIDEO SAVED** appears after the movie finishes writing. Switching games or quitting also finishes the current movie. It contains uncompressed 240×160 RGB frames and 32,768 Hz stereo PCM (about 420 MB per minute), with the selected channel mix at full recording volume. Window scaling, display effects, overlays, and playback volume apply only to the player. Pauses add no time, frame advance records one frame, and fast-forward records each emulated frame at its original speed.

For headless automation, build with `zig build cli` and run `zaza-cli`.

Live mode starts at 30% volume and follows the system output by default. Choose **Audio → Output Device…** or **Settings → Audio → Output device (all games)**, select your speakers or headphones, and choose **Save Changes** to switch during play. If the saved device disconnects, the player uses the system default and returns to the saved device when it reconnects. Choose **System default** to follow macOS output changes. Drag **Audio → Volume** to hear the change immediately. Closing the menu saves the level to the active game’s volume override if it has one, or to the global default. **Mute Audio** keeps its own setting. In **Zaza → Settings… → Audio**, adjust the volume, mute playback, or mute individual channels. Choose **Defaults for all games** or **This game** before editing. **Low-pass filter** softens high frequencies during playback. Choose **Light** for a subtle effect, **Strong** for a softer sound, or **Off** (the default) for unfiltered playback. Choose **Save Changes** to apply it. The filter leaves recordings and channel meters unchanged. Audio buffer, volume, filter, master mute, and the six-channel mix each inherit independently. For a game-specific slider or mix, choose **Customize for this game**. **Use default** removes that override. Put
`--volume 5` before the ROM path for a quiet sound test, or `--mute` to start
muted. Choose **Audio → Mute Audio** to toggle sound during play. Unmuting
restores the configured volume, or 30% when launched with `--mute` or `--volume 0`. Launch flags override the saved playback level for that run.

| GBA button | Keyboard |
| --- | --- |
| D-pad | Arrow keys |
| A, B | X, Z |
| L, R | A, S |
| Start, Select | Enter, left Shift |

In **Zaza → Settings… → Input**, choose **Defaults for all games** to edit the shared keyboard layout. For the loaded ROM, choose **This game → Customize for this game** to start with a copy of the default layout. **Use default layout** restores inheritance, including future changes to the default.

Choose **Settings → Input → Configure Input…** or **Help → Configure Input…** on macOS. Select **Keyboard** to see the current keys on a GBA diagram. Click a button, or use Tab and Return, then press its new key. If another button uses the key, choose **Swap keys** or press Escape. **Restore Defaults** puts the factory keys shown above back on the diagram. **Done** returns to Settings with the draft intact. Choose **Save Changes** to apply it, or **Cancel** to discard it. Switching devices preserves edits to both layouts until you choose Done or Cancel.

**Turbo A** and **Turbo B** start unassigned for both devices. Assign a spare key or controller button, then hold it for about ten presses per second at normal speed. Each press lasts three emulated frames with three frames between presses. Regular A and B still work for taps and holds. To remove a turbo binding, select it and press Delete in the keyboard editor or choose **Clear binding** in the controller editor.

The **Speedrun shortcuts** section assigns Start / Split, Reset timer, Undo split, Skip split, Pause / Resume timer, Show timer and Reset and retry on either device. The default keyboard assignments are 1, 0, 2, 3, 4 and 5, with Reset and retry unassigned. Controller assignments start unassigned. These shortcuts operate while the game window has focus, and each controller press triggers the timer action once. Reset and retry also restarts the current cartridge. See [Desktop speedrunning](./speedrunning.md#try-the-timer).

The window has a fixed 720 × 480 point content area (3× the GBA display).
Escape closes the player by default. Losing focus releases all keys.

### One-frame run-ahead

Choose **Settings → Input → Run-ahead → 1 frame**, then **Save Changes**. The default is **Off**. Choose **This game** in the settings scope to override the shared setting for one ROM.

At normal speed, Zaza shows the frame it predicts if you keep holding the current controls. This can show a game’s response one GBA frame earlier and costs an extra frame of emulation per displayed frame. Audio, saves, and recordings follow committed gameplay. Pausing, frame advance, rewind, other playback speeds, and replay use the committed picture.

### Game controllers on macOS

Connect a controller before or during play. Its buttons work alongside the
keyboard and are included in gameplay input recordings. The player reads
one controller. Unplugging it releases its buttons.

Choose **Zaza → Settings… → Input → Configure Input… → Controller** to see the
connected controller and test its bindings. Pressing a physical button
highlights its assigned action. To remap it, select the GBA action, release
the controls, then press the desired button or direction. Confirm a swap
if another action already uses that input. **Restore Defaults** restores
the layout in the table below.

Choose **Defaults for all games** or **This game** before editing. A game
inherits the default layout until you customize it. **Done** returns the
draft to Settings. **Save Changes** applies it, and **Cancel** discards it.
Choose **Use default layout** for the selected device to resume inheritance.
The carousel uses its default browse and confirm controls across games.

| Action | Apple extended gamepad | Generic USB gamepad (HID) |
| --- | --- | --- |
| Move | D-pad or left stick | D-pad, hat switch, or X/Y axes |
| GBA A, B | Bottom, right face buttons | Buttons 1, 2 |
| GBA L, R | Left, right shoulder | Buttons 5, 6 |
| Start | Menu / Start | Button 10 |
| Select | Options / Back or left face button | Button 9 or 3 |
| Open game library | Tap top face button | Tap button 4 |
| Quick menu | Hold top face button for half a second | Hold button 4 for half a second |
| Hold fast-forward (4×) | Left trigger (ZL on Switch Pro) | Button 7 |
| Quick save | Hold right trigger (ZR) for half a second | Hold button 8 for half a second |
| Quick load | Click the right stick | Button 12 |
| Turbo A, Turbo B | Unassigned | Unassigned |
| Cheat button | Unassigned | Unassigned |
| Browse rewind checkpoints | Hold both triggers | Hold buttons 7 and 8 |

Hold the Library binding during play or choose **Emulation → Quick Menu…**.
Gameplay waits while the menu is open. Use the D-pad or stick to select,
**A** to confirm and **B** to dismiss. You can save or load the quick slot,
toggle mute, open the library, restart or stop the game.

With both triggers held, the player zooms out to show the selected frame above
its checkpoint strip. Press or hold Left/Right on the D-pad or left stick to
browse. Release either trigger to resume from that checkpoint. Holding ZR alone
saves once and shows **QUICK SAVED** while you hold it. Adding ZL before the
save fires opens rewind and cancels the pending save. These shortcuts follow the
bindings in Controller Settings, including per-game overrides.

On your first visit, press the top face button (USB button 4) to open the
library folder browser at your home folder. Use **Up/Down** to highlight a
subfolder, **A** or **Right** to open it, and **Left** to go to its parent.
When the displayed path is your ROM folder, press **Start** to use it.
**B** cancels. From the shelf, press **Down** to change folders, including
when the current folder is empty or unavailable. **File → Game Library…**
and the **Change folder…** button use the standard macOS picker.

In the carousel, tap Left or Right to browse, A to continue (or launch), Start to boot normally, and B
to go back or close. Press **Up** to open the search keyboard. Move with the
D-pad or left stick, press **A** to enter a key, **Start** to apply the search,
or **B** to discard your edit. The keyboard includes Space, Delete, and Clear.
Search also works when choosing a patch’s base ROM.

On the shelf, **L** cycles All games, Favorites, and Recently played. **R**
cycles title order (A–Z), title order (Z–A), and last played. **Select**
toggles Favorite for the displayed game. If a search or filter yields no
games, Up reopens search and L still switches collections.

Press the **top face button** (generic USB button 4) on the shelf for **Game details…** or **Settings…**. In those views the D-pad moves focus, **A** activates a control, **B** goes back or cancels, and **Start** chooses Done or Save. On a dropdown, press **A**, pick a value with the D-pad, then confirm with **A**. Adjust a focused slider with **Left/Right**. In controller bindings, select an action, release the controls, then press the input to assign. If it is already in use, **A** accepts the swap or move and **B** cancels it. The keyboard editor accepts physical keyboard keys for new bindings.

Release the launch button before pressing it in the game. USB button numbers follow the device descriptor and can differ from
the labels printed on the pad.

## Keyboard navigation

Press **⌘⇧L** to open the game library. Use **Left/Right** to browse and **Return** to play the displayed game or select a patch’s base. Press **/** to focus search, type a title, and press **Return** to launch the displayed match. While editing a search, the arrow keys move the caret and **Escape** clears the query. **Escape** also dismisses an open picker, returns from base selection, or closes the shelf.

Use **Tab** and **Shift-Tab** to move between controls. Press **Space** on a focused button. In **Settings** (**⌘,**), the selected pane starts focused. Use the arrow keys to switch panes, then Tab to edit their controls. **⌘Return** saves changes. **Escape** goes back in the library and offers to discard pending edits. In standalone Settings it cancels immediately. In the input editor, Escape cancels a binding in progress before it dismisses the editor.

## Game library

For a profile created with the SQLite-backed library, quit all Zaza players and run
`python3 -B scripts/migrate_library.py` once before launching the new build.
It converts the local catalog update and game-file associations alongside the old files.
Use `--profile PATH` for a custom profile location. Saves and state files keep their paths.


Select a game to see its tracked playtime beneath the title, or choose **Sort by → Most played**. The total follows the ROM or primary patch fingerprint when files move. Zaza counts real time while the game is running in the focused desktop player, including fast-forward and half-speed. Pauses, rewind browsing, background windows, and replay viewing do not add time. Link play credits each distinct cartridge once.

Tracking starts with this version. Switch it off in **Settings → Library → Track playtime for all games** to stop adding time. Existing totals stay visible and travel with a portable backup.

Choose **File → Game Library…** and pick a folder. Zaza remembers the folder
across launches, scans its subfolders, and displays games alphabetically.
Search by title, filename, or subfolder. Browse with the arrow buttons,
neighboring boxes, or Left and Right. Press **Down** in search to focus the
matching titles without clearing the query. With the carousel controls focused,
**Home** and **End** jump to the first and last match. **Page Up** and
**Page Down** move by a visible page of titles. Drag the center box to turn it in place,
or use **Flip box**. Select the box or **View cartridge** to inspect the cart.
**Play game** launches the displayed entry.
Choose **Favorite** to mark or unmark the displayed game. Under **Show**,
choose **Favorites** or **Recently played** to narrow the carousel. Recently
played starts with the most recently opened game. **Sort by** also offers
both title orders. Search works within the selected collection.

Choose **Actions → Collections…** on a game to add it to any number of collections. Type a name such as `Done` and choose **Create and add**, or check an existing collection. Uncheck it to remove the game. Choose the collection under **Show** to browse it. **Edit collection…** beside the filter lets you rename or delete the selected collection. Deleting a collection keeps its games and saves. Membership follows the content fingerprint across renames, folders, and archive copies and is included in portable backups.

Choose **Settings…** in the library toolbar to edit defaults. Select a pane in the sidebar (across the top in a narrow window). **← Library** returns to the shelf, or **← Game Details** returns to the game that opened Settings. Back offers to discard unsaved edits or keep editing. **Actions → Game details…** opens the selected game in the same window. Choose **← Library** to return to the same search, sort order, selection, and scroll position. Settings and keyboard edits take effect when you save Settings. Cancel returns to the previous view and drops that editor’s draft.

Open **File information** in Game Details to see its library path, format,
fingerprint, and last-played time. **Game Settings…** opens that game's overrides
even while a different cartridge is running. **Show in Finder** reveals a battery
save, quick or named state, screenshot, movie, or input recording at its actual
location. For an input recording, keep the whole folder when copying or sharing it.

Zaza finds existing state files and input recordings by cartridge identity.
It remembers custom save paths when you open a game with them, and remembers
where it writes new PNG screenshots and QuickTime movies. For an older export
or one you moved, choose **Link existing screenshot…** or **Link existing movie…**
and select the file. Linking keeps the file in place. Patch details group files and
settings by the resulting ROM, including previously played versions of that patch.

Favorites and play history follow the contents of each ROM or patch across
renames, folder changes, and archive copies. Opening a game from the command
line, Finder, or the File menu also updates its library history. Applying a
patch records the patch as the played entry.
Opening the library or choosing **Rescan** checks for added, changed, and removed
files on one background thread. Games appear in batches and can be searched, favorited, or launched while scanning continues. Your selected game stays in view as the shelf grows. Patch launching becomes available once the scanner has checked the possible base games. Zaza caches fingerprints and ZIP/RAR/7z member lists in
`~/Library/Caches/Zaza/Library/` so unchanged ROMs can be identified without
reading their contents again. Opening a game early keeps completed fingerprint work for the next visit.
Use **Change folder…** to switch collections.

The scanner recognizes GBA headers and common headerless homebrew entry
branches. An exact ROM SHA-1 match supplies the catalog title, including region
and revision. The carousel requests available front, back, spine, and cartridge
images for the matched game and region from LaunchBox. Libretro supplies an
alternate front cover. Missing scans have labeled placeholders. Artwork loads
independently of launching. The LaunchBox media index uses the November 27, 2026 metadata
snapshot, matching catalog names to unique GBA titles and selecting regional
retail box and cart images. The bundled
hash/title index uses the 2026-11-14 No-Intro GBA catalog and the Libretro GBA hack catalog.
[Identification data](https://github.com/libretro/libretro-database/tree/master/metadat/no-intro) · [Box and cartridge scans](https://gamesdb.launchbox-app.com/) · [Alternate front covers](https://github.com/libretro-thumbnails/Nintendo_-_Game_Boy_Advance)

To use your own scans, create a sibling folder named after the full filename
plus `.art`. For example, `My Game.gba.art/right.png` replaces the right spine
of `My Game.gba`. Use `front`, `back`, `left`, `right`, `top`, `bottom`, `cart`, or `label` as the image name, with a lowercase `.png`, `.jpg`, or `.jpeg` extension.
Use `label.png` for a tightly cropped sticker on the 3D cartridge shell, or `cart.png` for a full front scan. A readable label takes priority. Drag the cartridge to rotate it or use **Flip cartridge** to inspect the back.

Orient side images vertically and flap images horizontally. Add any subset of
faces, then choose **Rescan**. Missing or unreadable images fall back to the
usual artwork or generated panels. A patch uses its own folder, such as
`Translation.ips.art/`, even if its base ROM shares the same stem.

Select a base game or a paired patch to see its related local releases. Select any title in that strip to inspect it. If a related title falls outside the current results, selecting it clears the search and shows all games.

For patch files named after a published hack, Zaza matches the filename against an offline GBA title index from the [August 2024 RHDN website backup](https://archive.org/details/romhackingbackup08102024). Matching ignores case, spaces and punctuation and accepts known version aliases. When the published hack title starts with its base game or series followed by a colon or spaced dash, the catalog also indexes the distinctive subtitle if it identifies one release. For example, both `Spooky Mission.7z` and `Spooky Mission 1.2.ips` match *Metroid: Spooky Mission*, a hack of *Metroid: Zero Mission*. For generic patch filenames inside archives, Zaza also checks the release filename. The player uses a compatible local catalog beside `zaza.ini` if its revision is at least as recent as the bundled copy. Maintainers update the release list in `src/library/gba_hack_catalog.json` and its filename aliases in `src/library/gba_hack_screens.tsv`, then run `python3 scripts/build_catalog.py` to regenerate the bundled database. Increment the content revision in `assets/catalog/cheats.json` for each release. Run `python3 scripts/build_catalog.py --install-local` to publish directly to the local client, then reopen the library. Open **Actions → Choose cover…** on a patch to preview its included images. Select a thumbnail to use it immediately. Zaza remembers the image name for that patch across rescans and launches. **Use automatic cover** restores the usual priority. In automatic mode, an explicit `front` override wins. Next, Zaza tries images included in the ZIP/RAR/7z or beside an extracted patch. Names such as `Box Art.png` and `Front Cover.jpg` take priority over title screens and screenshots. In loose folders containing multiple patches, image names must identify the patch. If local artwork is missing or unreadable, pausing on a matched hack loads its published title screen. Zaza can display a title screen packaged in the catalog while offline, including the one for *Final Fantasy Tactics Advance - Maeson*. If the catalog has no title image or the image fails to load, Zaza tries the first gameplay screenshot. Otherwise the box displays the patch title. The patch and its filename stay on your machine. For a patch with a generic filename, choose **Actions → Match RHDN entry…**, search the offline catalog by title, base game, or RHDN number, and choose **Use entry**. Zaza remembers the assignment by patch fingerprint across renames and moves. **Clear assignment** restores automatic filename matching.

Select a title in the library list to inspect its box or cartridge. The list becomes a title selector in narrow windows. Double-click a title in the list or press Enter to play or browse its patches. Command-F (Control-F) focuses library search. **Actions** contains flip, cartridge, game details, and patch-specific commands.

Leave ZIP, RAR, and 7-Zip releases in the library folder. An archive with multiple patches appears as one folder on the shelf. Choose **Browse patches** to see the files grouped by directory. Select a file and choose **Extract patch** to add it as a standalone library item. You can extract several before choosing **← Library**. The shelf selects the last patch you extracted and keeps your search, collection, and sort order. If that patch falls outside the active filters, it stays visible until you change the search or collection. Zaza keeps the archive and stores your selections beside it in a `.patches` directory. The list recognizes loose copies by content. Each patch keeps its own base pairing and favorites state. Zaza reads the selected member into memory. Identical archived and loose patches share their saved base and RHDN assignments. For xdelta, choose the base revision specified by the hack author. Zaza supports standard VCDIFF instruction tables and uncompressed sections, and verifies window checksums when supplied.

For a release with optional patches, select the main file and choose **Patch order…** in the archive browser. For extracted files, select the main patch on the shelf and choose **Actions → Patch order…**. Add the optional files you want, use **Move up** or **Move down** to match the author’s instructions, then choose **Play with patches**. The first file determines which base game Zaza pairs or asks for. For Maeson, choose one main format (BPS or IPS) before adding options. Zaza applies each file to the previous result in memory. Default saves follow the resulting ROM, and **Resume Last Session** reuses the same files in the same order. In the archive, the controller’s top face button opens Patch order. Use Up/Down for controls, Left/Right for list entries, A to activate and Start to play.


A UPS or BPS patch pairs with a base ROM by byte length and CRC32, including when the base is in another archive. Zaza checks the patch, base and final image checksums before starting the game. A patched `.gba`
launches directly. When an IPS or xdelta hack needs a base, the picker puts a ROM with the published SHA-1 first, even if you renamed it. If the release only identifies the game, Zaza suggests matching titles and shows their regions and revisions. For an unlisted hack it can also suggest a game named in the patch or archive filename. An unlisted same-stem patch and ROM in the same directory can still pair directly. In the picker, choose **Use this base** to confirm, or search for another file. After a successful launch, Zaza remembers both files by content. Rename either file or move them into a new library folder and rescan to restore the link. If the saved base revision is missing, choose a replacement. Older path-based pairings migrate when both files are scanned at their original paths.
Use **Change base game…** on a paired patch to change it. Launching applies the patch
in memory and uses the resulting cartridge's saves and states. IPS files do
not identify their required revision, so use the one named by the hack author.

## Rewind

Tap **Backspace** to step back to the previous checkpoint. Hold it to keep moving
backward. Checkpoints are spaced 90 emulated frames apart, about a second and a half
at normal speed. The window title shows the selected position in the history.

While holding Backspace, use **Left** or **Right**, or **click a thumbnail** to
choose a checkpoint. Either action stops automatic scrolling. The strip shows
up to five nearby frames, oldest on the left, with the selection outlined in
gold. The label above the selected thumbnail shows how many seconds of game time
you have stepped back. The newest point reads `0.00s`, where you started rewinding.
Release Backspace to play from the selected position. If you started paused,
the game stays paused. Choosing an earlier point discards its later history.
Rewinding also restores the cartridge’s battery memory and ends any active
input recording before moving the game.

Zaza keeps about 10 seconds of history by default. In `zaza.ini`, set
`rewindSeconds` in `[ports.qt]` to a value from 0 to 60 (0 disables rewind).
Set `rewind` in `[shortcutKey]` to remap Backspace. Loading a disk state or
opening a different ROM starts a fresh history.

## Save states

With the matching ROM open, choose **States → Import mGBA State…** and select the mGBA slot file (for example, `.ss1`). Zaza detects raw and PNG-wrapped mGBA 0.10.x GBA states automatically. After import, the usual Zaza save-state commands are available. An embedded battery save becomes the current cartridge save, just as with a native restore. When the state omits battery data, Zaza keeps the current save.

Import is experimental. CPU and memory, timer counters, display timing, armed DMA channels, and Direct Sound FIFOs are translated. Active PSG voices restart from their registers. A state paused inside BIOS code requires a matching BIOS. States involving cartridge RTC or other GPIO devices, active serial transfers, and some in-flight hardware events are currently rejected. Imported states resume with Zaza’s active cheats and input bindings.

Choose **States → Manage Save States…** with a game open. Gameplay waits while
the manager is open. **New state…** saves the current moment under a name you
choose. The newest states appear first, each with its capture time and a
thumbnail. You can load, rename, or delete a state from its row. Names may
repeat, and renaming keeps the original timestamp. Named states use the same
cartridge, BIOS, and save-hardware identity as the quick and numbered slots.

Press **⌘S** before a difficult section and **⌘L** to retry from that frame.
Quick Save replaces the quick slot immediately. A two-second pixel badge in the
upper-left corner confirms the action and identifies the slot. Loading while
paused shows the restored frame and keeps the game paused.

Open **States → Slot 1**, **Slot 2**, or **Slot 3** to keep longer-lived
checkpoints. Each slot shows **Empty** or **Saved** and has commands to save,
load, or delete. Replacing or deleting a numbered state asks for confirmation.

States survive quitting and reopening Zaza. Moving or renaming the ROM keeps
its slots. Zaza stores them under `~/Library/Application Support/Zaza/States/`
with a separate directory for each ROM, BIOS, and save-hardware configuration.
A state includes the cartridge’s emulated save memory. If you use `--save`,
restored changes to that memory are written on the usual cartridge-save flush.

### Disk format

Each state begins with the six ASCII bytes `ZAZAST`, a zero byte, and a version
byte. Next come two 32-byte BLAKE3 digests. The first identifies the BIOS
bytes, initial save-hardware kind byte, and ROM bytes concatenated in that order.
The second covers the remaining machine-state payload. Files are replaced atomically.

The payload follows the Zig machine fields in declaration order, including the
framebuffer. It omits the borrowed ROM, BIOS, and audio-capture pointers.
Arrays use element order. Integers and enum tags use little endian, rounded up
to whole bytes, and signed values use two’s complement. Booleans use one byte
(0 or 1). Optionals use a boolean followed by the value when present. Matrix
Memory cartridges append their mapper registers and sector offsets after the
common machine state. A change to field order, width, or meaning requires a
format revision. The power-mode byte is 0 for running and 1 for HALT in v1.
A cartridge with only an RTC writes v3, which appends the battery settings, calendar time, subsecond phase and serial transaction after the common payload and any mapper extension. Solar cartridges append their GPIO pins, sampled threshold, counter and light level in v4 (solar only) or v5 (following the RTC payload). Older states start with a fresh solar conversion. Tilt cartridges use v6 (tilt only) or v7 (tilt and RTC), preserving the last conversion and any pending sample command. Rumble cartridges use v8 (rumble only) or v9 (rumble and RTC) to preserve the motor and GPIO state. Custom peripheral combinations use v10, with a wiring byte before the common machine payload. Other cartridges use v2 in STOP (power-mode byte 2) and v1 while running or halted. The reader also accepts pre-RTC states.

Mid-frame states with live affine origins that differ from the values projected from line zero use v14. The wiring byte uses bit 5 for Gate presence, and the payload appends four signed 32-bit origin corrections in BG2 X, BG2 Y, BG3 X, BG3 Y order. Earlier states reconstruct the origins from their saved display registers and scanline.

States with an armed DMA3 video capture use v16. The version records the capture latch, and bit 6 of the wiring byte identifies an e-Reader payload when present. States through v15 restore the latch cleared. Ordinary states retain their previous encoding. States with a pending IRQ assertion through IE or IME use v17. Bit 7 records the video capture latch, and the payload appends the remaining IRQ activation delay (one or two clocks). Earlier states restore with no pending register-induced IRQ assertion. States with pending display DMA requests use v18. The IRQ activation delay can be zero, and an appended byte contains the four-bit channel request mask. Channel deadlines and the earliest DMA deadline remain in the common payload. Earlier states restore with no pending display requests. States with an in-flight IRQ deassertion use v19, which appends one byte containing a three-bit CPU IRQ release mask. Bit 0 represents the current clock and bits 1–2 the following clocks. The display DMA mask may be zero in v19. Older states restore with the release mask cleared. States with a started or paused cartridge prefetch stream use v20. An appended byte stores the full-buffer pause flag in bit 0 and the active-stream flag in bit 1. The IRQ release mask may be zero in v20. Older states infer a started stream from nonzero prefetch progress and a full-buffer pause from eight buffered halfwords. States with a nonzero IWRAM bus latch or an active DMA-visible CPU data latch use v21. The payload appends the 32-bit IWRAM latch followed by an optional 32-bit CPU data latch. The prefetch flags may be zero in v21. Earlier states restore the IWRAM latch as zero and the CPU data latch as absent. States with a DMA completion request still propagating toward IF use v22. An appended byte records the four channel bits in the completion stage before the existing peripheral IRQ latch. Earlier states restore this stage cleared. States with writes to OAM or sprite evaluation control during an active evaluation interval use v23. The payload appends the relative evaluation start clock, slot and object indices, current fetch/setup stage, latched geometry, last bus access and history flag. The DMA completion mask may be zero in v23. Earlier states reconstruct sprite evaluation from current OAM and display control. States with a pending timer restart overflow use v24. The timer startup byte uses 0 for no startup clock, 1 for the regular startup clock, and 2 for startup with the extra overflow pulse. V24 includes the preceding sprite timing extension, which may be empty when sprite history is absent. States with a suspended DMA grant or interrupted CPU instruction use v25. The sprite timing extension may be empty and the timer startup byte may encode an extra overflow pulse. The payload appends the optional grant (including its pending channels, beat progress, and preempted transfers) and the optional instruction access log. The grant resumes before the CPU, and completed instruction reads and writes are replayed without repeating their bus effects. Runtime frame deadlines are rebuilt on each frame. Earlier states restore without a suspended grant or instruction. Other states retain their preceding encoding.

## Portable backups

On Linux, close other Zaza windows and return to the library. Open **Settings → Library** and choose **Export Backup…** or **Restore Backup…**. Use a filename that ends in `.zip`. You can also open these controls with `zaza --settings`. Export uses the settings you last saved. Restore replaces matching files and settings after you confirm.

From a terminal, run `zaza --export-backup backup.zip` to write the archive. This replaces an existing ZIP at that path. Run `zaza --restore-backup backup.zip --replace` to restore without a dialog. The Linux player accepts the same archive format as the Mac player. Linux stores game data under `$XDG_DATA_HOME/zaza` or `~/.local/share/zaza`.

To copy individual files on Linux, select a game in the library and choose **Actions → Game details…**. Choose **Export Copy…** beside a save, state, screenshot or movie. Choose **Export Replay…** beside a finished input recording to package its starting state and transcript in a ZIP. You can include the display settings in the replay. For a diagnostic ZIP, choose Export Bug Report… instead. Zaza can rebuild the replay ZIP after a restore. To list an existing PNG screenshot or MOV recording under the game, choose Link existing screenshot… or Link existing movie.

On macOS, choose **File → Backup → Export Backup…** to save a ZIP. You can export while playing. Finish any active recording and close other player windows first. Zaza flushes the current cartridge save before writing the archive.

The ZIP includes battery saves and cartridge clocks, quick and named states, replay bundles, cheats, and global and per-game settings from `zaza.ini`. It also carries favorites, play history, ROM-hack matches, cover selections, patch/base pairings, and available screenshots, movies, and custom saves linked in Game Details. ROMs, patch files, custom BIOS files, and artwork stored beside your ROMs travel with your ROM folder. The automatic last-session checkpoint and rebuildable catalog caches stay on the original machine.

On the destination Mac, open an empty player and choose **File → Backup → Restore Backup…**. If a game is open, choose **File → Power Off** and dismiss the library. Confirm replacement of matching files and settings. Zaza keeps unrelated games and restores linked files inside its own data folder. Choose your ROM folder in **Game Library** and open the same cartridge or patched revision. In-game saves work normally, and the States menu can load restored checkpoints.

A single backup supports up to 32,000 ZIP members and a total archive size below 4 GiB.

## Portable desktop settings

**Zaza → Settings… → Save Changes** writes a plain UTF-8 INI file. On macOS its default path is `~/Library/Application Support/Zaza/zaza.ini`. An absolute `XDG_CONFIG_HOME` selects `$XDG_CONFIG_HOME/zaza/zaza.ini` on Unix. Copy that one file to carry your settings to another installation. A fresh file starts with factory defaults.

```ini
[defaults]
volume=70
profile=1
interface_size=125

[game.0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef]
volume=40
```

The example game ID stands for the 64 lowercase hex digits of the BLAKE3 hash of the loaded ROM bytes, including any applied patch. A game inherits each key absent from its section. **Use default** removes that override on save. Quick display and audio menu edits write to the same file.

| Key | Values |
| --- | --- |
| `run_ahead` | 0 Off (default), 1 predict one display frame |
| `profile` | 0 Raw, 1 Original GBA, 2 GBA SP |
| `vsync` | 0 immediate presentation, 1 synchronized (default). |
| `scaling` | 0 integer, 1 fractional. |
| `affine_2x` | 0 native (default), 1 for 2× affine backgrounds. |
| `filtering` | 0 nearest neighbor, 1 bicubic, 2 MMPX. |
| `pixel_grid`, `sharpness` | 0 Off (default), 1 Light, 2 Strong. |
| `volume`, `muted` | Volume 0–100. Mute 0 off, 1 on. |
| `audio_latency` | Playback buffer. 0 = Balanced (34 ms, default), 1 = Low (24 ms), 2 = High (55 ms). |
| `audio_filter` | Playback low-pass filter. 0 = Off (default), 1 = Light, 2 = Strong. |
| `muted_channels` | Bit mask 0–63. Bits 0–5 mute Square 1, Square 2, Wave, Noise, Direct Sound A and Direct Sound B. |
| `audio_output` | Global output device UID encoded in hexadecimal. Omit to follow the system default. |
| `keyboard` | Comma-separated physical keys in A, B, Select, Start, Right, Left, Up, Down, R, L, Turbo A, Turbo B, Cheat button order, followed by Start / Split, Reset timer, Undo split, Skip split, Pause / Resume timer and Show timer. Use `none` for an unassigned optional key. Ten-, twelve- and thirteen-key layouts retain their bindings. |
| `controller` | A bracketed list of twenty-three decimal masks. The ten GBA buttons use the keyboard order, followed by Open library, Fast-forward, Quick save, Quick load, Turbo A, Turbo B, Cheat button and the six speedrun actions in the keyboard order above. A zero mask leaves an optional control unassigned. Eleven-, fourteen-, sixteen- and seventeen-mask layouts keep their bindings. Bits 0–23 represent buttons 1–24. Bits 24–27 represent D-pad Right, Left, Up, Down, and bits 28–31 the corresponding stick directions. |
| `pause_unfocused` | Global only. 0 keeps playing in the background (default), 1 pauses on focus loss. |
| `interface_size`, `dock_icon`, `resume_on_launch` | Global only. Interface size 100, 125 or 150. Dock icon 0 Cobalt, 1 Onyx, 2 Platinum, 3 Sunset (default). Resume 0 off, 1 on. |

Use the input editors to generate binding lists. Desktop shortcuts, FPS, rewind and logging can also be specified in the user file. At launch, entries in the working directory’s `[ports.qt]` and `[shortcutKey]` sections override the corresponding user entries. Saved games, library history, and recent file paths are separate from these settings.

### Appearance and custom themes

Open **Settings → Library → App appearance** to preview a theme. **Save Changes** keeps the choice for all games. **Cancel** restores the saved appearance. **Follow System** tracks the macOS light or dark appearance.

To add a palette, put a named section in the user-level `zaza.ini`, then reopen Settings. For example, this Catppuccin Mocha palette appears in the picker as **Mocha**.

```ini
[theme.Mocha]
base=dark
background=1e1e2e
surface=181825
control=313244
text=cdd6f4
muted=a6adc8
border=585b70
accent=cba6f7
on_accent=11111b
selection=45475a
on_selection=cdd6f4
focus=f5c2e7
```

The section name after `theme.` is the case-sensitive display name. Use 1–64 ASCII letters, digits, spaces, hyphens, or underscores. The names `system`, `light`, and `dark` select built-in themes. You can define multiple sections and share them by copying them between INI files.

Every color is optional and takes six hexadecimal RGB digits without a leading hash. Unspecified colors inherit from `base`, which accepts `light`, `dark` (the custom-theme default), or `system`. The base also sets the appearance of native controls. Pair `accent` with `on_accent` for primary buttons and `selection` with `on_selection` for selected items. To select the example directly, set `appearance=Mocha` in the existing `[defaults]` section.

## FPS and emulator hotkeys

Press **F3** to toggle FPS in the upper-right corner. The counter measures distinct
game frames submitted for display over the last second. It updates in tenths of
a frame per second. The digits turn amber for 200 ms when the renderer skips a published game frame or goes 2½ expected frame intervals without a new one during playback (about 42 ms at normal speed). This measures frames reaching the renderer. Actual monitor presentation can differ. Headless screenshots contain only the GBA image.

To override desktop startup settings for one working directory, place a `zaza.ini` there.
For example, place this in the project root when running Zaza from there:

```ini
[ports.qt]
showFps=1

[shortcutKey]
showFps=Ctrl+F
quit=Esc
```

`showFps=1` starts with the counter visible. The default is `0`. The setting
and section names follow mGBA’s INI conventions. Zaza keeps them in one file.
Shortcuts use physical key names such as `F3`, `X`, and `Left`, with optional
`Ctrl`, `Shift`, `Alt`, and `Meta` (`Cmd` on macOS). An empty shortcut
disables that action’s binding. A matching emulator shortcut takes precedence
over a GBA button on the same key. Toggling affects the current session.

## Sharing a replay

Use **Capture → Record Input** or **backtick** to start and stop an input recording. In **Game Library → Game Details → Recordings**, choose **Export Replay…** beside the finished recording. Give the ZIP a name such as `First battle.zip`. Select **Include my display settings** to share the current per-game appearance with it. The ZIP contains the starting checkpoint (including in-game save memory), recorded inputs, and game fingerprints. The recipient supplies the ROM and any custom BIOS.

Choose **File → Open Replay…**, drop the ZIP on a player, or use Finder’s **Open With → Zaza**. Zaza checks the local library for the exact playable revision, including a matching base ROM and patch when available. If prompted, use **Locate ROM…** to select the matching `.gba`. For a recording made with additional stacked patches, the fully patched ROM works even if the original patch recipe is unavailable.

Choose **Play Replay** to watch in a separate player window. Space pauses and resumes. On macOS, choose **Replay → Mute Audio** to toggle sound for this window. **⌘J** toggles half speed and **⌘F** cycles through 2×, 4× and normal speed. The title shows the selected speed. On Linux use **F1** for mute, **F4** for half speed and **F2** for fast forward. The viewer generates sound from the emulated game at half, normal and double speed. At 4× it skips audio. Replay controls leave saved preferences and recorded inputs unchanged. Included display settings apply for this viewing only. Playback verifies the final frame and leaves the campaign’s battery save, state slots, and last session available to the game player.

## Recovering from a stopped game

If a game fails during a frame, the player holds the last displayed frame and shows **Game stopped** with the error and program counter. **Load State…** opens the available quick, numbered, and named states. **Open Library…** lets you start another game. **Export Bug Report…** captures the lead-up through the last completed frame and includes the failing input, clock, error, and program counter in `diagnostic.json`. After dismissing the alert you can still use the States and File menus.

While stopped, the player protects the battery save, cartridge clock, and automatic resume checkpoint on disk. Loading a state or opening a cartridge restores normal play. If audio capture fails during playback, the game continues silently. Choose **Audio → Retry Audio Output** to reconnect.

If the graphics device fails during play, emulation stops and the player keeps the game in memory. Use the States menu to save your position, then close and reopen the player to restore video. If only MMPX fails to initialize, the game continues with nearest filtering.

## Recording desktop sessions for bug reports

Press **backtick (`)**, the unshifted tilde key on a US keyboard, to start or
stop recording the current game. A teal D-pad and **INPUT REC** appear in the top-right corner of the player while active. **INPUT SAVED** confirms the replay was written. Both indicators can appear together when also capturing video. No cartridge means no recording.
To change or disable the binding, set `recordSession=Ctrl+R` or `recordSession=`
in the `[shortcutKey]` section of `zaza.ini`. Key repeat does not toggle recording.

Each recording gets its own timestamp-named folder under
`~/Library/Application Support/Zaza/Recordings/`. It contains a starting machine
state (including battery save memory) and `recording.zaza-session`, which records
the buttons sampled for each emulated frame. This is a reproducible input recording,
not a video. Pauses add no frames; advancing one frame records that frame normally.
Stopping, closing the player, successfully switching ROMs, or requesting a state
load finishes the recording. State loads end the recording before restoring;
press backtick again to record from the restored state.

Replay with the same ROM, BIOS, and a compatible Zaza build:

```sh
zig-out/bin/zaza-cli replay-session game.gba "/path/to/recording/recording.zaza-session" final.png
```

For a custom BIOS, put `--bios /path/to/bios.bin` before `replay-session`.
The starting state supplies save memory and boot progress, so `--save`,
`--save-type`, and `--boot` are unnecessary for desktop recordings.
### Capture a bug report

If you see a glitch, choose **Help → Save Last 30 Seconds for Bug Report…**. You can pause first. The command freezes the capture before asking where to save the ZIP. It includes the last 1,800 emulated frames plus up to 89 frames of checkpoint lead-in. A newly opened game or loaded state exports the available frames. Branching rewind or editing cheats starts a new capture interval. Pausing adds no frames. Setting rewind browsing to zero still allows diagnostic capture.

For a planned or longer reproduction, start and stop an input recording with **backtick**, then choose **Game Details → Recordings → Export Bug Report…**. Older recordings can still be exported with their original state and inputs.

### Run a diagnostic bundle headlessly

Give the agent the ZIP. On a Mac with a configured Zaza library it can run:

```sh
zig-out/bin/zaza-cli replay-bundle report.zip
```

Zaza finds the exact playable ROM by fingerprint, looking inside supported archives and applying the recorded base-and-patch pair when available. It restores the checkpoint in memory, replays the input, verifies the recorded frame count and framebuffer digest, and prints JSON with the matching paths, build revisions, frames and timing. Your battery save and state slots stay untouched.

- **Choose a library** with `--library "/path/to/GBA"`, or set `ZAZA_LIBRARY` for subsequent commands. An explicit folder takes precedence over the environment, followed by the macOS player's saved library.
- **Locate the files only** with `--match-only`. The JSON identifies the ROM, any archive member, and the patch used. This lookup needs no BIOS.
- **Choose a ROM** with `--rom game.gba`. For a patch stack, pass the finished ROM or give the base plus one `--patch file` per patch in application order. The resulting ROM must match the recorded BLAKE3.
- **Supply a custom BIOS** with `zaza-cli --bios bios.bin replay-bundle report.zip`. Diagnostic reports include the expected BIOS fingerprint.
- **Inspect without playing** with `zaza-cli inspect-replay report.zip --details`. The JSON includes the recorded settings, guest logs and execution metadata when present. Older recordings may have only the game fingerprints and frame count.
- **Save a screenshot or benchmark** with `zaza-cli replay-bundle report.zip --image final.png --runs 5`. Each run starts at the same checkpoint. JSON includes per-run wall times in nanoseconds, median time and median FPS. Timings cover input playback and endpoint verification, excluding library lookup, checkpoint restore and screenshot writing. A diverging endpoint exits with an error, prints the recorded and observed results, and saves the observed frame if requested. Use a fresh output filename.

Both ZIPs also open with **File → Open Replay…**. The original `zaza-cli replay-session game.gba report.zip [final.png]` command still prints `ok <frame count>` on success. The ZIP includes in-game save memory. Supply ROMs and custom BIOS files locally.

Desktop transcripts use `zaza-session 2`, then `save-type <kind>`, followed by
`step` commands and the same `end` marker as version 1. The starting state file
lives at `<cartridge-identity>/Quick.state` beside the transcript. Keep the
folder structure intact when moving or sharing the bundle.

## Operating a game from an agent

Start `zaza-cli session game.gba` as a subprocess and keep its stdin and stdout
open. The game starts at frame zero and waits while the agent examines the
screen or chooses an action. Send one newline-terminated command at a time.

Use `zaza-cli session game.gba --render=last` when you only need the screen
at the end of each step. For example, `step 60 none` advances the game and
audio for all 60 frames and draws frame 60. Each `step 1` still draws a frame.
The default draws every frame. Both modes work with `--record`.

The fast path keeps a separate checkpoint for multi-frame steps. If the GBA
enters STOP during a skipped frame, the session retries that step with full
rendering so the game can resume partway through the screen.

| Request | Effect |
| --- | --- |
| `gyro 25` | Set a clockwise turn rate on a gyroscope cartridge. |
| `step 60 none` | Advance 60 frames with all buttons released. |
| `step 1 cheat-button none` | Hold only the cheat-device button for this frame. Recorded steps can also combine it with GBA buttons. |
| `step 4 Right A` | Hold exactly Right and A for four frames. |
| `run-until input-polled 60 Right` | Hold Right through the first frame that reads KEYINPUT, for at most 60 frames. |
| `run-until screen-changed 60 A` | Hold A through the first visible change, up to 60 frames. |
| `run-until screen-stable 120 stable=6` | Release all buttons and wait up to 120 frames for six consecutive unchanged frames. |
| `graphics` | Read display mode, enabled backgrounds and sprite positions as JSON. |
| `graphics tiles 0` | Inspect the first page of BG0 map entries. |
| `graphics diff 0 from=fork` | Find BG0 entries that differ from checkpoint `fork`. |
| `memory-search start u16` | Snapshot aligned 16-bit values across both work RAM regions. |
| `memory-search changed` | Keep candidate addresses that changed since the last search sample. |
| `memory 0x02001234 bytes=2` | Read two bytes of work RAM without advancing. |
| `run-until memory-changed 0x02001234 bytes=2 60 Right` | Hold Right until either byte changes or 60 frames elapse. |
| `polls` | Report the cumulative lag count and polling history of the latest step without advancing. |
| `screen /tmp/turn-1.png` | Write the current 240×160 framebuffer to a fresh path without advancing. Use `.bmp` for BMP. |
| `map mark town -1 0 West gate` | Annotate a location using agent-assigned coordinates. |
| `map path town -1 0 east open` | Record a traversable path in one direction. |
| `map show town -1 0 2` | Retrieve observations within two cells of the gate. |
| `map route town -1 0 0 1` | Find a shortest route along known open paths. |
| `map save town.json` | Save all areas and observations to a fresh file. |
| `map load town.json` | Replace the session map with a saved map for this ROM. |
| `define tap 1 A, 2 none` | Name a sequence without advancing. |
| `act @tap*3, 4 Right` | Run the sequence three times and hold Right for four frames. |
| `actions` | List the names and frame lengths of saved actions. |
| `undefine tap` | Remove the named action. |
| `probe movement 1 release=24` | Try idle and four directions, then compare motion and work RAM. |
| `explore 12 Right, 4 none \| 16 Left` | Preview two input sequences from the active frame. |
| `step 90 keyframes=6 none` | Advance 90 frames and retain up to six screens for comparison. |
| `keyframes [--diff] history.png` | Write the last captured sequence to a fresh PNG path. |
| `sheet [--diff] routes.png` | Save the starting screen and all candidate outcomes in one PNG. |
| `candidate 1 memory 02000000 bytes=2` | Read two bytes from the first preview. |
| `candidate 2 screen left.png` | Capture the second preview to a fresh path. |
| `commit 2` | Continue from the second preview and release the batch. |
| `checkpoint [name]` | Save the machine, frame and lag count. Reusing a name replaces that checkpoint. |
| `restore [name]` | Return to a checkpoint, keeping every saved branch available. |
| `checkpoints` | List checkpoint names and frame numbers without advancing. |
| `drop [name]` | Free a checkpoint without changing the active game. |
| `say Comparing the two exits` | Post a viewer message without advancing. Requires `--spectate` or `--spectator-log`. |
| `quit` or end of input | Flush any configured cartridge save and exit. |

Step, screen, checkpoint, restore and drop reply on stdout with `ok <current frame>`.
Restoring or dropping a missing checkpoint returns `error NoCheckpoint` and leaves the game running.
Invalid commands and capture errors reply with `error <reason>`; the session
stays open. Quit closes stdout. Guest logs and fatal errors go to stderr.

A session step counts input samples during cartridge sleep (STOP). The hardware
clock stays frozen and the CLI keeps accepting buttons, so a recorded wake
combination replays at the same input sample.

### Watching an agent play

For a read-only browser preview, start a session and open the loopback URL
printed on stderr. Keep the session open while watching.

```sh
zig-out/bin/zaza-cli session game.gba --spectate
```

Try these commands on stdin, pausing between lines to see each update.

```text
step 120 none
say Comparing the two exits
explore 16 Left | 16 Right
candidate 1 map mark room -1 0 Left exit
commit 1
```

The main screen shows committed play and the buttons at the displayed frame. Click a
candidate to enlarge it without choosing it. The page shows up to 12
previews, the latest 12 actions and messages, and the agent’s map by area.
Map annotations retain their source frame and candidate. Messages from
`say` stay out of replay transcripts.

Use **From start** to replay the session, or drag the slider to a screen
and press **Play**. Speeds range from 0.5× to 8×. **Go live** skips to the
latest screen. Each viewer can pause and seek independently. Activity,
candidate screens and map entries stay live during replay.

Zaza keeps up to 1,800 screens or 64 MiB of playback data in memory.
Once older screens expire, **Earliest** starts at the oldest remaining
screen. History begins when the viewer service starts, including when
resuming a transcript. It ends when the session closes.

Normal steps sample every fourth frame and at the end of each input.
The page picks up new samples when the command finishes and plays them
at game speed, skipping time spent waiting for the next command.
Checkpoint restores and branch commits jump to the resulting screen.
With `--render=last`, steps that skip rendering show only the final screen.
There is no audio.

The page polls `/session.json` for the latest snapshot. Append
`?since=<revision>` to receive HTTP 204 when unchanged. The `first` and
`latest` fields are inclusive sample IDs in viewing order. Fetch
`/playback.json?from=<id>` for up to 24 samples, starting at the earliest
available ID if the requested sample expired. HTTP 204 means no samples
are available from that ID.

Anyone with access to the local port can see the game name,
screens, displayed commands, messages and annotations. The listener
serves no ROM or save files and stops when the session exits.

For a standalone image source, start a session with a fresh local PNG path.

```sh
zig-out/bin/zaza-cli session game.gba --watch live.png --record play.txt
```

Point an image source that reloads changed files at `live.png`. Zaza
publishes the starting screen and replaces the PNG atomically after each
successful step, event wait, action sequence, restore or candidate commit.
The last image stays visible while the agent decides and after exit.
A long step produces one update at its end. Use smaller steps for more
frequent updates. Update failures after startup are logged to stderr.

Previews and probes never replace the active screen. Use `sheet` or
`keyframes` separately to show the evidence behind a decision. The watch
file contains only native game pixels. Using `--watch` alone starts no
network service.

### Publishing and replaying a spectator session

On the homelab, give each run a fresh file. The agent still drives stdin
and reads stdout. Logging alone opens no listener. Add `--spectate` for
the local preview or `--record play.txt` for a separate input transcript.

```sh
zig-out/bin/zaza-cli session game.gba --spectator-log play.ndjson
```

To watch the growing file or replay it after exit on the same machine, run
this in a second terminal. Open the URL it prints.

```sh
python3 scripts/spectator.py serve play.ndjson --port 8080
```

For a separate web host, put `scripts/spectator.py` and
`src/cli/spectator.html` there with the same relative paths. Both machines
need Python 3.9+ on macOS or Linux. The example assumes an SSH host named
`viewer`, a project directory at `/srv/zaza` and a writable archive
directory at `/srv/runs` on the web host.

Run the viewer on the web host. It can start before the first event arrives.

```sh
python3 /srv/zaza/scripts/spectator.py serve /srv/runs/play.ndjson --port 8080
```

Run the publisher on the homelab after Zaza creates the log.

```sh
python3 scripts/spectator.py push play.ndjson viewer /srv/runs/play.ndjson \
  --remote-script /srv/zaza/scripts/spectator.py
```

The publisher follows the file until Zaza writes the end marker. After a
disconnect, rerun the same push command. It checks the existing bytes and
resumes at the first missing byte. A mismatched file is left untouched.
If Zaza stops without an end marker, stop the publisher manually. Complete
events remain playable. Keep an eye on disk space on both machines as
the log grows for the entire session.

The web host serves the page and its two JSON feeds on loopback. To make
them public, route a dedicated site's root to that listener through your
HTTPS reverse proxy. The viewer has no login or emulator controls.
Review what you share. The archive includes game names, screens, commands
shown in the activity feed, candidate previews, map notes and explicit
`say` messages. Zaza does not send ROMs, save files or raw RAM dumps.

Each line of the version 1 log is a JSON object. The header is followed
by `sample` screens and `session` dashboard snapshots, then an `end`
marker on clean exit. The archive viewer keeps the whole run seekable and
shows the activity, map and candidates at the selected point. Separate
decisions at a single game frame get separate positions a second apart.
Playback skips real time spent waiting for the agent.

### Input polling and lag frames

After `step 3 none`, a reply of `ok 3 lag=2 polls=100` to `polls` means the
game read the keypad during the first frame and skipped it during the next two.
Read the digits from left to right, one per input sample in the latest step.
A `1` means at least one read touched either byte of KEYINPUT. A `0` marks a
lag frame, including a sample spent asleep without a read. Reads of KEYCNT
alone, keypad interrupts and button changes do not count. Games can poll
during animations and still ignore a button press.

`lag` counts lag frames since session start along the current branch.
`restore` rolls back that count and clears the step history. Before the first
step and immediately after a restore, the reply shows `polls=-`. Queries
leave the history intact and are omitted from recordings.

### Waiting for an input poll

Send `run-until input-polled <limit> [buttons]` with a positive frame limit.
Omit the buttons to release all keys or use the same button names as `step`.
Each request advances at least one input sample. It stops at the end of the
first sample that reads KEYINPUT, even if that sample is the last one allowed.

For example, starting from frame 20, `run-until input-polled 60 Right` might
return `ok 23 elapsed=3 reason=input-polled`. A subsequent `polls` would show
`polls=001`. If no poll occurs, the reply is `ok 80 elapsed=60 reason=limit`
for the same starting frame. Samples spent in STOP count toward the limit.

The session draws every frame during the wait, even with `--render=last`, so
`screen` can capture the exact stopping frame. Recordings store the actual
duration and buttons as a regular `step`, such as `step 3 Right`.

### Waiting for the screen to change or settle

Use `run-until screen-changed <limit> [buttons]` to stop on the first frame
that differs from the screen at the start of the request. A change to any
RGB pixel in the native 240×160 image counts.

Use `run-until screen-stable <limit> [stable=N] [buttons]` to wait for
consecutive frames that each match the preceding screen. The default is
three unchanged frames. Set `stable=N` to a positive integer to adjust it.
The first comparison uses the screen before the command. Any change resets
the count. A screen that starts still can satisfy this wait immediately
after N frames. To wait for an animation to start and finish, use
`screen-changed` first, then `screen-stable`.

Both commands follow the same button, rendering and recording rules as
`input-polled`. A reply such as `ok 86 elapsed=6 reason=screen-stable`
includes the final frame and elapsed samples. A match on the final allowed
frame wins. Otherwise the wait expires with `reason=limit`. A blinking
cursor or moving background can keep resetting the count.

### Inspecting graphics and tilemaps

Use `graphics` to inspect display registers and sprite attributes at the
current frame. Each reply begins with `ok <frame>` followed by one JSON
object. Queries leave the game, polling history and recording unchanged.
For example, try moving in two directions and inspect the results before
committing either one.

```text
checkpoint fork
graphics
explore 16 Right | 16 Left
candidate 1 graphics
candidate 2 graphics
candidate 1 graphics diff 0
commit 1
graphics diff 0 from=fork
```

- `mode` and `forced_blank` describe the display. Each enabled background
  has an `id`, `kind` and `priority`. Text layers report pixel offsets
  `scroll_x` and `scroll_y`. Affine and bitmap layers report signed
  reference registers `ref_x_256` and `ref_y_256` in 1/256-pixel units.
  Tiled layers include map dimensions in tiles and byte offsets `map_base`
  and `char_base` relative to VRAM.
- `sprites` lists enabled objects whose canvases intersect the screen when
  OBJ is enabled. The `id` is the OAM slot. Positions are screen pixels,
  with negative coordinates for objects crossing the top or left edge.
  Width and height include affine double sizing. Transparency, windows
  and other layers can hide an object. Slots can be reused between frames.

Use `graphics tiles <id> [offset=N]` to read up to 32 cells in row order.
Coordinates are absolute tilemap indices, independent of scroll. Each
backed cell has a raw `entry` and a decoded `tile` index. Text entries
include flip and palette bits. A text cell outside background VRAM has
only coordinates. Bitmap layers have no tilemap.

Use `graphics diff <id> [from=name] [offset=N]` for changed entries with
the previous raw value in `before` when available. By default, a candidate
compares against the active game and the active game compares against
the unnamed checkpoint. Use `from=-` to explicitly select that slot.
Both maps must have the same kind and dimensions. Scrolling alone or
redrawing tile artwork can change the screen without changing map entries.
The response includes the total `count` and, if present, a `next` offset
for the next page of results. Keep the game paused between pages.

### Reading and watching work RAM

Use `memory <address> [bytes=N]` to inspect a range. Addresses are hexadecimal
with an optional `0x` prefix. The decimal byte count defaults to one. The
entire range must fit in physical EWRAM (`0x02000000` through `0x0203ffff`)
or IWRAM (`0x03000000` through `0x03007fff`). Mirrors and hardware registers
are excluded. The reply lists bytes in increasing address order, so
`ok 42 data=3412` represents the little-endian halfword `0x1234` at frame 42.
Reads leave the frame, polling history and recording unchanged.

Use `run-until memory-changed <address> [bytes=N] <limit> [buttons]` to
compare the range with its starting contents after each input sample.
The first difference returns `reason=memory-changed`, including on the final
allowed frame. Otherwise the reply reports `reason=limit`. Changes that
revert within a frame are invisible. Issue `memory` again to read the result.
As with other waits, the transcript records only the elapsed step and buttons.

### Finding addresses by comparing work RAM

Use `memory-search` when you know what changed in the game but don't know
where it is stored. For example, try a movement, then compare the result
with standing still for the same number of frames from the same checkpoint.

```text
checkpoint
memory-search start u16
step 20 Right
memory-search changed
restore
step 20 none
memory-search changed
```

The first filter keeps values that changed during movement. The second keeps
those that also differ between the two routes. A counter that advanced
equally on both routes drops out. Test the remaining addresses with more
actions before interpreting them as coordinates.

- `memory-search start [u8|u16|u32]` replaces the search with a snapshot of
  all physical EWRAM and IWRAM. Values are unsigned, little-endian and
  aligned to their width. The default is `u8`.
- `memory-search changed`, `unchanged`, `increased` and `decreased` compare
  current values against the previous sample. `memory-search equal 0x20`
  keeps values matching a number in decimal or hexadecimal. Each filter
  samples the remaining candidates and makes the results the new baseline.
- `memory-search list [offset]` shows saved results without sampling again.
  Filters and lists show up to 16 addresses in ascending order. For example,
  `ok 40 count=1 0x02001234=17->18` shows one match with its previous and
  current decimal values. If the reply ends in `next=16`, send
  `memory-search list 16` for the next page.

Searches stay in the current session across checkpoint restores. They leave
emulation, polling history and recordings unchanged. Use `memory` to read a
live value or `run-until memory-changed` to watch a discovered address.

### Building an exploration map

Choose an area name and a coordinate system for the game. North decreases
Y and east increases X. The agent assigns locations and interprets the
evidence. Zaza does not assume which sprite is the player, how far an input
moves it or whether a button press succeeded.

For example, inspect two possible moves from the west gate.

```text
map mark town -1 0 West gate
map note town -1 0 Hold Right for 16 frames to move east
explore 16 Right | 16 Up
sheet gate.png
candidate 1 graphics
candidate 2 graphics
```

If the first candidate moved east and the second was blocked, record both
observations before committing either one.

```text
candidate 1 map path town -1 0 east open
candidate 2 map path town -1 0 north blocked
commit 1
map mark town 0 0 Station
map show town -1 0 1
map route town -1 0 0 0
map save discoveries.json
```

The route reply includes `{"steps":["east"]}`. Routes minimize the number
of grid moves within one area. They only follow recorded `open` directions.
A return trip requires a separate observation. Unknown or blocked paths
are excluded. An unreachable destination returns `error NoKnownRoute`.
Queries never move the player.

- `map mark AREA X Y TEXT` and `map note AREA X Y TEXT` store a landmark
  and a free-form observation, such as a learned movement rule.
- `map path AREA X Y DIRECTION STATUS` records one outgoing edge. Use
  `north`, `east`, `south` or `west` and either `open` or `blocked`.
- Repeating a command revises that entry. Use `map forget AREA X Y KIND`
  to remove a `mark`, `note` or direction without touching the rest.
- `map show AREA` lists all entries in that area. Add `X Y` for one cell
  or `X Y RADIUS` for an inclusive square. Area names accept 1–64 ASCII
  letters, digits, dots, hyphens or underscores. Coordinates are signed integers.
- `map route AREA X Y TARGET_X TARGET_Y` returns directions as JSON.

Each entry identifies the frame and, when available, the screen fingerprint
at annotation time. Prefix `map mark`, `map note` or `map path` with
`candidate N` to use that preview's frame and fingerprint and record its
batch-local ID. These are observations from past play. They survive restores
and branch selection and do not indicate the player's current location.

Map commands stay out of replay transcripts. Save to a fresh JSON path
before quitting, then use `map load discoveries.json` in the next session.
A successful load replaces all areas. A malformed file or a different ROM
fingerprint leaves the current map intact.

### Composing and shortening actions

Use the same sequence language in `act`, `define` and each `explore`
alternative. A term such as `8 Right A` holds exactly those buttons for
eight frames. Use `4 none` to wait with all buttons released. Separate
terms with commas. Each term replaces the previous button mask. Repeating
a hold keeps the buttons down. Include a release to make separate taps.

```text
define tap 1 A, 2 none
define move 12 Right, 4 none
define route @move*2, @tap
actions
act @route
```

This route takes 35 frames. `actions` reports `tap=3 move=16 route=35`.
The `polls` query after `act` describes the final step, as it does after
committing an exploration result. Lag counts include the whole sequence.

To try shorter versions, use `@name:N` for the first N frames, even if that
cuts a hold short. For example, compare two moves with less idle time and
inspect the outcomes before choosing one.

```text
explore @move*2 | @move:14*2 | @move:12*2
sheet moves.png
candidate 3 memory 0x02001234 bytes=2
commit 3
```

Use an address relevant to the game. Matching screens alone cannot confirm
that two sequences reach the same state. The agent decides which version
meets the objective.

Names are case-sensitive and accept ASCII letters, digits, underscores and
hyphens. References expand when the command is accepted. Replacing or
removing `move` leaves the saved `route` and existing candidates intact.
The entire sequence must validate before execution. Repeat counts and
prefix lengths must be positive. A prefix cannot exceed its action's duration.
Each sequence can expand to at most 4,096 steps.

Definitions survive checkpoint restores within the session. Recordings
contain the expanded steps of executed or committed actions. Replay needs
no definitions, and `--resume` starts with an empty action list.

### Probing movement

Use `probe movement HOLD [release=N]` when you don't know how long to hold
a direction or which object moves. It starts five trials at the current
frame. Candidate 1 stays idle, 2 presses Up, 3 Down, 4 Left and 5 Right.
Each trial runs for HOLD frames followed by N released frames (default
zero). The active game stays paused. A successful probe replaces the
previous exploration batch.

```text
checkpoint fork
probe movement 1 release=24
sheet directions.png
candidate 5 graphics
candidate 5 memory 02000000 bytes=2
```

The JSON report compares each trial to idle at the same elapsed frame.
Use an address from the report for the memory query. The example address
is illustrative.

- Each direction lists up to eight `signals` from text background scrolling
  and matching sprite slots along the tested axis. Positive displacement
  follows the requested direction. `first` and `last_change` are one-based
  frame offsets of the first and last observed displacement changes.
  `pixels` is the last comparable displacement and `peak` is the signed
  displacement with the greatest magnitude. If motion continues through
  the last frame, try a longer release.
- `possible_block` flags a direction with no observed displacement when
  its opposite shows positive displacement. A turn, a menu, a disappearing
  sprite or a short hold can also explain this result. Check the screens
  and repeat before marking a path blocked.
- `coordinates` lists up to 16 unsigned byte or aligned little-endian
  halfword addresses. For an X candidate, Left lowers the idle value
  (`minus`), Right raises it (`plus`), and Up and Down leave it unchanged.
  Y uses Up and Down respectively. A wall can prevent a match. These
  patterns can also describe a camera or cursor. Validate them from
  another location before relying on them.

To keep the Right trial, use `commit 5`. To test a shorter version, try
`define east 1 Right, 24 none` followed by `explore @east | @east:16`
from the same starting point. Neither the probe nor its guesses enter
the map automatically. Only committed inputs enter the replay.

### Comparing candidate actions

Use `explore` to try several routes from the current game state. Separate
alternatives with `|` and steps within a route with commas. Each step uses
the frame count and buttons from `step`. For example, try moving right,
moving left, or interacting and waiting.

```text
checkpoint fork
explore 16 Right | 16 Left | 1 A, 15 none
candidate 1 screen right.png
candidate 2 screen left.png
candidate 3 memory 0x02001234 bytes=2
commit 3
```

The single reply starts with `ok <active frame> count=3`. Each alternative
reports its one-based `id`, total `elapsed` frames, `lag` frames during the
route, `ram` bytes that differ from the starting work RAM, and a `screen`
fingerprint (the first eight bytes of the RGB frame digest, or `unavailable`).
Matching screens can hide different game states. Use `candidate` with
`screen`, `graphics` or `memory` to inspect a result. These replies give the candidate's
ending frame. The active game, RAM search and checkpoints stay unchanged.

`commit` adopts the selected result without replaying it. Only that route's
steps enter the recording. The next `polls` describes its final step.
To try again from the fork, send `restore fork` before another `explore`.

Each candidate holds a machine copy in memory. IDs apply only to the latest
successful batch. Committing, advancing, restoring, changing a sensor or
accessory, or loading another batch releases the previous results. Invalid
requests leave them available. Previews do not persist across sessions.

### Candidate contact sheets

After `explore`, use `sheet` to compare every outcome before choosing one.

```text
explore 16 Right | 16 Left | 1 A, 15 none
sheet routes.png
sheet --diff changes.png
commit 3
```

The first panel shows the starting screen. Read the remaining panels from
left to right, then top to bottom. Each header gives the candidate ID for
`commit`, elapsed frames (`F`) and the number of pixels whose RGB values
differ from the starting screen (`Px`). Each image occupies 240×160 pixels
below its header.

The default sheet preserves the original colors. With `--diff`, the starting
screen stays in full color, unchanged pixels dim and changed pixels take on
an orange tint. The comparison uses the final frame of each route, so it
can miss an animation that returns to the starting image.

Choose a fresh `.png` path. Capturing a sheet leaves the active game,
recording and candidates intact.

### Keyframes over time

Add `keyframes=N` before the buttons in a `step` or `run-until` request to
capture a transition. Choose 3–16 panels, including the starting screen.
Use `keyframes` to write the image before advancing again.

```text
step 90 keyframes=6 A
keyframes animation.png
keyframes --diff changes.png
run-until screen-stable 300 stable=6 keyframes=8
keyframes transition.png
```

A reply such as `ok 90 frames=0,12,48,90` lists frame offsets from the
start of the request. Read the panels in chronological order. The first
panel shows the starting screen. Each later panel shows the elapsed frame
count and how many pixels differ from the **previous displayed panel**.
With `--diff`, those differences appear in orange.

Capture renders every frame even with `--render=last`. Repeated images
collapse into one panel. A completely still screen produces only the start
panel. Once the sheet fills, Zaza keeps the start and latest image and
favors intermediate frames with larger pixel changes. Small changes such
as a cursor movement can drop out. Increase the panel count or shorten
the step to see more detail.

Writing a PNG leaves the captured frames available. The next advance,
restore or candidate commit clears them. The recording stores only the
actual step and buttons, so replay does not create images.

### Named checkpoints and branches

Save a decision point and each outcome you want to revisit. For example,
send these commands to a session started with `--record routes.txt`.

```text
checkpoint fork
step 20 Right
checkpoint east
restore fork
step 20 Left
checkpoint west
checkpoints
restore east
quit
```

The list replies `ok 20 count=3 fork=0 east=20 west=20` when starting at
frame zero. Names are case-sensitive and accept ASCII letters, digits,
dots, underscores and hyphens. A single `-` in the list denotes the unnamed
slot. Omit the name to use that slot. Each slot holds a machine snapshot
in memory. Use `drop west` to release one. Restoring a slot discards any
unsaved progress since the last checkpoint and keeps RAM search results.

To continue in a new process, use the same starting ROM, BIOS, boot mode
and initial battery data as the original recording.

```sh
zig-out/bin/zaza-cli session game.gba --resume routes.txt --record continued.txt
```

Zaza replays the headless transcript and checks the final frame and screen
digest before accepting commands. Startup time depends on the full recorded
history. Send `checkpoints` to see the restored slots and `restore west` to
continue the other route. The lag count resumes with the active branch.
The last-step polling history and RAM search start empty.

The optional new recording includes the original commands and the continuation.
The source transcript stays unchanged. Without a recording, new checkpoints
last until exit. Desktop recordings and replay ZIPs cannot be resumed this way.

### Recording and replaying a session

Add `--record` after the ROM to save the session's execution commands to a new
transcript. For example, this session takes a checkpoint, tries one branch,
then restores the checkpoint and tries another.

```sh
printf 'step 2 none\ncheckpoint\nstep 4 Right A\nrestore\nstep 3 Left\nquit\n' |
  zig-out/bin/zaza-cli session game.gba --record attempt.zaza-session
zig-out/bin/zaza-cli replay-session game.gba attempt.zaza-session final.png
```

The transcript is published on `quit` or end of input and requires a fresh
path. It includes successful `step`, `checkpoint`, `restore` and `drop` commands in
order. `screen` commands and their output paths are omitted. Replay prints one
`ok <current frame>` after verification. Omit the image path to verify without
writing an image.

The transcript stores the boot mode, save type, and BLAKE3 digests of the ROM,
BIOS, and starting battery save. Use the same starting data and boot mode when
replaying. If recording can change an existing save, keep a copy from before
the session and pass that copy as `--save` before `replay-session`. If the
session began with empty save memory, omit `--save` for replay and repeat any
`--save-type` override. Replay reads a supplied save without writing back to it.

The format starts with `zaza-session 1`, followed by a `start` line carrying
those fields in this order: boot mode, ROM digest, BIOS digest, save type, save
digest. The final `end` line stores the frame number and a BLAKE3 digest of
row-major RGB bytes, or `unavailable` if the display mode could not be captured.
Replay checks the starting fields and final result before writing the optional
image. ROM, BIOS, and save contents stay outside the transcript.

## Importing frame-aligned GBI inputs

Use `import-gbi` to turn a Game Boy Interface text log or a ZIP containing
one text log into session commands. The importer reads up to 8 MiB and
ignores the GBI launcher settings. It never extracts files or opens a ROM.

```sh
zig-out/bin/zaza-cli import-gbi run.zip --frames 323 > prefix.steps
{ cat prefix.steps; printf 'checkpoint fork\nstep 1 B\nquit\n'; } |
  zig-out/bin/zaza-cli --boot session game.gba --record branch.txt
```

To watch a route, create a fresh desktop replay and use **File → Open
Replay…** in Zaza. Supply the matching ROM locally. The ZIP includes the
initial machine state and save data. The CLI reads the initial save without
writing it back. Omit `--save` for blank storage and add `--boot` for BIOS
startup. Use `--frames` after the output path to limit a preview. Bundle
creation supports up to one million frames.

```sh
zig-out/bin/zaza-cli --save initial.sav bundle-gbi game.gba run.zip watch.zip
zig-out/bin/zaza-cli replay-bundle watch.zip --rom game.gba
```

The replay check verifies Zaza can reproduce its recorded endpoint. It
cannot tell whether the game followed the console route.

The 323-frame prefix above covers frames 0 through 322. Every step supplies the full button
mask. Append commands to continue or explore another route. Without
`--frames`, output ends after one frame of the last change. The log gives
no duration for that final hold. If the last change releases all buttons,
`--frames` can extend playback with idle frames up to a total of one million.
This lets the game finish an ending sequence after the final input.

The supported subset is based on the EZGames/GoddessMaria SMA4 GBI log.
Each row has eight hex timestamp digits, a space and four hex button digits
in low-to-high bit order A, B, Select, Start, Right, Left, Up, Down, L, R.
The importer swaps the two shoulder bits for Zaza. The importer assumes 4096 CPU
cycles per tick and assigns each change to the frame containing the tick
start. The first change must fall in frame zero. All changes must fit a
single sampling phase across 280896-cycle frames, with at most one change
per frame. The entire input is checked before any steps are emitted.
Subframe playback and arbitrary GBI timings are unsupported.

Conversion does not establish hardware provenance or sync. Check the
recording source, ROM revision, BIOS, initial save and boot alignment
separately before using a route as hardware evidence.

### Reproducing the SMA4 console route

The [TASBot archive](https://runs.tas.bot/runs.html) lists the
[GBI log](https://runs.tas.bot/movies/EZGamesGoddessMariaSMA4SMB3.zip)
for EZGames69 and GoddessMaria’s run. With the USA ROM (SHA-1
`69e81f41394f02d64cad206adb26b3cd43690770`), start at cartridge entry
using bundled emibios. Let the game format a **new disposable save** first.
Use a fresh directory for the following outputs.

```sh
zaza-cli --save initial.sav replay game.gba 800 startup.png
zaza-cli --save initial.sav bundle-gbi game.gba EZGamesGoddessMariaSMA4SMB3.zip SMA4.zip --frames 40800
zaza-cli replay-bundle SMA4.zip --rom game.gba --image ending.png
```

The 39,433 input frames end at the castle door. The additional 1,367 idle
frames show the rescue and thank-you message. This reproduces the route
in Zaza without establishing identical hardware timing.

## Importing BizHawk GBA movies

Open a frame-aligned GBA `.bk2` directly through **File → Open Replay…**,
or drop it onto the desktop player. Zaza searches the library by the
movie's ROM SHA-1 and prompts for the exact ROM when needed. The player
shows the recording's core and firmware match, allows selection of a local
BIOS, and plays the movie in an isolated session. BK2 playback has no
source endpoint digest, so finishing playback does not establish synchronization.

To verify reproducibility headlessly, convert the movie to a native Zaza replay
ZIP using the exact local ROM revision identified by the movie's SHA-1.
The conversion uses a fresh isolated starting state and never opens the
cartridge's normal battery save for writing. It preserves the source author,
core, emulator version, sync settings, firmware fingerprints and frame count
in the replay's diagnostic metadata.

```sh
zig-out/bin/zaza-cli bundle-bk2 game.gba movie.bk2 watch.zip
zig-out/bin/zaza-cli inspect-replay watch.zip --details
zig-out/bin/zaza-cli replay-bundle watch.zip --rom game.gba --image last.png
```

The importer reads `Header.txt`, `Input Log.txt` and optional
`SyncSettings.json` directly from the ZIP. It uses `LogKey` to map the ten
GBA buttons, regardless of their column order, and preserves every original
frame including idle input. This supports ordinary power-on, frame-aligned
GBA movies recorded with VBA-Next and mGBA. Up to one million frames are
supported, and `--frames <count>` selects a prefix without changing its
input timing. `--bios <file>` selects the locally supplied BIOS and warns
if its SHA-1 differs from the source firmware. An explicit `--save <file>`
loads starting battery data read-only, and `--save-type` and `--rtc-start`
can override the detected save kind and deterministic RTC seed.

The default boot mode follows `SkipBios` for VBA-Next. Modern mGBAHawk
forces BIOS startup for deterministic recordings even when its ordinary
Skip BIOS setting is enabled. Use `--boot` before `bundle-bk2` to force BIOS
startup or `--skip-bios` after the output path for cartridge entry. The
actual selected boot mode and BIOS are recorded in the output. See the
[BizHawk mGBA core](https://github.com/TASEmulators/BizHawk/blob/master/src/BizHawk.Emulation.Cores/Consoles/Nintendo/GBA/MGBAHawk.cs)
for recording-specific settings. For RTC cartridges, movie time is used as
a deterministic seed. A historical wall-clock recording may require an
explicit `--rtc-start` value.

Movies anchored to a foreign savestate or embedded SaveRAM, power-button
resets, subframe input, and cartridges with active tilt, gyro or solar
sensors require additional compatibility work and are rejected. Numeric
sensor columns are validated and can be ignored for cartridges without
those sensors. Source synchronization is explicitly marked unverified in
all converted ZIPs. The native replay digest verifies reproducibility in
Zaza. Establish source-core synchronization separately using comparable
framebuffer or guest-state checkpoints with matching initial settings.
The [Land Before Time investigation](profiling.md#bizhawk-movie-synchronization)
identified a frame scheduling bug when a long DMA crossed multiple VBlanks.
The core now suspends these grants between transfer units at a frame boundary,
resumes them before CPU execution, and supplies the next input row for the
next display frame. Other timing differences can still cause source
desynchronization. Any deliberate source-emulator compatibility mode must
be explicitly selected for movie playback, with hardware-accurate behavior
as the default.

## Verifiable input movies

Use a movie to share the route active when a headless recording ends. Restore
the desired checkpoint or commit the desired candidate before quitting.
Keep the transcript to resume exploration. A movie contains only the winning
timeline and cannot recover discarded attempts.

```sh
printf 'step 2 none\ncheckpoint fork\nstep 4 Right A\nrestore fork\nstep 3 Left\nquit\n' |
  zig-out/bin/zaza-cli --boot session game.gba --record attempts.txt
zig-out/bin/zaza-cli --boot export-movie game.gba attempts.txt route.movie
zig-out/bin/zaza-cli --boot verify-movie game.gba route.movie
```

This produces five frames, two released and three holding Left. Export first
checks the transcript, then replays the selected inputs from the beginning.
It publishes a fresh file only if the final serialized machine state matches.
Both commands print `ok N` on success and exit nonzero on failure.
Movie checks cover the portable state encoding, so an accuracy or state-format
change can change the expected hashes. Re-export from the session transcript
with the updated core when the recorded inputs still reproduce the route.

Use `--boot` throughout for BIOS power-on. Without it, playback starts at
cartridge entry. Supply the same ROM, BIOS, initial battery bytes and hardware
options as the original session. Preserve a copy of any initial save before
recording. Export and verification read that copy without writing it back.
Version 1 accepts headless `zaza-session 1` recordings with standard GBA
buttons. Desktop state-based recordings, ZIPs and selected routes requiring
sensor changes, chip insertion or the cheat button are unsupported.

### Movie format

The file is ASCII with one record per line. See the [CI fixture](../test/wait.movie).

1. `zaza-movie 1`
2. `start BOOT ROM BIOS SAVE_TYPE SAVE [rtc=SECONDS]` uses the transcript
   header. BOOT is `bios` or `cartridge`. ROM, BIOS and SAVE are lowercase
   BLAKE3 digests of the corresponding initial bytes. The optional RTC seed
   is in Unix seconds. Verification restores it unless an override conflicts.
3. `frames N` gives the decimal input count. Nominal playback time in seconds
   is `N × 280896 / 16777216`. Count lag frames too. Pauses and discarded
   branches contribute no time.
4. `check 0 HASH` verifies the initial machine state.
5. Each frame has three hex digits. Set bits 0–9 for A, B, Select, Start,
   Right, Left, Up, Down, R and L respectively. Apply the entire mask before
   advancing one frame, starting at frame zero. For example, `011` holds
   Right and A and `000` releases everything.
6. Insert `check K HASH` after every 60 frames and after the last frame,
   once per boundary. HASH is lowercase BLAKE3 of the complete portable
   [save-state encoding](../src/state/codec.zig) using the starting cartridge
   identity. A format change can invalidate hashes. Verification stops at
   the first mismatching check and prints its frame and both records. A
   mismatch at 60 locates a difference within the first 60 frames, without
   identifying the precise input that caused it.

## Headless execution

The same executable can run a complete experiment in one command. Use
`zaza-cli snapshot game.gba 10000 frame.bmp` for an instruction-count snapshot,
or `zaza-cli replay` for
frame-indexed input and optional WAV capture. These commands and `session`
work without opening a window or an audio device. Build with
`zig build cli` to omit Mach and retain the same CLI.

```sh
zig build cli
printf '2 A\n18 none\n' > /tmp/zaza-input.txt
zig-out/bin/zaza-cli replay ../ziggba/zig-out/keydemo.gba 20 /tmp/keydemo.bmp \
  --input-file /tmp/zaza-input.txt
```

For short scripts, use `--input $'2 A\n18 none'` in place of `--input-file`.
A row gives a zero-based frame number and the complete set of held buttons.
Start with all buttons released. Apply frame 0 before running to the first
VBlank, then apply each subsequent frame before running to the next VBlank.
Buttons stay held until a later row replaces the set. Use `none` to release
everything and spaces to hold multiple buttons, such as `12 Right A`.
Names are case-insensitive. Frame numbers must increase, and all rows must
fall within the requested frame count. Blank lines and `#` comments are allowed.

The runner writes a native-resolution image after the requested number of frames.
For `replay`, `replay-session`, and `snapshot`, use a `.png` output path
for PNG. Other extensions keep the default BMP format.
Modes 0 through 5 capture each visible scanline before HBlank DMA. The instruction-count
viewer instead renders the current register and memory values as one image.
Give each run a fresh output path to avoid overwriting a previous capture. The
replay uses emulated time, so its input is independent of host timing or window
focus. To drive the machine from Zig, use `Machine.runFrame(buttons)` with a
complete mask built from `input.Button` values.

## BattleChip Gate

Open **Emulation → Accessories → BattleChip Gate…** in a player with a game loaded. Choose **Connect Empty** to plug in the original Gate before selecting a chip, or choose a chip by name and click **Insert**. **Eject** leaves the Gate connected. To insert the same chip a second time, eject it and let the game see the empty slot first. **Disconnect** frees the link port.

In *Mega Man Battle Network 4*, connect the Gate at the title screen, choose **Operation Battle**, and insert a Navi chip such as **Roll Navi**. Choose **Training** to fight. When the custom gauge has charged, insert an attack chip such as **Cannon**.

Headless sessions accept `battle-chip 0` (connected and empty), `battle-chip 296` (Roll Navi), or `battle-chip off` (disconnected). Desktop recordings and diagnostic bundles replay chip changes. States made with the original Gate connected use v12 and preserve its current transfer. [Chip ID list, one ID per line starting at 1](../src/desktop/battle_chip_names.txt)

### Progress Chip Gate

For *Mega Man Battle Network 5*, open **Emulation → Accessories → Progress Chip Gate…** and choose **Connect Empty** before pressing Start at the title screen. Choose **OPSBATTLE**, then use **Insert** to slot a Navi chip. The picker lists chips for the Progress Gate. Connecting it replaces any Gate already in the link port.

Headless sessions accept `progress-chip 0` to connect empty, `progress-chip 337` to insert ProtoMan Navi, and `progress-chip off` to disconnect. A v13 save state remembers the Progress Gate, chip, and any transfer underway. [Progress chip IDs](../src/desktop/progress_chip_names.txt)

### Beast Link Gate

For *Mega Man Battle Network 6*, open **Emulation → Accessories → Beast Link Gate…** and choose **Connect Empty** at startup. Play from **New Game** or **Continue**. To slot a chip, reopen the picker, choose a battle chip or leveled Navi Data chip by name, and click **Insert**. **Eject** empties the slot. Zaza reads the cartridge header to select the US/European or Japanese Gate handshake.

In a headless session, use `beast-chip 0` to connect, `beast-chip 1` for Cannon, or `beast-chip off` to disconnect. Recordings and v13 save states preserve the Gate selection. [Beast chip IDs](../src/desktop/beast_chip_names.txt)

## BIOS startup

In the library, open **Game Details → Startup**. Enable **Show BIOS startup** to run the firmware’s startup sequence the next time you open that game. The default skips directly to the cartridge. **Choose BIOS…** imports a raw 16 KiB image into Zaza’s data folder and selects it for this game, including its in-game BIOS calls. **Use emibios** restores the bundled firmware. Resume Last Session keeps the BIOS recorded with its checkpoint.

Use `--boot` before the ROM path or the `replay` command to run the BIOS from
its reset vector. Replay frame numbers then include the BIOS startup sequence.
For example, the jsmolka BIOS test reaches its results screen within this run.

```sh
zig-out/bin/zaza-cli --boot replay /path/to/bios.gba 400 /tmp/bios-test.bmp \
  --input '0 none'
```

To select a different BIOS, add `--bios /path/to/bios.bin` before the command.

## Cartridge saves

Zaza detects save hardware from the ROM's save-type signature. To override it for one game, open **Game Details → Battery saves → Save hardware**, choose the chip, and select **Apply**. Open the game again to use that choice. **Resume Last Session** uses the save hardware recorded with the checkpoint. **Auto-detect** clears the override. A patched game has its own setting. Changing the setting never converts a battery save. If its size conflicts with the selected chip, Zaza reports the mismatch.

An explicit launch option takes priority. Use
`--save-type sram`, `flash64`, `flash128`, `eeprom`, `eeprom512`,
`eeprom8k`, or `none` to override detection. The `eeprom` setting infers
capacity from the game's DMA commands or the size of an existing save.

The macOS player automatically loads and saves battery data for cartridges
with save hardware. Files live under
`~/Library/Application Support/Zaza/Saves/` and are named by the BLAKE3 hash
of the ROM bytes. Renaming or moving a ROM keeps its save. A changed ROM
gets a separate file. Cartridges without save hardware skip this storage.

Use `--save /path/to/game.sav` to choose a specific raw save file. Supply
save options before the command or ROM. In the headless CLI, cartridge save
data stays in memory unless you supply `--save`.

```sh
./zig-out/bin/zaza --save /path/to/game.sav /path/to/game.gba
```

Zaza writes changed data after a successful capture or on normal window
exit, and before switching cartridges in the player. The first successfully
opened ROM uses any `--save` and `--save-type` launch options. Later ROMs use
their per-game save hardware setting or automatic detection, and the default save directory. Zaza rejects a
save whose size does not match the cartridge and uses an adjacent `.lock` file
to prevent two Zaza sessions from writing the same save.

## Silent audio testing

Replay captures both square channels, wave RAM, noise, and Direct Sound A and B
as stereo, signed 16-bit PCM at
32,768 Hz. It writes the WAV on the emulated clock without opening an audio
device. Input is optional. Use fresh output paths for each run.

```sh
zig build cli audio-test-rom
zig-out/bin/zaza-cli replay zig-out/roms/direct-sound.gba 1 /tmp/direct-sound.bmp --wav /tmp/direct-sound.wav
```

The test cartridge sends an ascending ramp to the left channel on timer 0
and a descending ramp at half the rate to the right channel on timer 1.
DMA1 and DMA2 refill the respective FIFOs. `zig build test` checks every
captured sample of the first frame, including signed wraparound and refills.
The first frame runs from cartridge startup to VBlank. Later frames span
a full display period. The WAV contains the digital mix before analog output filtering.
The PSG oscillators, length counters, sweep, and envelopes also advance when
a WAV is not being recorded.

## Filtering log output

The CLI and desktop player read log settings from the working directory's
`zaza.ini` at startup. Messages go to stderr, so session stdout remains
available for the agent protocol. For example, keep host warnings and errors,
show guest messages through info, and silence audio backend diagnostics:

```ini
[ports.qt]
logLevel=7
logLevel.gba.debug=15
logLevel.sysaudio=0
```

Values are mGBA-style bit masks. Add 1 for fatal, 2 for error, 4 for warning,
8 for info, and 16 for debug. Zero silences a category. A category setting
replaces the global mask. The mGBA stub (32) and game-error (64) bits are
accepted for config compatibility; Zaza currently emits neither level.

`gba.debug` selects guest messages from the mGBA debug port. Guest fatal
messages are diagnostics and execution continues. Other names match Zig log
scopes, including `mach`, `sysaudio`, and `default` for unscoped messages.
With no settings, guest messages at every level and the host's normal
build-mode diagnostics are visible. Embedders retain their own root
`std_options` and logging policy.

## Nintendo e-Reader

Open the US e-Reader cartridge (PSAE), choose **Scan Card**, and wait for **Scan Dot Code**. On macOS choose **Emulation → Accessories → Scan e-Reader Card…**. On Linux press **F3**. Pick one extracted strip at a time. For multi-strip games, wait for the next prompt and press A to start the scanner again. The firmware identifies the card and checks the data.

- A raw strip contains 1,872 or 2,912 bytes. Extract the individual `.raw` files from any nested ZIPs first.
- A bitmap must be an uncompressed 1-bit Windows BMP with one pixel per dot. Use 635 × 40 or 985 × 40 pixels, or add a two-pixel margin on all sides for 639 × 44 or 989 × 44. Photos and full card artwork need conversion first.
- In a local link window press **F3** to send a strip to the first e-Reader. For Super Mario Advance 4, use the game as Player 1 and the US e-Reader as Player 2. Choose **Communication → To Game Boy Advance** on the reader and **Level Card** in the game.
- In a CLI session enter `scan path/to/strip.raw` on a separate line and advance with `step`. Paths may contain spaces. Stop input recording before scanning. Save states include the current swipe.

Fresh flash includes synthetic camera calibration. Loading an existing battery save replaces it. If an old save lacks calibration, try a separate fresh save and keep the original.

The scanner follows [GBATEK’s register descriptions](https://rust-console.github.io/gbatek-gbaonly/#gba-cart-e-reader-io-ports) and [dot-code format](https://rust-console.github.io/gbatek-gbaonly/#gba-cart-e-reader-dotcode-format). It approximates exposure and swipe timing. The US firmware was tested with the short Aipom strip and both Air Hockey-e strips.

## Headless link sessions

For two separate processes, see [direct peer play](./netplay.md).

Run `zaza-cli link player1.gba player2.gba` with two to four ROM paths in cable order. The CLI runs independent emulators in one process with a shared cable clock. Supply `--save` before `link` for Player 1 and `--save2`, `--save3` or `--save4` after the ROMs for the other stations. Each player needs a distinct file to persist progress. Omitted saves start fresh and disappear at exit.

To branch from one completed in-game save, close the original session and copy the file to two fresh paths. Keep the original as a recovery point. This example uses the same game twice.

```sh
zig-out/bin/zaza-cli --save left.sav link game.gba game.gba --save2 right.sav \
  --spectate --spectator-log cable.ndjson
```

Both [spectator modes](#watching-an-agent-play) show all screens and inputs in cable order on a shared timeline, including after a restore. Use `say` for commentary. The archive can be [published separately](#publishing-and-replaying-a-spectator-session).

Send one command per line on standard input. The separator in a step is a literal pipe. Provide one button group per player. For example, these commands hold Start on Player 1 and A on Player 2 for three frames, then release both and capture the two screens.

```text
step 3 Start | A
step 60 none | none
screen 1 game.png
screen 2 reader.png
quit
```

Use `scan 2 path/to/level.raw` when the second player is ready for a card. The player numbers start at 1. Only `step` advances time. Successful commands report `ok` and the shared frame number. Screenshots require a new filename.

Use `checkpoint` to save all players and the cable together, including any transfer in progress. Use `restore` to return to that frame as often as needed. A new checkpoint replaces the previous one. The checkpoint lasts until the CLI exits. Restoring before the first checkpoint returns `error NoCheckpoint` and leaves the session running.

For example, compare two inputs from the same frame in a two-player session.

```text
checkpoint
step 30 A | none
screen 2 with-a.png
restore
step 30 none | none
screen 2 without-a.png
```

### Reproduce the Super Mario Advance 4 transfer

Use the US Super Mario Advance 4 and US e-Reader ROMs with the bundled BIOS and fresh saves. From the repository root, set `GAME`, `READER`, and `CARD` to absolute paths, using the extracted US Airship’s Revenge raw strip for `CARD`. The [input sequence](../test/ereader-link.txt) drives both players through World-e and saves screenshots in a new temporary directory.

```sh
repo="$PWD"
out="$(mktemp -d)"
ln -s "$CARD" "$out/level.raw"
(cd "$out" && "$repo/zig-out/bin/zaza-cli" link "$GAME" "$READER" < "$repo/test/ereader-link.txt")
echo "$out"
```

Check `return2.png` for “Communication Complete!” on the reader and `accepted1.png` for “Airship’s Revenge” in the game. At frame 4,621, `game1.png` shows Mario on the airship.

### Reproducing the LeafGreen trade

The [optional trade test](../test/leafgreen/trade.py) takes an English USA/Europe Rev 1 ROM and a new output directory. Build with `zig build cli -Doptimize=ReleaseFast` first.

```sh
python3 test/leafgreen/trade.py zig-out/bin/zaza-cli leafgreen.gba zig-out/leafgreen-run
python3 scripts/spectator.py serve zig-out/leafgreen-run/trade.ndjson
```

Use `opening.ndjson` to watch the route from power-on. The [opening inputs](../test/leafgreen/opening.txt) obtain Bulbasaur, deliver Oak’s Parcel, collect the Pokédex, catch Pidgey and save upstairs in Viridian. The [linked inputs](../test/leafgreen/exchange.txt) take two copies into the Cable Club and exchange different party slots. Both copies have the same trainer identity. The game accepted this pairing on the tested cartridge.

The test compares both spectator images to independent captures after the exchange, then reboots both saves and checks the party screens. Player 1 has two level 3 Pidgey and Player 2 has two level 6 Bulbasaur. The test replays recorded decisions and depends on the ROM revision and input timing.

## Desktop netplay

Connect two desktop players on a trusted LAN or VPN. The connection has no
authentication or encryption. Keep the listener off the public Internet.
Both players need matching Zaza builds, BIOS and startup settings, and the
same cartridges in Player 1 and Player 2 order. Each machine runs both GBAs.
**Game saves** defaults to **Temporary** each time you open setup. Both
players must choose the same mode.

| Mode | Starting saves | Where progress goes on exit |
| --- | --- | --- |
| Temporary | Both games start fresh | Discarded |
| Each player keeps their slot | Each computer supplies its local player’s netplay save | Host writes Player 1 and guest writes Player 2 |
| Host keeps both slots | Host supplies both netplay saves | Host writes both slots and guest writes neither |

Persistent modes send the starting cartridge save bytes to the other
computer over the unencrypted connection. Use them only with a trusted
player. A missing slot starts fresh. Single-player and local multiplayer
save files stay separate.

Slots follow the ROM, local profile and player number. Use the same roles
next time to continue. Switching from individual saves to host storage uses
the host’s Player 2 slot, which can differ from the guest’s. The files are
`<ROM hash>.netplay1.sav` and `<ROM hash>.netplay2.sav` in the profile’s
save directory.

Finish saving in the game before closing the window. In persistent modes,
**Save pending** means at least one cartridge has changes awaiting a check.
**Save verified** means both battery images match the verified checkpoint
in memory. Checks normally run about once per second. Closing either window
requests a final check before Zaza writes the selected files on exit.
If that check fails, each computer uses its last verified checkpoint.
Force-quitting can lose the session’s progress.

1. On macOS, choose **File → Netplay…**. On Linux, first open Player 1’s
   game on **both computers**, then press **F1 → Netplay…**.
2. Player 1 selects **Host** and enters the host computer’s private IPv4
   address. Use `127.0.0.1` only when testing on one computer. Share the
   address, TCP port (default 8765) and input delay (default three frames).
3. Choose the same game for both or two different games. On macOS, select
   Player 1’s ROM when prompted. If using different games, select Player 2’s
   ROM on both platforms. Wait for the host window to say it is waiting.
4. Player 2 selects **Join**, enters the same address, port and input delay,
   and uses the same cartridge order. Play starts when the peers agree on
   their initial state. Each window shows and plays audio from its local GBA.

Both players use their mapped controller or the arrow keys, Z/X for A/B,
A/S for L/R, Enter for Start and Delete (macOS) or Backspace (Linux) for
Select. Switching focus releases buttons while play continues.

Either player can press **Space** to pause both systems or resume play.
The request takes effect after the configured input delay. Two simultaneous
presses count as one request. The connection stays active while paused.

To restart both GBAs, pause with **Space**. Press **F5** to request a reset.
The other player presses **F5** to agree. Before both votes arrive, either
player can press **Space** to cancel and resume. Once approved, the reset
takes effect at the next state check. Wait for **Reset complete** and press
**Space** to play. Unsaved progress is lost. In-game saves survive the reset
in all three modes.

The title shows the player number, play status, smoothed round-trip time
(RTT) and stall count. A gap of at least 250 ms between incoming input
packets shows **Stalled**. The count increases when packets resume. RTT
includes transport and scheduling delays. Your selected input delay adds
about 16.74 ms per frame to button response.

If the connection drops during play, leave both windows open. Zaza tries
to reconnect for up to **20 seconds** using the original address and port.
Both games roll back to the latest checkpoint the peers can verify together.
Inputs after that point are lost. Once both titles show **Paused**, either
player can press **Space** to resume.

Close the macOS panel or press Esc on Linux to cancel setup, stop retrying
or leave the session. A normal departure ends play for both players without
a retry countdown. If the connection is already broken, the departure message
may not arrive. The other player can cancel the countdown manually.
See [direct peer play](./netplay.md) for synchronization and recovery details.

## Local link cable

On Linux, open the game for Player 1. Choose F1 → Local Multiplayer and select Link Cable. Choose two, three, or four players. For Multi-Pak play, use the same game for all players or choose a GBA file for each other player. For Single-Pak play, select Single-Pak download from Player 1. Choose Start Link Session.

With `--audio-stats`, Zaza prints the active frame count, mean and peak emulation time, peak draw time, and number of skipped draws when you leave link play. If a frame runs a full frame period late, Zaza can skip one draw to catch up. Each system still runs every emulated frame and Player 1 still supplies audio.

The Linux player pauses your original game and uses the same window for link play. Press Space to pause or resume all players. Press Esc to save the linked games and return to your original session. Use Backspace for Player 1’s Select button. The other keys match the table below.

On macOS, choose **File → New Local Multiplayer Session…**. For Link Cable · Multi-Pak play, select two, three, or four players and choose a ROM for each player in order. You can use the same cartridge for multiple players. Player 1 is at the top left, Player 2 at the top right, and additional players appear on the second row. The window plays Player 1’s audio. Use the game’s multiplayer menu on each screen to connect. Closing the window saves each cartridge and resumes the original player.

| Control | Player 1 | Player 2 | Player 3 | Player 4 |
| --- | --- | --- | --- | --- |
| Up / Left / Down / Right | Arrow keys | T / F / G / H | 8 / 4 / 5 / 6 | Left bracket / Semicolon / Apostrophe / Backslash |
| A / B | Z / X | J / K | C / V | N / M |
| L / R | A / S | P / O | R / W | Comma / Period |
| Start / Select | Return / Delete | I / U | 2 / 1 | Equals / Minus |

Each player has a battery save per ROM in Zaza’s usual Saves folder, named with the ROM hash and a suffix from `.link1.sav` through `.link4.sav`. On first use each slot starts from the ordinary battery save on disk if one exists. Later sessions resume the same player slots.

For **Single-Pak** play on macOS, select **Link Cable · Single-Pak** before choosing the player count. Open the host ROM once.

On both platforms, the other GBAs start with empty cartridge slots, use Player 1’s BIOS selection, and wait for a download. Start the Single-Pak mode from Player 1’s in-game menu. Only Player 1 uses a cartridge save.

For example, in *Kirby: Nightmare in Dream Land*, open a save file, choose **Sub-Games → Bomb Rally → Multiplayer**, and press **A** when the linked systems appear. Wait for the download, then choose the level on Player 1 to begin the round.

## Local Wireless Adapter

Choose **File → New Local Multiplayer Session…** on macOS or **F1 → Local Multiplayer** on Linux. Select **Wireless Adapter · Experimental** and two to four players. Give each player a ROM. Wireless sessions use the [same controls and save slots as cable sessions](#local-link-cable).

For *Classic NES Series – Ice Climber* (USA, Europe), open the same ROM for both players. On both title screens, press L and R together, select **Linked Play**, then press A to confirm the wireless adapter. Choose **1P** on one screen and **2P** on the other. Once both show the two-player title screen, press Start on 1P.

To replay this check with a local cartridge image, run the following from the repository root.

```sh
zig build test -Doptimize=ReleaseFast -Dtest-filter='wireless Ice Climber' -Dwireless-rom="/path/to/Ice Climber.gba"
```

The test uses two in-memory cartridges, sends separate inputs, and checks both screens after 790 frames. It leaves battery files untouched. Wireless Single-Pak downloads, network play and a fifth player are unsupported.

## Display profiles

Open **Zaza → Settings…** (⌘,) to edit the display profile, scaling, filtering, sharpness, and LCD pixel grid together. Choose **Defaults for all games** or **This game**. Each game setting can inherit its displayed default or use a specific value. The player previews display changes immediately, including on a paused frame. You can switch scopes before choosing **Save Changes**. **Cancel** or closing Settings restores the saved display settings. Display, Input, and Audio share the scope selector. With a ROM loaded, open **Overrides** to review its custom values across all three panes. **Use default** clears one override and **Use all defaults** clears them together. Display overrides preview immediately. **Save Changes** keeps the edits. The quick menus change the game override for a setting that has one, or the global default otherwise.

Choose **Settings → Display → Display Profile** to preview the current frame, even while paused. **Raw** is the default. **Original GBA** approximates the reflective screen with muted primaries and lower contrast. **GBA SP (AGS-101)** approximates the backlit screen with brighter whites and deeper blacks. These are visual approximations. Choose **This game** to override the profile or **Use default** to inherit the global choice. Native screenshots and replay hashes use the original framebuffer.

Choose **Settings → Display → LCD Pixel Grid → Light** or **Strong** to darken the gaps between GBA pixels. The grid appears when each GBA pixel spans a whole number of display pixels, starting at 2×. Between those sizes Zaza hides the grid to avoid uneven lines, then restores your chosen strength at the next whole-number scale. Processed screenshots follow the same rule. Choose **Off** for a clean image. To set a different strength for one ROM, open **Settings → Display**, select **This game**, and change **LCD pixel grid**.

Choose **Settings → Display → Sharpness → Light** or **Strong** to increase contrast along sprite, text, and background edges. **Off** is the default. Sharpness applies before scaling, color correction, and the LCD grid. Choose **Settings → Display → This game → Sharpness** to save a different strength for one ROM.

### Affine background resolution

Choose **Settings → Display → Internal Resolution → 2× Affine Backgrounds** to sample rotated or scaled tile backgrounds at twice the native resolution on each axis. In Mario Kart: Super Circuit, for example, the road gains detail while the karts and HUD retain their original pixels. Zaza detects eligible layers as the game draws them. Choose **Settings → Display → This game** to save a different preference for one ROM.

The effect works with nearest-neighbor or bicubic filtering when the game viewport is at least 480×320 backing pixels. MMPX uses its own pixel-art scaling. Native screenshots and video recordings retain the original 240×160 frame.

### Game background

In **Settings → Display**, choose **Defaults for all games** or **This game**, then
select **Choose…** beside **Game background**. Pick a local PNG or JPEG. Resize
the player to see the image in the margins. Zaza centers and crops it to fit
the window. When the game fills the window, the image is hidden.

On macOS, the player previews changes even while paused. On Linux, expand
**Preview paused frame at 2×**. Choose **Save Changes** to keep the image or
**Cancel** to restore the previous setting. **Plain black** hides the image.
**Use default** restores inheritance for one game.

Zaza saves a reference to the file in `zaza.ini` under `background_image`
(the hexadecimal UTF-8 path or `plain`). Keep the file in place. Missing or
unreadable images leave black margins. Use files up to 32 MiB, with at most
8,192 pixels per side and 16,777,216 pixels total. Screenshots, recordings and
replay checksums exclude the background.

### Window scaling

**Settings → Display → Vertical Sync (VSync)** defaults to **On**. Choose **Off** to present frames without waiting for the display refresh. This can reduce input-to-display latency and may produce tearing. Game speed stays the same. Use **Settings → Display → This game** to override the default for one ROM.

Use **View → Graphics Preset** to apply a preset immediately, or choose a scope and preview a preset in **Settings → Display**. **Clean pixels** uses raw colors with no grid or sharpening. **Original handheld** pairs the Original GBA profile with a light grid. **Backlit SP** pairs the GBA SP profile with a light grid and light sharpening. All three use nearest-neighbor filtering and preserve your window scaling. You can adjust the individual effects before choosing **Save Changes**.

Choose **View → Enter Full Screen** or press **Control–Command–F** to play borderless on the current display. Press the shortcut again to return to the previous window size and position. The game keeps its 3:2 aspect ratio and uses the selected integer or fractional scaling mode.

Choose **View → Interface Size** in the player to set the size of the game library, Settings, and the keyboard, cheat, and save-state editors. **100%** is the default. **125%** and **150%** enlarge text and controls together. Dialogs grow to fit the active display’s available space. Newly opened dialogs use the selected size across games and launches.

Enable **Settings → Display → Scaling → Fractional** to fit the 3:2 picture inside the window, including at sizes below 240×160. Nearest-neighbor sampling keeps pixel edges sharp. At fractional sizes, adjacent source pixels can occupy different numbers of screen pixels. Turn the option off for whole-number scaling (the default). Zaza measures the game viewport in backing pixels. On a 2× Retina display, a 720×480-point player has a 1440×960-pixel viewport. When even one GBA frame cannot fit at native resolution, either mode scales it down to keep the game visible. The Mac remembers the choice.

Choose **Settings → Display → Filtering → MMPX (2×)** to refine sprite outlines, corners, and diagonal strokes using colors from the source image. The player magnifies the 240×160 frame to 480×320 once, then uses nearest-neighbor sampling to fit that image to the viewport, including in fullscreen. Below 2× it uses the native frame. Sharpness applies before MMPX. Color profiles and the LCD grid apply afterward, with the grid aligned to the original GBA pixels. Processed PNGs use the same rules. [MMPX paper and reference implementation](https://casual-effects.com/research/McGuire2021PixelArt/index.html)

Enable **Settings → Display → Filtering → Bicubic** for smoother edges when resizing. It works with either scaling mode and all display profiles. Choose **Nearest neighbor** to restore hard pixel edges. The LCD grid has its own independent setting. The preference persists across launches.

## Tilt pad

Yoshi Topsy-Turvy (Yoshi’s Universal Gravitation) and Koro Koro Puzzle open a Tilt Pad beside the macOS player. Drag from the center toward the edge you want to lower. The pad springs back on release. Select **Hold tilt** to keep a slope. Keyboard controls stay in the player while you drag. **Detach** lets you position the panel independently, and **Dock** returns it beside the player. Choose **Emulation → Accessories → Tilt Pad** to hide or reopen it.

An extended gamepad’s right stick controls the same axes, including with the panel hidden. Stick drift near the center is ignored. Headless sessions accept `tilt X Y`, with each axis from −100 to 100. Positive X lowers the right edge and positive Y lowers the bottom edge. Recordings capture the axes used on each changed frame.

If macOS reports motion support for the active controller, the Tilt Pad offers **Controller motion**. Hold the controller in your usual playing position and enable it. Zaza takes the first valid gravity reading as neutral. Lower the right edge or the edge nearest you to tilt right or down. Choose **Set neutral** after changing your grip. The pad previews the tilt sent to the cartridge, and motion keeps working when the pad is hidden. Uncheck **Controller motion** to return to mouse and stick. Disconnecting the controller also returns to those controls.

The [Tilt Garden ZigGBA demo](../test/tilt-garden/garden.zig) reads the cartridge registers directly. Steer the marble into three lanterns and press GBA **A** to start again. With Zig 0.16.0, build it from the Zaza root:

```sh
test/tilt-garden/build-rom.sh /path/to/ZigGBA
```

Open `zig-out/roms/tilt-garden.gba` in the player.

## Solar sensor

In a Boktai game, drag **Emulation → Accessories → Sunlight** from shade (0%) to full sun (100%). The default is 50%. The game reads the new level on its next sensor measurement. Zaza remembers your choice per playable ROM when the menu closes. Save states and rewind checkpoints restore the measurement in progress. Input recordings and diagnostic replays include mid-game changes.

In a headless `session`, send `sunlight 0` through `sunlight 100`, then `step` to let the cartridge sample it. To try the [ZigGBA Solar Meter demo](../test/solar-meter/meter.zig), build it from the Zaza root with Zig 0.16.0 and a ZigGBA checkout:

```sh
test/solar-meter/build-rom.sh /path/to/ZigGBA
```

Open `zig-out/roms/solar-meter.gba` in the player. Its gold bar shows the measured sensor response. The demo uses the Boktai header family and reads the cartridge pins once per frame.

## Cartridge clock

Zaza detects clock-equipped cartridges such as Pokémon Ruby, Sapphire and Emerald. The desktop player initializes a new clock to local time. Its battery-backed calendar then follows elapsed wall time across pauses, fast-forward, and time spent with Zaza closed. Game-written date, weekday, hour mode and time adjustments persist when you quit or switch cartridges. The player stores them beside the battery save in a `.sav.rtc` file (or `clock.json` in the cartridge’s state directory for a cartridge without save memory). Back up that file along with the save.

For a repeatable clock, pass `--rtc-start <Unix seconds>` before the ROM or CLI command. The timestamp represents UTC and advances with emulated cycles. For example, `zaza --rtc-start 1709164800 game.gba` starts at midnight on February 29, 2024. Fixed-time runs leave the desktop battery-clock settings alone. Headless sessions default to midnight on January 1, 2000. Use `--rtc on` for a homebrew or patched ROM without a recognized clock signature, or `--rtc off` to emulate a cartridge without clock hardware.

A desktop recording captures the current clock, then advances it using emulated time for the duration of the recording. Headless session transcripts carry the starting clock seed. Replays and rewind checkpoints restore the serial transaction as well as the calendar.

## Audio channels

Choose **Audio → Mute Channels** to toggle either square channel, Wave, Noise, or Direct Sound A or B. A checkmark means muted. The channel menu edits this game’s mix when it has a mix override and the global mix otherwise. **Mute Audio** controls overall playback independently. Headless WAV captures use the full game mix.

Enable **View → Show Channel Meters** to see the peak level of each routed channel in the lower-left corner of the player. Each bar uses its channel’s own maximum. From left to right the meters show Square 1, Square 2, Wave, Noise, Direct Sound A, and Direct Sound B. Muted channels still show activity in gray. The meters go idle when playback pauses or 4× fast-forward skips audio.

## Cheats

Open **Emulation → Cheats…** while a game is loaded. **Available cheats** lists offline presets for an exact ROM revision. Check a preset and save to enable it. A patched ROM is matched by its resulting bytes. The first catalog includes Pokémon Emerald (USA, Europe).

Under **Custom cheats**, add a name, choose the device format, paste one code per line, and choose **Save changes**. The Enabled checkbox controls the whole named group. Remove and edit actions take effect together when you save. Cancel discards the draft.

For **CodeBreaker**, paste codes in their published order, one <code>XXXXXXXX YYYY</code> per line. Zaza supports byte and halfword writes, bitwise AND and OR, addition, slide writes, literal blocks (super codes), memory comparisons and button conditions. A condition controls the next complete command in its group, including every value of a slide or block. For example, the following group writes 99 to the first EWRAM byte while A and B are held. The address is illustrative and depends on the game.

```text
D0000020 0003
32000000 0063
```

For encrypted CodeBreaker lists, put the type 9 seed before its encrypted lines. The seed applies to subsequent groups in list order, even when its group is unchecked. Game ID codes with a checksum must match the loaded ROM. GameShark and Action Replay master IDs use the four-byte cartridge header code.

For **GameShark / Action Replay v1–2** and **Pro Action Replay v3**, paste two eight-digit hex words per line. Joined sixteen-digit codes also work. Choose the version named by the publisher. Use the **(raw)** option for decrypted codes. If the list includes a master group with a key change, put it first. Each device family keeps its own encryption key.

Both formats support 8-, 16-, and 32-bit RAM writes, comparisons, and instruction hooks. V1–2 also supports address lists and conditional ranges. V3 supports fills, incrementing slides, pointer writes, addition, and IF/ELSE blocks. A master group can also include ROM patches. Paste a v1–2 type 6 line as published. For v3, keep both lines of each numbered patch together. Zaza applies unconditional patches when the enabled group next runs, including v1–2 patches that a physical device can delay until its hook. Disabling the group restores the cartridge bytes on the next frame. The source ROM and save identity stay the same. Recordings capture patch changes automatically.

For codes that say “press the GS/AR button,” open **Settings → Input → Configure Input…**, choose a device, select **Cheat button**, assign an input, and save. It starts unassigned. With the cheat group enabled, hold the binding to run its button writes and release it to stop further writes. Keyboard and controller bindings work together. Input recordings and diagnostic bundles include the sampled cheat button on each frame.

Slowdown and device-disable commands are unsupported. Saving a group with an unsupported command keeps the draft open and identifies its line.

An enabled instruction hook runs the cheats whenever the game reaches that instruction. Without a hook, enabled cheats run before each emulated frame, including frame advance and fast-forward. Later lines take precedence at overlapping addresses. Disabling a code stops future writes; the current RAM value persists until the game changes it. Lists are saved by ROM content hash under `~/Library/Application Support/Zaza/Cheats/`. Desktop recordings include the active writes and changes to them, so CLI replay works independently of your current cheat list.


## Cartridge hardware switches

In the library, open **Game Details → Cartridge hardware** to turn the rumble motor, tilt sensor, gyroscope, or solar sensor on or off. Choose **Apply** and open the game again. Each switch starts at the known default for that cartridge. Overrides are saved per playable ROM image, so a patched game can use different hardware from its base game. Shared replays and resumed sessions restore the hardware captured in their checkpoint.

## Gyroscope

WarioWare: Twisted! has a single-axis gyroscope and a separate rumble motor. Rotate your controller like a steering wheel. Turning clockwise increases the sensor reading. Holding any angle still returns it to neutral. Zaza uses controller motion automatically when macOS reports a rotation-rate sensor. Toggle **Emulation → Accessories → Use Controller Gyroscope** to switch motion off.

Move the right stick horizontally for a variable turn rate, or hold **[** to turn left and **]** to turn right using the keyboard. Assigned gameplay keys take precedence. In a headless session, send `gyro -100` through `gyro 100` to set the turn rate and `gyro 0` to stop. Recordings capture rate changes per frame. Gyroscope cartridges use save-state v11 to preserve a partially read sample.

## Controller rumble

Drill Dozer, WarioWare: Twisted!, and Goodboy Galaxy can drive the active gamepad’s motor when macOS reports haptic support. With the player focused, choose **Emulation → Accessories → Test Rumble** for a quarter-second pulse, even when the game is quiet. The command is disabled for controllers without haptic output.
