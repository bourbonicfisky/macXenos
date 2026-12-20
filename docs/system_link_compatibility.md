# System Link compatibility

System Link lets two or more Macs running macXenos on the same local network
play together, the way Xbox 360 consoles did over a network cable. This page
lists the games we have tested it with and what happened. For how each game
runs on its own, see the [game compatibility list](compatibility.md).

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
| Halo 3 | 4D5307E6 | Custom Games, Slayer | 2 Macs | Works | Dec 1, 2026 (1.2) | Mac mini and Mac Studio, each hosting in turn; also Mac Studio hosting with the M1 Max joining. Re-tested with games kept apart: M1 Max hosting with the Mac Studio joining, and alongside a Halo Wars match on two other Macs (Dec 1, 2026) |
| Halo 3: ODST (Disc 1) | 4D530877 | Firefight | 2 Macs | Works | Dec 1, 2026 (1.2) | Mac mini and Mac Studio, each hosting in turn; also M4 Pro (Wi-Fi) hosting with the Mac Studio joining. Re-tested with games kept apart: Mac Studio hosting with the M4 Pro joining (Dec 1, 2026) |
| Halo: Reach | 4D53085B | Custom Game, Slayer | 2 Macs | Works | Dec 1, 2026 (1.2) | Mac Studio and Mac mini, each hosting in turn. The first join attempt works. Re-tested with games kept apart: Mac Studio hosting with the Mac mini joining, and the reverse (Dec 1, 2026) |
| Gears of War | 4D5307D5 | Versus, Gridlock | 2 Macs | Works | Dec 1, 2026 (1.2) | Mac mini and Mac Studio, each hosting in turn; also M1 Max hosting with the M4 Pro (Wi-Fi) joining. Re-tested with games kept apart: Mac Studio hosting with the M4 Pro joining (the Studio, on Wi-Fi and Ethernet, listed once), and M1 Max hosting with the M4 Pro joining (Dec 1, 2026) |
| Gears of War 2 | 4D53082D | Multiplayer, Warzone | 2 Macs | Works | Dec 1, 2026 (1.2) | Mac Studio and M4 Pro (Wi-Fi), each hosting in turn; also Mac Studio hosting with the Mac mini joining. Re-tested with games kept apart: M1 Max (Wi-Fi and Ethernet) hosting with the Mac mini joining; listed once (Dec 1, 2026) |
| Gears of War 3 | 4D5308AB | Versus, Team Deathmatch (Private) | 2 Macs | Works | Dec 1, 2026 (1.2) | Mac mini and Mac Studio, each hosting in turn; also M4 Pro (Wi-Fi) hosting with the M1 Max joining. Re-tested with games kept apart: M1 Max (Wi-Fi and Ethernet) hosting with the Mac Studio joining; listed once (Dec 1, 2026) |
| Halo Wars | 4D530808 | System Link, 1v1 on Blood Gulch | 2 Macs | Works | Dec 1, 2026 (1.2) | Mac Studio and M4 Pro (Wi-Fi), each hosting in turn; also M1 Max hosting with the Mac Studio joining. No desync seen. Re-tested with games kept apart: Mac Studio hosting with the M1 Max joining, M1 Max hosting with the M4 Pro joining next to a Halo 3 match, and Mac Studio hosting with the M4 Pro joining while a Halo 3 copy browsed (Dec 1, 2026) |
| Call of Duty 4: Modern Warfare | 415607E6 | Team Deathmatch, Backlot | 2 Macs | Works | Dec 1, 2026 (1.2) | Mac mini and M4 Pro (Wi-Fi), each hosting in turn; also Mac mini hosting with the Mac Studio joining. The joining Mac drops into the match in progress. Re-tested with games kept apart: Mac Studio hosting with the Mac mini joining (Dec 1, 2026) |
| Call of Duty: Modern Warfare 2 | 41560817 | Team Deathmatch, Afghan | 2 Macs | Works | Dec 1, 2026 (1.2) | Mac Studio and M4 Pro (Wi-Fi), each hosting in turn; also Mac mini hosting with the M4 Pro joining. The joining Mac drops into the match in progress. Re-tested with games kept apart: M4 Pro hosting with the Mac Studio joining (Dec 1, 2026) |
| Call of Duty: Black Ops | 41560855 | Team Deathmatch, Array | 2 Macs | Works | Dec 1, 2026 (1.2) | Mac mini and Mac Studio, each hosting in turn; also M4 Pro (Wi-Fi) hosting with the Mac mini joining. The host's game shows in the list once its match has started; the joining Mac drops into the match in progress. Re-tested with games kept apart: Mac mini hosting with the M4 Pro joining (Dec 1, 2026) |
| Perfect Dark Zero | 4D5307D3 | Combat Arena, Deathmatch | 2 Macs | Works | Dec 1, 2026 (1.2) | Mac Studio and Mac mini, each hosting in turn; also Mac mini hosting with the M4 Pro (Wi-Fi) joining. Re-tested with games kept apart: M4 Pro hosting with the Mac mini joining (Dec 1, 2026) |
| Left 4 Dead 2 | 454108D4 | Campaign (co-op), Dead Center; also Versus, Survival and Scavenge | 2–4 Macs | Works | Dec 2, 2026 (1.2) | Mac mini and Mac Studio, each hosting the campaign in turn. Four Macs played the campaign together (Mac mini hosting; Mac Studio, M1 Max and M4 Pro joining), and three Macs with the M4 Pro (Wi-Fi) hosting. Versus (M1 Max hosting, Mac mini joining), Survival (Mac Studio hosting, Mac mini joining) and Scavenge (Mac mini hosting, Mac Studio joining) also started on both Macs. Survival after another map in the same session stayed on its loading screen until a 1.2 fix (Dec 4, 2026); it now loads every time |
| Forza Motorsport 2 | 4D5307EA | Multiplayer, System Link race (Tsukuba Short) | 2–3 Macs | Works | Dec 2, 2026 (1.2) | Mac Studio hosting with the M1 Max joining, and Mac mini hosting with the M1 Max joining: both in the lobby, both ready, and the race starts on both with the other car on track. Three Macs: Mac Studio hosting with the Mac mini and the M1 Max joining, all three in the lobby and the race. Before a 1.2 fix (Dec 2) the joining Mac saw the race in the list but joining failed with "Game session is full or no longer available" |
| Shadowrun | 4D5307D6 | Private Match, System Link | 2 Macs | Partial | Dec 2, 2026 (1.2) | The joining Mac gets into the host's lobby, but its Race and Ready options stay greyed out, and when the host launches, the match starts without it (Mac mini hosting with the Mac Studio joining; Mac Studio hosting with the Mac mini or the M1 Max joining). A profile that has never played Shadowrun's training is asked about it when it opens Private Match |
| Far Cry 2 | 55530810 | LAN, Deathmatch on Dirty Work | 2–3 Macs | Works | Dec 2, 2026 (1.2) | Mac Studio and Mac mini, each hosting in turn; also M1 Max hosting with the Mac Studio or the Mac mini joining. Three Macs: Mac mini hosting, Mac Studio and M1 Max joining (see below). Needed a 1.2 fix: before it the joining Mac saw the match but got "Cannot join this match at this time" |
| Project Gotham Racing 3 | 4D5307D1 | Playtime, Play Using System Link, Street Race in Tokyo | 2–3 Macs | Works | Dec 2, 2026 (1.2) | M1 Max and Mac mini, each hosting in turn. Three Macs: Mac Studio hosting, Mac mini and M1 Max joining (see below) |
| Portal 2 | 45410912 | Play Cooperative Game, Play System Link (co-op) | 2 Macs | Works | Dec 2, 2026 (1.2) | Mac mini and M1 Max, each hosting in turn; also M1 Max hosting with the Mac Studio joining. Co-op is for two players |
| Gears of War: Judgment | 4D530A26 | Versus, Private, Team Deathmatch on Gondola | 2 Macs | Works | Dec 2, 2026 (1.2) | Mac mini and M1 Max, each hosting in turn. A profile that has never played Judgment first answers "New to Gears of War?" and a brightness screen |
| Enemy Territory: Quake Wars | 415607DF | System Link, Objective on Area 22 | 2 Macs | Works | Dec 2, 2026 (1.2) | Mac mini and M1 Max, each hosting in turn. Every player presses Ready Up before the host can start |
| Frontlines: Fuel of War | 545107D8 | System Link, Frontlines on Gnaw | 2 Macs | Works | Dec 2, 2026 (1.2) | Mac mini and M1 Max, each hosting in turn. The host's game starts at once; a joining player arrives in the round in progress |
| Crackdown | 4D5307DC | Campaign, Play Now - Co-op, Host/Join System Link Game | 2 Macs | Works | Dec 2, 2026 (1.2) | Mac mini and M1 Max, each hosting in turn; both agents play together in the Agency. Co-op is for two players. Needed a 1.2 fix: before it the host waited forever for the other player |
| Blur | 41560845 | Multiplayer, System Link, Skirmish Racing | 2 Macs | Works | Dec 2, 2026 (1.2) | M1 Max hosting with the Mac mini joining; both raced at Brighton. Tested by hand only (once): our scripted route doesn't get through the game's start-up screens reliably yet |
| Ghost Recon Advanced Warfighter | 555307D5 | Multiplayer, System Link, Team Elimination on Desert Gulch | 2 Macs | Works | Dec 4, 2026 (1.2) | Mac Studio and Mac mini, each hosting in turn: the joining Mac lists the host's game, joins the pregame lobby (2/8 players), and once both are ready the lobby counts down and the match starts on both. System Link is under Multiplayer, which restarts the game into its multiplayer program; then Identity Setup (A to join, A to continue) and the game list, where Y creates a game. The Dec 2 "Doesn't work" came from our test route, which picked Local Play after that restart, not from macXenos |
| Call of Duty 3 | 415607E1 | Multiplayer, System Link, War on Merville | 2 Macs | Works | Dec 5, 2026 (1.2) | Mac Studio hosting with the M4 Pro joining; both in the match, each listed on the other's scoreboard. Tested by hand only (once, one direction). The joining Mac's match list rated the host 5 stars. Under Multiplayer › System Link, Select Players asks for Ready and Play Game before the System Link menu |
| Call of Duty: Modern Warfare 3 | 415608CB | System Link, Team Deathmatch on Seatown | 2 Macs | Works | Dec 5, 2026 (1.2) | Mac Studio hosting with the M4 Pro joining; both on the scoreboard. Tested by hand only (once, one direction). As in Modern Warfare 2, the host's game is listed once its match has started (press Refresh) and the joining Mac drops into the match in progress |
| Call of Duty: Black Ops II | 415608C3 | System Link, Team Deathmatch on Aftermath | 2 Macs | Works | Dec 5, 2026 (1.2) | Mac Studio hosting with the M4 Pro joining; both in the lobby (2 Players), then both in the match and on the scoreboard. Tested by hand only (once, one direction). Unlike Black Ops, the host's lobby is listed before the match starts |
| Halo 3: ODST (Disc 2) | 4D5307E6 | Custom Games, Slayer on Last Resort | 2 Macs | Works | Dec 5, 2026 (1.2) | Disc 2 is Halo 3 Mythic and reports Halo 3's title ID. Mac Studio hosting with the M4 Pro joining: listed, joined the lobby (2 Players), both in the match. Tested by hand; a scripted re-run got the M4 Pro into the lobby, but the Mac Studio dropped off the network as the match started, so it doesn't count |
| Unreal Tournament III | 4D5707DB | Multiplayer, Deathmatch on Arsenal | 2 Macs | Works | Dec 20, 2026 (1.3.2) | Mac mini and M4 Pro (Wi-Fi), each hosting in turn: the joining Mac lists the host's server under Custom Match › Servers once the host has loaded the map, joins, and spawns into the match in progress. No Xbox LIVE sign-in needed (dismiss the offline notice after Multiplayer) |
| Crysis 2 | 454108E3 | Multiplayer | – | Can't test | Dec 2, 2026 (1.2) | Multiplayer asks you to sign in to Xbox LIVE first, so its System Link games can't be reached with an offline profile |
| Full Auto | 534507D5 | Xbox LIVE | – | Can't test | Dec 2, 2026 (1.2) | The only network option asks you to sign in to Xbox LIVE first; Head-to-Head is split-screen on one Mac |
| Halo 4 | 4D530919 | Infinity, War Games | – | Can't test | Dec 2, 2026 (1.2) | War Games needs the multiplayer content from Disc 2 installed first |
| Ridge Racer 6 | 4E4D07D3 | – | – | No System Link | Dec 2, 2026 (1.2) | Online Battle needs Xbox LIVE; Multi Battle is split-screen on one Mac |
| F.E.A.R. | 565507D9 | – | – | No System Link | Dec 2, 2026 (1.2) | The menu has Campaign, Instant Action and Xbox Live only |
| Burnout Revenge | 454107DC | – | – | No System Link | Dec 2, 2026 (1.2) | The menu has World Tour, Xbox LIVE and a split-screen Multiplayer; no System Link option was found |
| Lost Planet: Extreme Condition | 434307D3 | – | – | Can't test | Dec 5, 2026 (1.2) | Online Battle, the menu with its network games, is greyed out with an offline profile and can't be selected |
| FlatOut: Ultimate Carnage | 454D07D2 | – | – | No System Link | Dec 5, 2026 (1.2) | The menu has Xbox LIVE (needs signing in to Xbox LIVE) and Party Mode (players take turns on one Mac); no System Link option |
| Need for Speed: Carbon | 454107EC | – | – | No System Link | Dec 5, 2026 (1.2) | Custom Match and Quick Match need Xbox LIVE ("Cannot connect to Xbox Live!"); no System Link option |

