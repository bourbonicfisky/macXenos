# Built-in game patches

Game-code patches that ship with macXenos, for bugs in a title's own code that
the emulator cannot reasonably fix (for example a race the console's timing
almost never exposes). Each file uses the standard Xenia patch format
(`<title id> - <title name>.patch.toml`, keyed to the executable's module
hash, one or more `[[patch]]` entries with `is_enabled`).

How they load (`src/xenia/patcher/patch_db.cc`):

- The build copies this folder beside the binary as `game_patches/`; the app
  bundle carries it as `Contents/Resources/game_patches/`.
- They load before the storage root's `patches/` folder. A user file with the
  same file name replaces the built-in one, so a user can turn a shipped patch
  off (`is_enabled = false`) or change it.
- `--apply_patches=false` disables all patches.

Rules for adding one:

- Prefer an emulator fix or a per-title config (`docs/game_configs`) when the
  cause is the emulator. A patch here is for a defect in the game's code.
- Start the file with a comment: what fails, the guest addresses involved, why
  the patch is correct, how often it failed before and after, and where the
  evidence is.
- Enable it by default only after cold-boot runs show the failure gone.

| Title | Patch | Why |
|---|---|---|
| NBA Ballers: Chosen One (4D5707DA) | Fix lost I/O wakeup | Boot hang on LOADING (~30% of boots): the I/O worker clears its ready flag without rechecking the queue. 2026-11-01. |
| Blitz: The League (4D5707D4) | Fix mutex owner race | No frame ever presented (most boots): the mutex unlock clears its owner after RtlLeaveCriticalSection, so a thread that takes the lock in between never leaves it. 2026-11-22. |
| Samurai Shodown II (584108D0) | Fix music cue null race | Crash at the blue story screen after the character select (1 boot in 2 to 4): the per-frame music-cue update reloads the cue pointer after XACT3DApply without a null check, and XACT clears it when it destroys a stopped cue. 2026-11-22. |
| Samurai Shodown II (584108D0) | Serialise music cue use with XACT's engine lock | Hang at the same screen (1 boot in 6 with the null fix): the cue is destroyed between the update's load of the pointer and XACT's lock. Runs the update (8217CAF0) and the music player (8217CCC0) under the engine's critical section via a code-cave wrapper. 2026-11-22. |
| Command & Conquer 3: Tiberium Wars (4541080E) | Fix stream open race | Crash ~5-10 s into Boot Camp (most boots): the first streamed file's init counts an asynchronous open that has already completed as a failure, and the cleanup destroys the delete-on-close stream twice, corrupting the heap. 2026-11-23. |
| Darksiders II (54510896) | Keep the adaptive 30 fps vsync after loading screens | Gameplay uncapped (never vsynced) on some boots instead of the game's adaptive 30 fps: GetVSyncMode reads the adaptive mode back as "off" right after one frame over 35 ms, and a loading screen restores that. 2026-11-23. |
| Battlefield 3 (45410950) | Fix job queue pop writing a job it did not claim | Freeze on the last frame at a checkpoint reload (guest crash, lr 83A86930; 7 of 8 runs at 2x on the M1 Max): the job queue pop copies the slot's mask byte into the job before the compare-and-swap that claims it, so a worker that loses the race writes a foreign mask into a live job; a job meant for JobManager5 then runs on another worker without its scratch allocator. The store now happens only after a successful claim. 2026-11-29. |
| Battlefield 3 (45410950) | Fix freeze when a command buffer is reused in consecutive frames | Freeze at a loading screen or right after a checkpoint reload with `WAIT_REG_MEM stuck` on 1F9BA0xx: D3D's command buffer Begin (82FD6618) cleared the buffer's run/ended flags before waiting for its previous use, so when two consecutive frames use the same buffer and the second Begin overtakes the first frame's record job, End skips the token release and the GPU waits forever. The flags are now cleared after the wait. 2026-11-29. |
