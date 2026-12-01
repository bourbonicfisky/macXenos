# System Link compatibility

System Link lets two or more Macs running macXenos on the same local network
play together, the way Xbox 360 consoles did over a network cable. This page
lists the games we have tested it with and what happened.

## How these games are tested

- **Separate Macs.** Each test links two or more different Macs on our home
  network, because that is how people play. Running two copies on one Mac
  also works, but we only use it as a quick extra check.
- **Both directions.** Each Mac takes a turn hosting the game, and the other
  finds it in the game's System Link list and joins.
- **Scripted.** A recorded controller route drives both Macs. A game counts as
  working when both Macs reach the same lobby and the match starts on both.
- **Macs used:**
  - an M4 Mac mini and an M5 Max Mac Studio (wired);
  - an M1 Max MacBook Pro;
  - an M4 Pro MacBook Pro (Wi-Fi).

## Results

| Game | Title ID | Mode tested | Players | Result | Tested | Notes |
| --- | --- | --- | --- | --- | --- | --- |
| Halo 3 | 4D5307E6 | Custom Games, Slayer | 2 Macs | Works | Dec 1, 2026 (1.2 dev) | Mac mini and Mac Studio, each hosting in turn; also M1 Max and Mac Studio |
| Halo 3: ODST (Disc 1) | 4D530877 | Firefight | 2 Macs | Works | Dec 1, 2026 (1.2 dev) | Mac mini and Mac Studio, each hosting in turn |
| Halo: Reach | 4D53085B | Custom Game, Slayer | 2 Macs | Works | Dec 1, 2026 (1.2 dev) | Before 1.2 the first join was always refused and a retry worked; fixed in 1.2 |
| Gears of War | 4D5307D5 | Versus, Gridlock | 2 Macs | Works | Dec 1, 2026 (1.2 dev) | Mac mini and Mac Studio, each hosting in turn |

**Result key:**
- **Works:** both Macs reached the lobby and the match started.
- **Partial:** it connects, but something goes wrong; the notes say what.
- **Doesn't work:** the Macs can't find or join each other.

## Things to know

- **Same macXenos version on every Mac.** Copies of macXenos tell each other
  which System Link version they use. If they differ, you get a notice when a
  game joins, asking you to update both. By default the game still tries to
  connect.
- **Local Network permission.** macOS asks the first time macXenos uses the
  network. If you said no, turn it on in System Settings › Privacy & Security
  › Local Network, otherwise the Macs can't see each other.
- **Real Xbox 360 consoles can't join yet.** A console encrypts its System
  Link traffic in a way macXenos doesn't support yet. This is planned for
  macXenos 1.3.