### More than two Macs, one Mac, and long matches

- **Three Macs, Halo 3:** twice, both times with the Custom Games lobby
  showing 3 players and the Slayer match starting on all three. Once a Mac
  Studio hosted with a Mac mini and an M4 Pro (Wi-Fi) joining; once a Mac
  mini hosted with a Mac Studio and an M1 Max joining (Dec 1, 2026, 1.2).
- **Two games at once:** a Halo 3 match (Mac mini hosting, Mac Studio
  joining) and a Halo Wars match (M1 Max hosting, M4 Pro joining) ran on
  the same network at the same time. Both games use the same network
  port; both matches started, and each Mac heard only its own game's
  partner (Dec 1, 2026, 1.2).
- **Three Macs again, games kept apart:** a Mac mini hosted Halo 3 with a
  Mac Studio and an M1 Max joining; 3 players in the lobby and Slayer on
  all three (Dec 1, 2026, 1.2).
- **Four Macs, Left 4 Dead 2:** a Mac mini hosted the Dead Center campaign
  with a Mac Studio, an M1 Max and an M4 Pro (Wi-Fi) joining. All four
  players were in the Campaign Lobby, and each Mac showed the other three
  players' names in the game (no computer-controlled teammates). Three Macs
  also played it, with the M4 Pro hosting and a Mac Studio and an M1 Max
  joining (Dec 2, 2026, 1.2).
