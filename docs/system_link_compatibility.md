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
  - an M1 Max MacBook Pro (Wi-Fi and wired);
  - an M4 Pro MacBook Pro (Wi-Fi).

## Results

| Game | Title ID | Mode tested | Players | Result | Tested | Notes |
| --- | --- | --- | --- | --- | --- | --- |
| Halo 3 | 4D5307E6 | Custom Games, Slayer | 2 Macs | Works | Dec 1, 2026 (1.2) | Mac mini and Mac Studio, each hosting in turn; also Mac Studio hosting with the M1 Max joining |
| Halo 3: ODST (Disc 1) | 4D530877 | Firefight | 2 Macs | Works | Dec 1, 2026 (1.2) | Mac mini and Mac Studio, each hosting in turn; also M4 Pro (Wi-Fi) hosting with the Mac Studio joining |
| Halo: Reach | 4D53085B | Custom Game, Slayer | 2 Macs | Works | Dec 1, 2026 (1.2) | Mac Studio and Mac mini, each hosting in turn. The first join attempt works |
| Gears of War | 4D5307D5 | Versus, Gridlock | 2 Macs | Works | Dec 1, 2026 (1.2) | Mac mini and Mac Studio, each hosting in turn; also M1 Max hosting with the M4 Pro (Wi-Fi) joining |
| Gears of War 2 | 4D53082D | Multiplayer, Warzone | 2 Macs | Works | Dec 1, 2026 (1.2) | Mac Studio and M4 Pro (Wi-Fi), each hosting in turn; also Mac Studio hosting with the Mac mini joining |
| Gears of War 3 | 4D5308AB | Versus, Team Deathmatch (Private) | 2 Macs | Works | Dec 1, 2026 (1.2) | Mac mini and Mac Studio, each hosting in turn; also M4 Pro (Wi-Fi) hosting with the M1 Max joining |
| Halo Wars | 4D530808 | System Link, 1v1 on Blood Gulch | 2 Macs | Works | Dec 1, 2026 (1.2) | Mac Studio and M4 Pro (Wi-Fi), each hosting in turn; also M1 Max hosting with the Mac Studio joining. No desync seen |
| Call of Duty 4: Modern Warfare | 415607E6 | Team Deathmatch, Backlot | 2 Macs | Works | Dec 1, 2026 (1.2) | Mac mini and M4 Pro (Wi-Fi), each hosting in turn; also Mac mini hosting with the Mac Studio joining. The joining Mac drops into the match in progress |
| Call of Duty: Modern Warfare 2 | 41560817 | Team Deathmatch, Afghan | 2 Macs | Works | Dec 1, 2026 (1.2) | Mac Studio and M4 Pro (Wi-Fi), each hosting in turn; also Mac mini hosting with the M4 Pro joining. The joining Mac drops into the match in progress |
| Call of Duty: Black Ops | 41560855 | Team Deathmatch, Array | 2 Macs | Works | Dec 1, 2026 (1.2) | Mac mini and Mac Studio, each hosting in turn; also M4 Pro (Wi-Fi) hosting with the Mac mini joining. The host's game shows in the list once its match has started; the joining Mac drops into the match in progress |
| Perfect Dark Zero | 4D5307D3 | Combat Arena, Deathmatch | 2 Macs | Works | Dec 1, 2026 (1.2) | Mac Studio and Mac mini, each hosting in turn; also Mac mini hosting with the M4 Pro (Wi-Fi) joining |
| Forza Motorsport 2 | 4D5307EA | Multiplayer, System Link race | 2 Macs | Partial | Dec 1, 2026 (1.2) | Mac Studio hosting with the Mac mini joining, and M1 Max hosting with the Mac Studio joining. The joining Mac sees the host's race in the list, but joining fails with "Game session is full or no longer available" |
| Shadowrun | 4D5307D6 | Private Match, System Link | 2 Macs | Partial | Dec 1, 2026 (1.2) | The joining Mac gets into the host's lobby, but its Ready option stays greyed out and the host's match starts without it |

### More than two Macs, one Mac, and long matches

- **Three Macs, Halo 3:** twice, both times with the Custom Games lobby
  showing 3 players and the Slayer match starting on all three. Once a Mac
  Studio hosted with a Mac mini and an M4 Pro (Wi-Fi) joining; once a Mac
  mini hosted with a Mac Studio and an M1 Max joining (Dec 1, 2026, 1.2).
- **Two copies on one Mac, Halo 3:** on an M1 Max, the second copy listed
  only the first copy's game (not its own), joined it, and the Slayer match
  started in both (Dec 1, 2026, 1.2).
- **A long match, Halo 3:** a Mac mini and a Mac Studio played one Slayer
  match on Last Resort for 15 minutes (nobody moved, so it ran on until we
  stopped it). Both stayed connected the whole time, with no "connection
  lost" and no slowdown in the traffic between them (Dec 1, 2026, 1.2).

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
  › Local Network, otherwise the Macs can't see each other. When a System
  Link game can't reach the network because this permission is off,
  macXenos shows a notice once per session that names this setting. It only
  checks once a game actually tries the network, so single-player games
  never see it.
- **A game doesn't see its own session.** A Mac no longer hears its own
  System Link announcements, the same as a console, so a game won't list or
  answer itself. Other copies of macXenos, on this Mac or on other Macs,
  still see it.
- **Closer to a console's network rules.** In 1.2 a game that asks for the
  same network option twice (reusing an address) gets the error a console
  gives. None of the games on this page relies on the old behaviour.
- **Wi-Fi: keep the Mac's network address steady.** macXenos reads the Mac's
  address when it starts. If the address changes while you play (some Wi-Fi
  setups hand out a new one every so often, for example with a rotating
  private Wi-Fi address), the other Macs may stop hearing from it or leave
  it out of the match. Restarting macXenos picks up the new address. A
  fixed address for the Mac on your router avoids it.
- **One game at a time on the network.** Two different games that use the
  same network port can confuse each other when both are running on the
  same network, for example Halo 3 and Halo Wars. Play one System Link game
  at a time.
- **A Mac on both Wi-Fi and Ethernet** can show up twice in some games'
  lists (Gears of War, Gears of War 2 and 3). Joining the first entry
  worked.
- **Call of Duty (4, Modern Warfare 2, Black Ops):** the host's game appears
  in the list once its match has started and the map has loaded. If the list
  is empty, press Refresh. The joining Mac joins the match in progress.
- **Real Xbox 360 consoles can't join yet.** A console encrypts its System
  Link traffic in a way macXenos doesn't support yet. This is planned for
  macXenos 1.3.
