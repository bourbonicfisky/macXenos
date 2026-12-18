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
| Fable III (4D5308D6) | Finish a camera released before its timer | Black-screen hang loading after the Prince/Princess choice (9 of 11 boots on the M5 Max): the camera update destroys a released camera's world, then keeps the camera alive until its timed release, and the next frame renders it with the destroyed world and deadlocks the 3D Engine thread. It needs the load to finish before that timer, which a console reading the disc presumably never does. 2026-11-28. |
| Darksiders II (54510896) | Keep the adaptive 30 fps vsync after loading screens | Gameplay uncapped (never vsynced) on some boots instead of the game's adaptive 30 fps: GetVSyncMode reads the adaptive mode back as "off" right after one frame over 35 ms, and a loading screen restores that. 2026-11-23. |
| Captain America: Super Soldier (53450858) | Fix read completion order | Crash or no picture early in boot (about one boot in four on the M4 mini): the game's I/O worker stores a read's status before its byte count, and the main thread, polling with GetOverlappedResult, can take the count as 0 and re-read the wrong part of DIR.BIN. Stores the count first; the game config orders the poll's loads. 2026-11-29. |
| Thrillville: Off the Rails (4C4107D6) | Fix stream request start race | No picture ever (most boots): the stream I/O worker and the main thread both start the same queued stream request, and the loser hits the game's assert (DbgBreakPoint), which ends the process. The worker now leaves request starts to the main thread, as the game already does while the main thread waits on a stream. 2026-11-29. |
| Halo: Reach (4D53085B) | Fix campaign start black screen (transition effect livelock) | Black screen at 13 draws/frame after SELECT DIFFICULTY -> Normal (14 of 15 boots on the M5 Max; 12 of 14 on the M1 Max with --time_scalar=0.5): the lobby start gate stops the screen-transition effect but reports it active for one more frame, and the loading-screen controller restarts it in between, every frame. 2026-11-29. |
| Hannah Montana: The Movie (425607E9) | Fix render frame index race | Render-thread crash at 821BA5B4 or a command-processor hang on garbage (`INDIRECT RINGBUFFER: Failed`), ~1 boot in 14: the render thread releases the frame mutex before it stores the new frame index, so the main thread can record into the command buffer being run. 2026-11-29. |
| FIFA 07 (454107EF) | Keep DDS texture jobs bound to their shared texture | Process ended loading a Kick-Off match (about half of the loads): the shared character environment maps were created again for each texture job that bound after the previous one had run (up to 58 copies of 1.1 MB) and the guest ran out of physical memory. Jobs now stay bound until they unload, so the maps are created once. 2026-11-29. |
| Battlefield 3 (45410950) | Fix job queue pop writing a job it did not claim | Freeze on the last frame at a checkpoint reload (guest crash, lr 83A86930; 7 of 8 runs at 2x on the M1 Max): the job queue pop copies the slot's mask byte into the job before the compare-and-swap that claims it, so a worker that loses the race writes a foreign mask into a live job; a job meant for JobManager5 then runs on another worker without its scratch allocator. The store now happens only after a successful claim. 2026-11-29. |
| Kung Fu Panda demo (4156881B, Family Games demo disc) | Fix render job wait | Crash in the demo intro (1 of 7 runs on the M4 mini): the frame builder waits for the previous render job by reading the job group's running count, then its queued count; a worker taking the job between the two loads makes both read 0, the builder re-initialises the arena the job is drawing and the job calls a null pointer. Reads queued first; the game config orders the wait's loads. 2026-11-30. |
| Battlefield 3 (45410950) | Fix freeze when a command buffer is reused in consecutive frames | Freeze at a loading screen or right after a checkpoint reload with `WAIT_REG_MEM stuck` on 1F9BA0xx: D3D's command buffer Begin (82FD6618) cleared the buffer's run/ended flags before waiting for its previous use, so when two consecutive frames use the same buffer and the second Begin overtakes the first frame's record job, End skips the token release and the GPU waits forever. The flags are now cleared after the wait. 2026-11-29. |
| Marvel vs. Capcom 2 (58410976) | Fix boot hang when loader queue shuts down | Boot hang on the first screen (~50% of cold boots on Apple Silicon): `QueueShutdown` (823A70D8) closes the loader queue semaphore before joining the loader thread, and `SemWait` (82309638) loops forever when `WaitForSingleObject` returns `WAIT_FAILED` (-1) on the closed handle. Replaces the `beq` retry at 8230965C with `nop` so `Dequeue` sees `q->closed == 1` and exits. 2026-12-09. |
| Tiger Woods PGA TOUR 12 (4541094D) | Pace the audio wait loops at the end of a hole | Crash between holes (`Code fetch fault`, lr 828153E0; #38): the 250 ms end-of-hole audio stream wait loops (`83009140`, `83009288`) spin at ~6 us/pass on Apple Silicon without sleeping, queueing `0x4C0` bytes/pass into an unchecked 256 KB command queue drained once per 5.33 ms audio frame and overflowing into the effect chain manager. Redirects `830091FC`/`83009344` through a stub at `830A3AC0` that calls `SleepEx(1, 0)` each pass (contributed by ravenDS). 2026-12-09. |
| Need for Speed: The Run (4541094A) | Fix command-buffer reuse, job queue pop, and async light-job hangs | `WAIT_REG_MEM` freeze during the opening race or on the Sam Harper loading screen (#53): Frostbite 2's D3D Begin (`82DE5F78`) clears run/ended flags before the fence wait, JobManager pop (`82DB929C`) stores the slot mask before the CAS claim, and async light jobs (`83962FFC`/`8396CB9C`/`8396CDC0`) drop End tokens across scene transitions. Applies the two Battlefield 3 Frostbite 2 fixes and selects the built-in non-async light path (contributed by StannyGr). 2026-12-18. |