- **Three Macs, Far Cry 2:** a Mac mini hosted a Deathmatch with a Mac
  Studio and an M1 Max joining; the match lobby listed all three players
  and the match on Dirty Work started on all three, with a 3-player
  scoreboard (Dec 2, 2026, 1.2).
- **Three Macs, Project Gotham Racing 3:** a Mac Studio hosted a Street
  Race with a Mac mini and an M1 Max joining; the lobby listed all three
  and the race in Tokyo started on all three (Dec 2, 2026, 1.2).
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
- **Can't test:** the game has System Link, but it can't be reached
  without Xbox LIVE or extra content; the notes say what.
- **No System Link:** the game has no System Link option.

## Things to know

- **Same macXenos version on every Mac.** Copies of macXenos tell each other
  which System Link version they use. If they differ, you get a notice when a
  game joins, asking you to update both. By default the game still tries to
  connect. Copies from before the change that keeps games apart (below) can't
  play with this version at all: the games don't see each other, and the
  newer copy shows a notice saying the two versions can't play together.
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
- **When the Mac's network address changes.** Some Wi-Fi setups hand out a
  new address every so often (for example with a rotating private Wi-Fi
  address). macXenos notices within a second or two, tells the other Macs
  it knows, and uses the new address for the next game you host or join;
  no restart needed. A match already running when the address changes may
  drop. The same happens when the network goes away and comes back. A fixed
  address for the Mac on your router avoids the interruption.
- **Several games on one network.** Different System Link games can run on
  the same network at the same time, for example a Halo 3 match on two Macs
  and a Halo Wars match on two others. Each copy of macXenos passes only its
  own game's traffic to the game, the way consoles keep games apart.
- **A Mac on both Wi-Fi and Ethernet** shows up once in game lists, like
  any other Mac.
- **Call of Duty (4, Modern Warfare 2, Modern Warfare 3, Black Ops):** the
  host's game appears in the list once its match has started and the map has
  loaded. Black Ops II lists the host's lobby before the match. If the list
  is empty, press Refresh. The joining Mac joins the match in progress.
- **Left 4 Dead 2:** System Link games are under Play Campaign (or Play
  Versus, Play Survival, Play Scavenge) › Play With Friends. That screen lists
  the System Link lobbies on your network and updates on its own; press X
  to create a new lobby instead. A lobby holds 4 players (8 in Versus and
  Scavenge), and computer-controlled teammates fill any empty places. Only
  the lobby leader can start the game.
- **Forza Motorsport 2:** System Link races are under Multiplayer › System
  Link › System Link Game. The host presses Y to create a match; a joining
  Mac presses X (Search Again) until the host's race is listed, joins it,
  then picks its class and car. The host's lobby shows "NO CAR!" for a
  player still choosing. The race starts when every player has toggled
  Ready.
- **Real Xbox 360 consoles can't join yet.** A console encrypts its System
  Link traffic in a way macXenos doesn't support yet. This is planned for
  macXenos 1.3.
