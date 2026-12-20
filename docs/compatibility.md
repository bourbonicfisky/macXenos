# Game compatibility

> **2x and 3x:** every game in this list should work at 2x and 3x resolution. To see how demanding each game is on each Mac at those scales, see the [2x and 3x benchmarks](scaling.md).

> **Multiplayer:** for games played together between Macs on a local network, see the [System Link compatibility list](system_link_compatibility.md).

These are the games macXenos is tested with regularly: 407 of them, plus the
349 Xbox Live Arcade games further down. Each one is started automatically,
played to the point shown with a scripted controller, and measured. The four
columns are five Apple Silicon Macs: a base M4 Mac mini, an M4 Pro MacBook Pro, an M1 Max
MacBook Pro with 32 GB, an M5 Max Mac Studio, and an M6 Mac mini (32 GB), all at the original
resolution (1x) with the Metal renderer (Intel Mac results from a 2019 Mac Pro with an AMD RX 6900 XT are listed separately below). A dash means that Mac hasn't measured
the game yet.

### Which build each figure comes from

Games are re-tested build by build and Mac by Mac, so one row can hold
figures from different builds. The small letter after each figure names the
build it was measured with:

| Key | Build | Tested |
| --- | --- | --- |
| **k** | macXenos 1.3.1 (release/1.3 4022bb74b) | December 18–20, 2026 |
| **j** | macXenos 1.3 (release/1.3 642f09fdf, final tag 12e1092dd) | December 18–19, 2026 |
| **i** | macXenos 1.2.2 (build 202612110850, release/1.2.2 f0719d656) | December 11, 2026 |
| **h** | macXenos 1.2 (release/1.2 99525222e) | December 8, 2026 |
| **g** | macXenos 1.2 development build (release/1.2 c191ee435) | December 3–4, 2026 |
| **f** | macXenos 1.2 development build (release/1.2 0ace2a73d) | November 29, 2026 |
| **a** | macXenos 1.1 (build 202611252154) | November 25, 2026 |
| **b** | macXenos 1.1-rc2 (build 202611250825) | November 25, 2026 |
| **c** | macXenos 1.1 development builds | November 21–24, 2026 |
| **d** | macXenos 1.0.1-rc2 (build 202611152108), the figures published with 1.0.1 and 1.0.2 | November 15–16, 2026 |
| **e** | earlier 1.0.x builds | November 2–15, 2026 |

A figure keeps its letter until a newer build measures that game on that Mac
again; new builds are added to the top of the key.

**"Test reaches" is only how far the automated test goes, not how far the
game can be played.** Each test plays the opening of the game with a scripted
controller, stops at the point shown, and measures that scene. What happens
later in the game isn't covered: it may play to the end, or it may have
problems the test never gets to.

The frame rate is what the game ran at during the test. Xbox 360 games were
built to run at a fixed frame rate, almost always 30 or 60 frames per second,
and the game itself holds to that limit. On the console a game set to 30 never
goes above 30, however fast the hardware is, and macXenos runs each game at the
rate it was designed for. So 30 or 60 in the table means the game is running at
full speed, and a reading a frame or two either side of those numbers is the
same thing. A faster Mac does not raise the limit; it only helps a game that
falls below it. The M1 Max, an older chip, falls below the limit in a few
demanding games that the M4 Macs run at full speed, such as NBA 2K11. Many games also tie their timing to the frame rate, so running
them faster than intended would speed up the game itself rather than make it
smoother.

| Game | Test reaches | M4 mini | M4 Pro | M1 Max | M5 Max | M6 | Notes |
| --- | --- | ---: | ---: | ---: | ---: | ---: | --- |
| 007 Legends | Opening level | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>j</sup> |  |
| 007: Blood Stone | Athens harbour, in the speedboat | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| 007: Quantum of Solace | First level | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>j</sup> |  |
| 2006 FIFA World Cup Germany | Play Now, USA v Mexico | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> | Green and black streaks cross the stadium during the walk-out; play is clean |
| 2010 FIFA World Cup South Africa | Quick Match, USA v Mexico, CPU vs CPU | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| 2014 FIFA World Cup Brazil | Kick Off, Brazil v Argentina at the Maracanã | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> | Runs 30 when the test ends on a Brazil set piece waiting for the player; open play holds 60 |
| 50 Cent: Blood on the Sand | Mission 1, the opening street | 114 <sup>h</sup> | 193 <sup>h</sup> | 121 <sup>h</sup> | 201 <sup>h</sup> | 236 <sup>j</sup> | Doesn't cap its own frame rate (see below) |
| Ace Combat 6: Fires of Liberation | Mission 1, the take-off sequence | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Ace Combat: Assault Horizon | Mission 1, over Miami | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>j</sup> |  |
| Adventure Time: Explore the Dungeon Because I Don't Know! | New game, the Candy Kingdom hub | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Adventure Time: Finn & Jake Investigations | The tutorial prompt in the treehouse | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| AFL Live | Single match, CPU vs CPU at the MCG | 136 <sup>k</sup> | 136 <sup>a</sup> | 93 <sup>a</sup> | 134 <sup>b</sup> | 205 <sup>k</sup> | Doesn't cap its own frame rate (see below) |
| AFL Live 2 | Single match, CPU vs CPU (random teams and venue) | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Afro Samurai | Village tutorial fight | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Alan Wake | Opening nightmare on the mountain road | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>j</sup> |  |
| Army of Two | Mission 1, the Somalia training camp | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>i</sup> | – | 30 <sup>k</sup> |  |
| Army of Two: The Devil's Cartel | The training hangar after the opening cutscenes | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>i</sup> | – | 30 <sup>k</sup> | Fixed in 1.2.2: the checkerboard of shuffled tiles and the green and purple false colour |
| Assassin's Creed | The Animus tutorial crowd | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>i</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Assassin's Creed: Brotherhood | Ezio's first control, the Vault under the Vatican | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>i</sup> | – | 30 <sup>k</sup> |  |
| Assassin's Creed II | Story mode opening | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>i</sup> | 30 <sup>d</sup> | 30 <sup>j</sup> |  |
| Assassin's Creed III | Opening, Desmond at the cave entrance | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | 60 <sup>a</sup> | 60 <sup>j</sup> | This scene runs at 60 |
| Assassin's Creed: Revelations | Story mode, Animus Island after the recap | 30 <sup>i</sup> | 30 <sup>k</sup> | 30 <sup>k</sup> | – | 30 <sup>k</sup> |  |
| Assassin's Creed: Rogue | New game, the North Atlantic forest intro | 60 <sup>i</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | – | 60 <sup>k</sup> | This scene runs at 60 |
| Banjo-Kazooie: Nuts & Bolts | Spiral Mountain | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>i</sup> | 30 <sup>d</sup> | 30 <sup>j</sup> | Occasionally freezes at the boot logo or after the menu loads |
| Batman: Arkham Asylum | Intensive Treatment, escorting the Joker | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>j</sup> | 30 <sup>d</sup> | 30 <sup>j</sup> |  |
| Batman: Arkham Origins | Blackgate rooftop | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>i</sup> | 30 <sup>a</sup> | 30 <sup>j</sup> |  |
| Battlefield 3 | Semper Fidelis, the pause menu over the train fight | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> | Tested on Easy, ending on the pause menu because the idle player dies quickly |
| Battlefield: Bad Company | First level | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>b</sup> | 30 <sup>k</sup> |  |
| Bayonetta | Prologue, the clock tower fight | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Beautiful Katamari | Rolling practice | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Bionic Commando | First level | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| BioShock | The plane crash, first control | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| BioShock 2 | Adonis Luxury Resort | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>j</sup> |  |
| Birds of Steel | Takeoff tutorial, the fighter on the island airstrip | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Black College Football: The Xperience | Play Now, the opening coin toss | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Blades of Time | Chapter 1, the first fight on the stone stairs | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Bladestorm: The Hundred Years' War | New game, character creation in the tavern | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| BlazBlue: Calamity Trigger | Training, Ragna vs the training dummy | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| BlazBlue: Continuum Shift Extend | Training, Ragna vs the training dummy | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Blazing Angels 2: Secret Missions of WWII | Campaign mission 1, the Spitfire on the airshow runway | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Blazing Angels: Squadrons of WWII | Campaign mission 1, the biplane on the airfield | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Blitz: The League | Quick Play, the pause menu over the line of scrimmage | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Blitz: The League II | Pause menu over the opening kickoff | 59 <sup>k</sup> | 59 <sup>a</sup> | 40 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> | Can stop during start-up (rare). Not measured on the M4 Macs: their tests don't reach this scene |
| Blood Bowl | One-off match, the kick-off on the pitch | 135 <sup>k</sup> | 137 <sup>a</sup> | 100 <sup>h</sup> | 145 <sup>h</sup> | 178 <sup>k</sup> | Doesn't cap its own frame rate (see below) |
| Blood Drive | Tournament, the first event among the zombies | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Bloodbath | Training, a free-for-all against bots | 28 <sup>k</sup> | 28 <sup>a</sup> | 27 <sup>k</sup> | 28 <sup>a</sup> | 30 <sup>k</sup> |  |
| Blue Dragon | Shu on the village path after the opening | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Blur | Career, the first race at the Barcelona Oval | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Brothers in Arms: Hell's Highway | First chapter, the hospital | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>j</sup> |  |
| Bully: Scholarship Edition | Bullworth campus entrance | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>i</sup> | 60 <sup>a</sup> | 60 <sup>j</sup> |  |
| Burnout Paradise | Driving in Paradise City | 60 <sup>i</sup> | 58 <sup>a</sup> | 57 <sup>i</sup> | 60 <sup>i</sup> | 60 <sup>j</sup> |  |
| Burnout Revenge | First World Tour event | 60 <sup>k</sup> | 60 <sup>a</sup> | 58 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>j</sup> |  |
| Cabela's Big Game Hunter 2010 | First hunt, the forest trail | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Call of Duty 2 | First mission | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>i</sup> | 60 <sup>d</sup> | 60 <sup>j</sup> |  |
| Call of Duty 3 | Saint-Lô, the training yard | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Call of Duty 4: Modern Warfare | First mission, the hangar | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>i</sup> | 60 <sup>a</sup> | 60 <sup>j</sup> |  |
| Call of Duty: Black Ops | Operation 40, the bar in Havana | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Call of Duty: Black Ops II | First mission, Pyrrhic Victory | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> | The main menu background sometimes renders almost white |
| Call of Duty: Ghosts | Local play, Team Deathmatch on Prison Break | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>i</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> | Needs a profile that has played the game once (its brightness and margin screens done) |
| Call of Duty: Modern Warfare 2 | First mission, the shooting range | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>b</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Call of Duty: Modern Warfare 3 | First mission, Black Tuesday | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Call of Juarez: Bound in Blood | Chapter 1, the trenches | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Capcom Digital Collection | 1942: Joint Strike, mission 1, picked from the launcher | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> | Tested as the trial of 1942: Joint Strike |
| Captain America: Super Soldier | The trench at first control | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> | A built-in game patch fixes a start-up race in the game's own file loading (it could crash or stay on a black screen while starting, most often on the M4 mini) |
| Carrier Command: Gaea Mission | Campaign, first control at the crash site | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Cartoon Network: Punch Time Explosion XL | Story mode, the first level | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Champion Jockey: G1 Jockey & Gallop Racer | Free Race, Greenfield 3200 m | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Chaotic: Shadow Warriors | Story mode, first control in the Forest of Life | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Chikyuu Boueigun 4 (Earth Defense Force 4, Japan) | Mission 1, the city street as the giant ants advance | 60 <sup>k</sup> | 42 <sup>a</sup> | 40 <sup>k</sup> | 45 <sup>a</sup> | 60 <sup>k</sup> | Runs below its 60 limit in this scene, which draws far more than most |
| Child of Eden | Stage 1, the Player Life tutorial card over the paused tunnel | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>b</sup> | 60 <sup>k</sup> |  |
| Chromehounds | First training sortie | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| The Chronicles of Narnia: Prince Caspian | Level 1, Defend Cair Paravel | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>b</sup> | 30 <sup>k</sup> | Tested without saving: the game's save step still loops |
| The Chronicles of Riddick: Assault on Dark Athena | Butcher Bay, the cell block | 30 <sup>a</sup> | 30 <sup>b</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Civil War: A Nation Divided | Fredericksburg, first control before the bridge | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Clash of the Titans: The Videogame | First control on the beach | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Clive Barker's Jericho | Opening scene in the transport | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Command & Conquer: Red Alert 3 | Tutorial, the first training map | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Conan | Chapter 1, first control in the temple hall | 30 <sup>k</sup> | 30 <sup>a</sup> | 24 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Condemned: Criminal Origins | First control in the opening alley | 44 <sup>k</sup> | 43 <sup>a</sup> | 44 <sup>a</sup> | 44 <sup>b</sup> | 44 <sup>k</sup> | Runs at about 44 everywhere, menus included, instead of 30 or 60 |
| Conflict: Denied Ops | Campaign, first control at the monastery | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>b</sup> | 30 <sup>k</sup> |  |
| The Conveni 200X | Scenario 1, the store placement map | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>b</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> | Japanese release |
| Crackdown | Campaign, first control in the Agency hangar | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>b</sup> | 30 <sup>k</sup> | Runs a little under its 30 limit |
| Crackdown 2 | The training room after the opening movie | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Crash Time 4: The Syndicate | Career, the first patrol in the city | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Crash Time 5: Undercover | Career, the first mission on an Alpine pass | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>b</sup> | 30 <sup>k</sup> |  |
| Crash Time: Autobahn Pursuit | The Cases, the first chase | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Crash: Mind over Mutant | First control in Crash's house | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>k</sup> | – | 30 <sup>k</sup> |  |
| Create | The first-run tutorial stage | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Cross Channel: In Memory of All People | New game, the first story line | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> | Japanese release |
| Crysis 2 | First mission | 31 <sup>i</sup> | 31 <sup>k</sup> | 31 <sup>i</sup> | 31 <sup>i</sup> | 31 <sup>j</sup> |  |
| Crysis 3 | First mission, inside the Liberty Dome | 31 <sup>k</sup> | 31 <sup>a</sup> | 31 <sup>i</sup> | 31 <sup>a</sup> | 31 <sup>k</sup> |  |
| CSI: Deadly Intent | Case 1, the first conversation at the crime scene | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| CSI: Fatal Conspiracy | Episode 1, the first crime scene | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Dante's Inferno | First control in the Citadel of Acre | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Dark | First control in the night club | 91 <sup>k</sup> | 184 <sup>a</sup> | 106 <sup>k</sup> | 323 <sup>a</sup> | 159 <sup>k</sup> | Doesn't cap its own frame rate (see below). The club scene renders almost black |
| Dark Messiah of Might and Magic: Elements | Prologue, first control on the canyon ledge | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>b</sup> | 30 <sup>k</sup> |  |
| Dark Sector | First control on the Lasria rooftop | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Dark Souls | Undead Asylum | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>i</sup> | – | – |  |
| Dark Souls II | Things Betwixt, the first glade | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>i</sup> | 60 <sup>b</sup> | 60 <sup>j</sup> |  |
| Darkest of Days | Little Bighorn, first control on the hillside | 153 <sup>k</sup> | 233 <sup>a</sup> | 126 <sup>h</sup> | 182 <sup>h</sup> | 272 <sup>k</sup> | Doesn't cap its own frame rate (see below) |
| The Darkness | The opening car ride, the tunnel chase | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>h</sup> | 30 <sup>h</sup> | 30 <sup>k</sup> | Fixed in 1.2: in 1.1 it could stay on a white screen at the start. Opening tunnel shows a horizontal bright/dark split across the middle of the screen |
| The Darkness II | The opening restaurant scene | 32 <sup>a</sup> | 32 <sup>a</sup> | 31 <sup>a</sup> | 32 <sup>b</sup> | – |  |
| Darksiders | The pause menu over the ruined city at first control | 144 <sup>k</sup> | 232 <sup>k</sup> | 115 <sup>h</sup> | 177 <sup>h</sup> | 226 <sup>k</sup> | Doesn't cap its own frame rate (see below) |
| Darksiders II | First control in the frozen Veil | 38 <sup>k</sup> | 38 <sup>a</sup> | 37 <sup>k</sup> | 39 <sup>a</sup> | 33 <sup>k</sup> | Holds about 30-35 with the game's adaptive vsync; the 85 is from before a built-in game patch, when some starts ran uncapped |
| Dead or Alive 4 | Fight (watch mode) | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>i</sup> | 60 <sup>d</sup> | 60 <sup>j</sup> |  |
| Dead or Alive 5 | Training fight | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>i</sup> | 60 <sup>d</sup> | 60 <sup>j</sup> |  |
| Dead or Alive Xtreme 2 | New Zack Island, the Day 1 map | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Dead Rising | 72 Hour Mode, the mall heliport | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> | Once stayed on a loading screen after the roof-landing cutscene was skipped |
| Dead Rising 2: Off the Record | The opening arena match | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>b</sup> | 30 <sup>k</sup> |  |
| Dead Space | Opening cutscene, the Kellion's cockpit | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>i</sup> | 30 <sup>a</sup> | 30 <sup>j</sup> |  |
| Dead Space 2 | The pause menu over the opening hospital scene | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Dead Space 3 | Prologue, first control in the blizzard | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Dead to Rights: Retribution | Prologue | 30 <sup>i</sup> | 30 <sup>a</sup> | 30 <sup>i</sup> | – | – |  |
| Def Jam: Icon | Exhibition fight | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>j</sup> |  |
| Deus Ex: Human Revolution | Sarif Industries, Megan's lab | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>j</sup> |  |
| Devil May Cry 4 | Prologue | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>d</sup> | 30 <sup>j</sup> |  |
| Diablo III | First area, the night road | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>j</sup> |  |
| Dishonored | New game opening | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>i</sup> | – | – |  |
| Doom 3: BFG Edition | Mars City hangar | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>i</sup> | 60 <sup>a</sup> | 60 <sup>j</sup> |  |
| Dragon Age II | Prologue battle | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>j</sup> |  |
| Dragon Age: Origins | Human Noble origin, Castle Highever | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>j</sup> |  |
| Dragon Age: Origins - Awakening | The road to Vigil's Keep | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>j</sup> |  |
| Dynasty Warriors 6 | Challenge mode, Rampage | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>j</sup> |  |
| Dynasty Warriors 7 | Wei story, chapter 1 | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>j</sup> |  |
| Earth Defense Force 2017 | Mission 1, the city street under the mothership | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Earth Defense Force 2025 | Mission 1, the city crossing | 60 <sup>k</sup> | 60 <sup>k</sup> | 30 <sup>a</sup> | 46 <sup>a</sup> | 60 <sup>k</sup> | Runs below its 60 limit in this scene, which draws far more than most |
| Earth Defense Force: Insect Armageddon | Chapter 1, the pause menu over the helicopter ride | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Eat Lead: The Return of Matt Hazard | Chapter 1, the warehouse yard | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| The Elder Scrolls IV: Oblivion | Imperial Prison cell | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>b</sup> | 30 <sup>a</sup> | 30 <sup>j</sup> |  |
| The Elder Scrolls V: Skyrim | Opening cart ride to Helgen | 30 <sup>a</sup> | 30 <sup>b</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>j</sup> | Sometimes crashes or stops responding in play; being worked on |
| Enchanted Arms | Opening battle | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Eragon | First level, the forest clearing | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| F.E.A.R. | Instant Action, Distribution | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>i</sup> | 30 <sup>d</sup> | 30 <sup>j</sup> |  |
| F1 2011 | Time Trial, Melbourne | 30 <sup>k</sup> | – | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Fable II | Childhood, Bowerstone at night | 30 <sup>i</sup> | 30 <sup>k</sup> | 30 <sup>i</sup> | 30 <sup>i</sup> | 30 <sup>k</sup> |  |
| Fable III | New game, the Prince's bedroom | 30 <sup>i</sup> | 30 <sup>k</sup> | 30 <sup>i</sup> | 30 <sup>i</sup> | 30 <sup>k</sup> | Fixed in 1.2: in 1.1 and earlier it could stop on a black screen loading after character select. Some textures (the rug and the books on the bookcase in the opening bedroom) can glow green or orange or go black, in about half of starts on the M5 Max; not seen on the M1 Max |
| Family Games (demo disc) | The Kung Fu Panda demo, Po on the walkway above the river at first control | 60 <sup>f</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | – | 60 <sup>k</sup> | Fixed in 1.2: in 1.1 no demo started from the menu. A rare crash in the Kung Fu Panda demo's opening (1 of 7 tests) is fixed with a built-in game patch |
| Fallout: New Vegas | Doc Mitchell's house | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>j</sup> |  |
| Far Cry 2 | Opening taxi ride | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>i</sup> | 30 <sup>a</sup> | 30 <sup>j</sup> |  |
| Far Cry 3 | Opening (the cage) | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>j</sup> | 30 <sup>a</sup> | 30 <sup>j</sup> | At 2x internal resolution a magenta band can smear down from the top of the picture |
| Far Cry 4 | Opening, dinner with Pagan Min | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>b</sup> | 30 <sup>k</sup> |  |
| FIFA 06: Road to FIFA World Cup | Friendly, England v Germany | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| FIFA 07 | The practice arena | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> | Fixed in 1.2: in 1.1 loading a match could crash (the game ran out of memory). A second test plays a Kick-Off match, Arsenal v Tottenham: 60 <sup>f</sup> on the M4 mini, with goal replays at about 35 |
| FIFA 09 | Exhibition, Arsenal v Tottenham | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| FIFA 10 | Exhibition, Arsenal v Tottenham | 60 <sup>k</sup> | 56 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| FIFA 14 | Kick Off match, CPU vs CPU | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>j</sup> |  |
| FIFA 16 | Kick Off match, CPU vs CPU | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>j</sup> |  |
| FIFA Street 3 | Play Now match | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>j</sup> | Can stall on the EA SPORTS BIG logo at start-up |
| Fight Night Champion | Fight Now, Tyson vs Ali, CPU vs CPU | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> | Occasionally the ring ropes show wrong colours for a whole bout |
| Fight Night Round 4 | Fight Now, Ali vs Tyson, round 1 | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>j</sup> | Boxers' skin can show a foil-like sparkle for a whole session |
| Final Fantasy XIII | The Hanging Edge, after the first battle | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> | After a Game Over and Retry in the first battle, Lightning's skin and the walkway can render wrongly |
| Fist of the North Star: Ken's Rage | Legend Mode, first chapter fight | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Football Manager 2007 | New game, the Manager Overview | 1620 <sup>k</sup> | 2419 <sup>k</sup> | 874 <sup>k</sup> | – | 3674 <sup>k</sup> | Runs; the test measures a 2D management screen, so no frame rate is listed |
| Football Manager 2008 | New game, the Manager Overview | 3639 <sup>k</sup> | 8629 <sup>k</sup> | 5209 <sup>k</sup> | – | 8468 <sup>k</sup> | Runs; the test measures a 2D management screen, so no frame rate is listed |
| Forza Horizon | Opening drive | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>j</sup> | 30 <sup>a</sup> | 30 <sup>j</sup> |  |
| Forza Horizon 2 | Drive to the Festival | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>i</sup> | 30 <sup>a</sup> | 30 <sup>j</sup> |  |
| Forza Motorsport 2 | Exhibition race, on the grid | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> | Some menu text is missing letters |
| Forza Motorsport 3 | The opening race, the Audi R8 on the start straight | 60 <sup>k</sup> | 60 <sup>a</sup> | 58 <sup>a</sup> | 60 <sup>b</sup> | 60 <sup>k</sup> |  |
| Forza Motorsport 4 | First race, cockpit view | 60 <sup>i</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | 60 <sup>i</sup> | 60 <sup>j</sup> | In cockpit view the windshield and side windows are flat grey. Fixed in 1.2.2: in 1.2 and 1.2.1 races fell to about 40 fps and the audio broke up |
| Frontlines: Fuel of War | First mission, defending the crash site | 47 <sup>k</sup> | 47 <sup>k</sup> | 50 <sup>a</sup> | 47 <sup>a</sup> | 50 <sup>k</sup> | The game paces itself at about 46-50, in menus and videos too |
| Fuel | Career, The Leap of Faith | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Full Auto | A Gauntlet race | 60 <sup>k</sup> | 60 <sup>k</sup> | 30 <sup>a</sup> | 49 <sup>a</sup> | 60 <sup>k</sup> |  |
| Fuzion Frenzy 2 | Electric Rumble mini-game, paused | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| G.I. Joe: The Rise of Cobra | Mission 1, the pause menu over the snow canyon | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> | Drops to about 7 fps for a few seconds as each movie starts; rarely hangs at the first logo |
| Game of Thrones | Castle Black yard, the first dialogue choice | 30 <sup>k</sup> | – | – | 30 <sup>a</sup> | – |  |
| Game of Thrones: A Telltale Games Series | Episode 1, the dark tent | – | 30 <sup>a</sup> | – | – | – |  |
| Gears of War | Campaign, Ashes | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>j</sup> | 30 <sup>a</sup> | 30 <sup>j</sup> |  |
| Gears of War 2 | Campaign, Act I | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>d</sup> | 30 <sup>j</sup> |  |
| Gears of War 3 | Campaign prologue | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>i</sup> | 30 <sup>d</sup> | 30 <sup>k</sup> |  |
| Gears of War: Judgment | Survival, Estate | 30 <sup>i</sup> | 30 <sup>a</sup> | 30 <sup>i</sup> | 30 <sup>i</sup> | 30 <sup>j</sup> |  |
| Generator Rex: Agent of Providence | Opening skydive, the pause menu over Rex in free fall | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Ghost Recon Advanced Warfighter | Training mission, first street | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | 60 <sup>d</sup> | 60 <sup>j</sup> | Not measured on the M4 Pro: its test doesn't reach this scene |
| The Godfather | The Little Italy alley tutorial | 25 <sup>a</sup> | 30 <sup>a</sup> | 25 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| The Godfather II | Havana rooftop party | 30 <sup>a</sup> | 30 <sup>b</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>j</sup> |  |
| Golden Axe: Beast Rider | The first tutorial card over the opening level | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| The Golden Compass | New game, Iorek's first fight tutorial on the ice | 30 <sup>f</sup> | 30 <sup>k</sup> | 30 <sup>k</sup> | – | 30 <sup>k</sup> | Fixed in 1.2: in 1.1 it usually froze on its first loading screen |
| GoldenEye 007: Reloaded | First mission | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Grand Slam Tennis 2 | Centre Court, waiting to serve | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> | Fixed in 1.2: in 1.1 it could stop on the "Loading..." controls screen |
| Grand Theft Auto IV | Opening drive | 60 <sup>i</sup> | 60 <sup>a</sup> | 60 <sup>j</sup> | 59 <sup>i</sup> | 60 <sup>j</sup> | Now holds the console's 60 refresh rate (54-55 in October) |
| Grand Theft Auto V | Prologue, first control in the bank | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>b</sup> | 30 <sup>a</sup> | 30 <sup>j</sup> | Runs from Disc 2; Disc 1 is read from the image beside it. 2x/3x fixed in 1.2.1; thin seam lines can remain |
| Gray Matter | New game, Sam's bedroom | 270 <sup>k</sup> | 294 <sup>a</sup> | 186 <sup>a</sup> | 299 <sup>a</sup> | 370 <sup>k</sup> | Doesn't cap its own frame rate (see below) |
| Green Lantern: Rise of the Manhunters | First control on the Oa plaza | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Greg Hastings Paintball 2 | The tutorial field | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Grid 2 | First race, Chicago Riverside | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Grid Autosport | Career, the first race | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Guilty Gear 2: Overture | The tutorial chapter | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Guitar Hero II | Practice, a full song | 60 <sup>k</sup> | 60 <sup>b</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Gun | First control in the forest | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Gundam Musou 3 | The first mission | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Gundam Musou International | Mission 1, the Odessa battle | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Half-Life 2 (The Orange Box) | Main menu over its live map | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>j</sup> | Starting the first chapter can stop at the loading screen |
| Halo 3 | Campaign, Arrival | 30 <sup>i</sup> | 30 <sup>a</sup> | 30 <sup>j</sup> | 30 <sup>i</sup> | 30 <sup>j</sup> |  |
| Halo 3: ODST | Campaign, Prepare to Drop | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>i</sup> | 30 <sup>d</sup> | 30 <sup>j</sup> |  |
| Halo 4 | Main menu | 30 <sup>i</sup> | 30 <sup>a</sup> | 30 <sup>i</sup> | 30 <sup>i</sup> | 30 <sup>j</sup> |  |
| Halo 4 (campaign) | Mission Dawn, the cryo bay | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> | Cortana's face is black in the opening cutscene |
| Halo Wars | Campaign mission 1, first control | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> | The minimap stays dark at the start of the first mission |
| Halo: Reach | Campaign, Winter Contingency | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>i</sup> | 30 <sup>d</sup> | 30 <sup>k</sup> |  |
| Handball 16 | Local match, PSG v Kiel | 102 <sup>k</sup> | 99 <sup>k</sup> | 75 <sup>a</sup> | 112 <sup>a</sup> | 145 <sup>k</sup> | Doesn't cap its own frame rate (see below) |
| Hannah Montana: The Movie | Story mode, the "try again?" prompt over the 3D stage | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> | 3D scenes draw as stretched flat polygons with blocky texture noise (open) |
| Happy Feet Two | Level 1, the first dialogue over the live level | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Harry Potter and the Deathly Hallows – Part 1 | In the motorbike sidecar above the clouds | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Harry Potter and the Deathly Hallows – Part 2 | The Gringotts caverns ledge | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Harry Potter and the Half-Blood Prince | The first broom flight around the Burrow | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Harry Potter and the Order of the Phoenix | Opening tutorial | 30 <sup>k</sup> | 30 <sup>b</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Hasbro Family Game Night | Battleship, "Press A to fire!" over the board | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> | The other board games show as trials or locked when run from the disc; Battleship's trial plays |
| Hellboy: The Science of Evil | The dark forest, "Follow the Ravens" | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Heroes over Europe | Phoney War, on the grass airfield runway | 28 <sup>k</sup> | 27 <sup>k</sup> | 30 <sup>g</sup> | – | 30 <sup>k</sup> |  |
| The History Channel: Battle for the Pacific | The Wake Island trench | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| History Civil War: Secret Missions | Mission 1 on Easy, first control in the barn under fire | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| History Legends of War: Patton | Boot Camp, the first tutorial card over the battlefield | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| History: Great Battles Medieval | Argentan battlefield, deployment view | 191 <sup>k</sup> | 217 <sup>k</sup> | 153 <sup>g</sup> | – | 345 <sup>k</sup> | Doesn't cap its own frame rate (see below) |
| Hitman: Absolution | Prologue, the grounds of Diana's estate | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Hitman: Blood Money | Training mission, the pier | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>j</sup> |  |
| Hitman HD Trilogy (Disc 1) | Hitman 2, the first mission, first control in the garden shed | 30 <sup>f</sup> | 30 <sup>k</sup> | 30 <sup>k</sup> | – | 30 <sup>k</sup> | Fixed in 1.2: in 1.1 picking Hitman 2 or Hitman: Contracts left a black screen |
| Homefront | The opening apartment at first control | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Hot Wheels: Beat That! | Quick race on the bedroom track, the idle car on the start line | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Hot Wheels: World's Best Driver | First event, the buggy idling on the desert lot | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Hunted: The Demon's Forge | The opening cave, Caddoc with a torch | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Hunter's Trophy 2: Europa | Academy shooting range, waiting on the next turn | 113 <sup>k</sup> | 138 <sup>k</sup> | 104 <sup>a</sup> | 118 <sup>a</sup> | 195 <sup>k</sup> | Doesn't cap its own frame rate (see below). Trees and foliage draw as striped noise (open) |
| Ice Age: Dawn of the Dinosaurs | New story, Sid in the snowy valley at first control | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| The Idolmaster 2 | Stage for You!, a concert with the default unit (Japanese release) | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| IHF Handball Challenge 14 | Friendly match, Barcelona v Montpellier, CPU vs CPU | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| IL-2 Sturmovik: Birds of Prey | Flight tutorial, the Spitfire over the Channel | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| The Incredible Hulk | First story scene | 30 <sup>a</sup> | 30 <sup>b</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>j</sup> | The Hulk isn't visible and doesn't respond in this scene; may be by design |
| Indianapolis 500 Evolution | Quick Race at Indianapolis 1961, the car on track while the field races | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Infernal: Hell's Vengeance | New game, the first tutorial card over the club corridor | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Infinite Undiscovery | Opening scene in the dungeon | 30 <sup>k</sup> | 30 <sup>b</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Injustice: Gods Among Us | Tutorial in the Batcave, Batman v Superman, the first lesson | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| International Cricket 2010 | 20 Overs, England v Australia at Lord's, CPU vs CPU | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 29 <sup>k</sup> |  |
| Inversion | Chapter 1, cover shootout | 60 <sup>k</sup> | 60 <sup>k</sup> | 56 <sup>g</sup> | – | 60 <sup>k</sup> | Severe texture corruption: many surfaces draw flat grey or noisy (open) |
| Iron Man | First mission, Escape | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>b</sup> | 60 <sup>j</sup> |  |
| Iron Man 2 | Mission 1, Stark Archives | 30 <sup>k</sup> | – | 30 <sup>g</sup> | – | 30 <sup>k</sup> | Pressing Start too early during the opening logos can freeze on a black screen |
| Iron Sky: Invasion | Flying tutorial in Earth orbit near the ISS | 163 <sup>k</sup> | 293 <sup>k</sup> | 144 <sup>g</sup> | – | 315 <sup>k</sup> | Doesn't cap its own frame rate (see below) |
| James Cameron's Avatar: The Game | Hell's Gate, Docking Bay 9 | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>g</sup> | – | 30 <sup>k</sup> |  |
| JASF: Jane's Advanced Strike Fighters | Campaign mission 1, the jet on the runway | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>b</sup> | 30 <sup>k</sup> |  |
| Jeopardy! | Classic Stage, live board | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>g</sup> | – | 60 <sup>k</sup> | A stretched brown polygon appears in the lobby, and the host and contestants don't draw at the podiums (open) |
| Juiced 2: Hot Import Nights | Career start, the driver intro before the first challenge | 109 <sup>a</sup> | 136 <sup>a</sup> | 87 <sup>h</sup> | 138 <sup>h</sup> | 217 <sup>k</sup> | Doesn't cap its own frame rate (see below) |
| Jumper: Griffin's Story | The courtyard fight tutorial | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Jurassic Park: The Game | Episode 1 opening | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Jurassic: The Hunted | First level, the jungle path | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> | In the opening walk, a vertical seam in the lighting runs down the right of the picture |
| Just Cause | San Esperito bay, floating beside the boat | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>g</sup> | – | 30 <sup>k</sup> |  |
| Just Cause 2 | Open world | 28 <sup>i</sup> | 28 <sup>a</sup> | 30 <sup>i</sup> | 26 <sup>i</sup> | – |  |
| Kameo: Elements of Power | Thorn's Castle | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>d</sup> | 30 <sup>j</sup> |  |
| Kane & Lynch 2: Dog Days | Shanghai opening | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Kane & Lynch: Dead Men | The breakout, beside the van | 30 <sup>a</sup> | 30 <sup>b</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Kengo: Legend of the 9 | Main Mode, Miyamoto Musashi stage 1 | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>g</sup> | – | 60 <sup>k</sup> |  |
| Killer Is Dead | Episode 1, alley at first control | 30 <sup>k</sup> | 30 <sup>k</sup> | 31 <sup>g</sup> | – | 31 <sup>k</sup> |  |
| The King of Fighters XII | Arcade fight | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>b</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| King's Quest: The Complete Collection | Chapter 1, forest path at first control | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>g</sup> | – | 30 <sup>k</sup> | Intermittent coloured stripes on Graham's hair and a HUD icon, and tiled corruption behind the pause menu (open) |
| Kingdom Under Fire: Circle of Doom | Forest of Embracing, first control | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>g</sup> | – | 30 <sup>k</sup> |  |
| Kingdoms of Amalur: Reckoning | First control in the Well of Souls | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Knights Contract | New game, the prologue in the plague village | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| L.A. Noire | Upon Reflection, the patrol car | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| The Last Remnant | Disc 1, Yamarn Plains, first battle | 30 <sup>g</sup> | 30 <sup>k</sup> | 30 <sup>k</sup> | – | 30 <sup>k</sup> |  |
| Left 4 Dead 2 | Dead Center, chapter 1 rooftop | 30 <sup>g</sup> | 30 <sup>k</sup> | 30 <sup>k</sup> | – | 30 <sup>k</sup> |  |
| Legend of the Guardians: The Owls of Ga'Hoole | Mission 1, night flight | 30 <sup>g</sup> | 30 <sup>k</sup> | 30 <sup>k</sup> | – | 30 <sup>k</sup> |  |
| The Legend of Spyro: Dawn of the Dragon | First control in the arena, the Basic moves tutorial | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>b</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Legendary | Episode 1, museum hall | 30 <sup>g</sup> | 30 <sup>k</sup> | 30 <sup>k</sup> | – | 30 <sup>k</sup> |  |
| LEGO Batman: The Videogame | Episode 1-1, Gotham street | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>j</sup> |  |
| LEGO Indiana Jones 2: The Adventure Continues | The college hub | 60 <sup>a</sup> | 60 <sup>b</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| LEGO Indiana Jones: The Original Adventures | The Lost Temple, first control | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>b</sup> | 60 <sup>a</sup> | – |  |
| LEGO Marvel Super Heroes | Sand Central Station, first control on the street | 30 <sup>i</sup> | 30 <sup>k</sup> | 30 <sup>i</sup> | 30 <sup>i</sup> | 30 <sup>k</sup> | Fixed in 1.2.2: in 1.2 and 1.2.1 a checkerboard of shuffled tiles flashed over the picture |
| LEGO Marvel's Avengers | Age of Ultron, first control in the Sokovia forest | 30 <sup>k</sup> | – | 30 <sup>i</sup> | – | 30 <sup>k</sup> |  |
| LEGO Pirates of the Caribbean | The Curse of the Black Pearl, the blacksmith's workshop | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>i</sup> | – | 30 <sup>k</sup> |  |
| LEGO Star Wars II | Mos Eisley Cantina | 60 <sup>i</sup> | 60 <sup>a</sup> | 60 <sup>i</sup> | 60 <sup>i</sup> | 60 <sup>j</sup> |  |
| LEGO The Hobbit | Opening level, first control | 30 <sup>g</sup> | 30 <sup>k</sup> | 30 <sup>k</sup> | – | 30 <sup>k</sup> | Stretched coloured polygon shards cover the 3D scene; menus and HUD are clean (open) |
| LEGO The Lord of the Rings | Opening level, first control | 30 <sup>g</sup> | 30 <sup>k</sup> | 30 <sup>k</sup> | – | 30 <sup>k</sup> | Stretched coloured polygon shards cover the 3D scene and the player portrait circle is black; menus and HUD are clean (open) |
| Leisure Suit Larry: Box Office Bust | Laffer Studios, opening alley | 32 <sup>g</sup> | 32 <sup>k</sup> | 32 <sup>k</sup> | – | – |  |
| Little League World Series Baseball 2010 | Exhibition game, top of the 1st | 60 <sup>g</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | – | 60 <sup>k</sup> |  |
| LMA Manager 2007 | Exhibition match | 60 <sup>g</sup> | 60 <sup>k</sup> | 52 <sup>k</sup> | – | 60 <sup>k</sup> |  |
| Lollipop Chainsaw | Prologue, San Romero High School gate | 30 <sup>g</sup> | 30 <sup>k</sup> | 30 <sup>k</sup> | – | 30 <sup>k</sup> | Coloured texture corruption on the street, chainsaw, hair and zombies, plus a dark band across the road (open) |
| London 2012 | Events Play, Men's 100m stadium flyover | 30 <sup>g</sup> | 30 <sup>k</sup> | 30 <sup>k</sup> | – | 30 <sup>k</sup> | Played with a standard controller |
| Looney Tunes: Acme Arsenal | ACME Lab tutorial | 60 <sup>g</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | – | 60 <sup>k</sup> |  |
| The Lord of the Rings: Conquest | Training, Last Alliance | 30 <sup>g</sup> | 30 <sup>k</sup> | 30 <sup>k</sup> | – | 30 <sup>k</sup> |  |
| The Lord of the Rings: The Battle for Middle-Earth II | Good Campaign, Rivendell | 30 <sup>k</sup> | 30 <sup>g</sup> | 30 <sup>k</sup> | – | 30 <sup>k</sup> |  |
| The Lord of the Rings: War in the North | Bree, outside the Prancing Pony | 30 <sup>k</sup> | 30 <sup>g</sup> | 30 <sup>k</sup> | – | 30 <sup>k</sup> |  |
| Lost Odyssey | Disc 1, Highlands of Wohl, first battle | 30 <sup>k</sup> | 30 <sup>g</sup> | 30 <sup>k</sup> | – | 30 <sup>k</sup> |  |
| Lost Planet 2 | Episode 1-0, snowy plateau | 30 <sup>k</sup> | 30 <sup>g</sup> | 30 <sup>k</sup> | – | 30 <sup>k</sup> | Stretched polygons corrupt the dropship cutscene before the mission; gameplay renders cleanly (open) |
| Lost Planet 3 | Opening blizzard on E.D.N. III | 30 <sup>k</sup> | 30 <sup>g</sup> | 30 <sup>k</sup> | – | 30 <sup>k</sup> | Blocky horizontal banding shows across the upper blizzard sky (open) |
| Lost Planet: Colonies | Mission 1, the hangar | 52 <sup>h</sup> | 30 <sup>a</sup> | 58 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>j</sup> | A late beta of the game. Runs above 30 on the M4 mini and M1 Max, not yet explained. Rarely crashes in play |
| Lost Planet: Extreme Condition | Mission 1, NEVEC hangar | 30 <sup>k</sup> | 30 <sup>g</sup> | 30 <sup>k</sup> | – | 30 <sup>k</sup> |  |
| Lost: Via Domus | Episode 1, bamboo forest at the crash site | 30 <sup>k</sup> | 30 <sup>g</sup> | 30 <sup>k</sup> | – | 30 <sup>k</sup> |  |
| Lucha Libre AAA: Heroes del Ring | Pride Battle, 1v1 in the ring | – | 60 <sup>g</sup> | – | – | – |  |
| Madden NFL 07 | Play Now, opening kickoff at Soldier Field | 35 <sup>k</sup> | 35 <sup>g</sup> | 35 <sup>k</sup> | – | 35 <sup>k</sup> | Minor text overlap in the bottom score ticker (open) |
| Madden NFL 08 | Play Now, opening kickoff at Soldier Field | 60 <sup>k</sup> | 60 <sup>g</sup> | 60 <sup>k</sup> | – | 60 <sup>k</sup> |  |
| Madden NFL 09 | Play Now, 1st quarter at Soldier Field | 60 <sup>k</sup> | 60 <sup>g</sup> | 60 <sup>k</sup> | – | 60 <sup>k</sup> |  |
| Madden NFL 10 | The coin toss, then the first play call or the kickoff | 60 <sup>k</sup> | 30 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>d</sup> | 60 <sup>k</sup> | The test ends on the play call (30) or the kickoff (60), depending on the coin toss |
| Madden NFL 11 | Play Now, 1st quarter at the Superdome | 60 <sup>k</sup> | 45 <sup>g</sup> | 60 <sup>k</sup> | – | 60 <sup>k</sup> | Holds 60 on the field; broadcast camera cuts run at 30 |
| Madden NFL 12 | Play Now, opening kickoff at Lambeau Field | 30 <sup>k</sup> | 31 <sup>g</sup> | 60 <sup>k</sup> | – | 60 <sup>k</sup> | Runs at 30–60 depending on the camera angle |
| Madden NFL 13 | Play Now, CPU vs CPU | 60 <sup>a</sup> | 60 <sup>b</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Madden NFL 15 | Play Now, CPU vs CPU | 60 <sup>a</sup> | 30 <sup>b</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Madden NFL 16 | Skills Trainer, passing practice | 60 <sup>k</sup> | 60 <sup>g</sup> | 60 <sup>k</sup> | – | 60 <sup>k</sup> |  |
| Madden NFL 17 | Play Now, CPU vs CPU | 60 <sup>a</sup> | 60 <sup>k</sup> | 57 <sup>k</sup> | 60 <sup>d</sup> | 60 <sup>k</sup> |  |
| Madden NFL 25 | Play Now, CPU vs CPU | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 30 <sup>k</sup> |  |
| Mafia II | Story opening | 138 <sup>h</sup> | 164 <sup>a</sup> | 120 <sup>j</sup> | 171 <sup>h</sup> | 200 <sup>j</sup> | Doesn't cap its own frame rate (see below). Rarely crashes in play |
| Major League Baseball 2K13 | Demo game, CPU vs CPU | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> | Dips to about 30 in some camera shots |
| Major League Baseball 2K7 | Demo game, CPU vs CPU | 60 <sup>a</sup> | 58 <sup>a</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> | Dips to 30 in the busiest camera shots |
| Marvel: Ultimate Alliance | First mission, the Helicarrier deck | 31 <sup>a</sup> | 31 <sup>b</sup> | 31 <sup>a</sup> | 31 <sup>a</sup> | 31 <sup>k</sup> |  |
| Marvel: Ultimate Alliance 2 | First mission, the bridge fight in Latveria | 30 <sup>a</sup> | 30 <sup>b</sup> | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Mass Effect | First conversation | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>i</sup> | 30 <sup>d</sup> | 30 <sup>j</sup> |  |
| Mass Effect 3 | Prologue, the Reapers reach Earth | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Max Payne 3 | Chapter 1, the bullet-time tutorial | 33 <sup>a</sup> | 33 <sup>b</sup> | 33 <sup>a</sup> | 33 <sup>a</sup> | 33 <sup>k</sup> |  |
| Medal of Honor: Warfighter | First mission, the harbour in Karachi | 30 <sup>a</sup> | 30 <sup>k</sup> | 30 <sup>b</sup> | 30 <sup>a</sup> | – | Can crash about 25 seconds into the first mission |
| Mercenaries 2: World in Flames | New game, the speedboat off the coast | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Metal Gear Solid HD Collection | Metal Gear Solid 3, Virtuous Mission, the jungle at first control | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>b</sup> | 60 <sup>k</sup> | Disc 1 of the collection |
| Metal Gear Solid HD Collection (Peace Walker) | Disc 2, Peace Walker's opening beach tutorial | 60 <sup>a</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> | Disc 2 of the collection |
| Metal Gear Solid V: Ground Zeroes | Camp Omega, the cliff at first control | 59 <sup>a</sup> | 56 <sup>a</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> | Some textures show wrong colours or coloured noise, Snake's suit among them. Not yet measured on the M4 Macs: their tests stop short of this scene |
| Metal Gear Solid V: The Phantom Pain | Prologue, the hospital ward at first control | 60 <sup>a</sup> | 58 <sup>a</sup> | 60 <sup>b</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> | Runs from Disc 2; Disc 1 is read from the image beside it |
| Metro 2033 | Prologue, first control | 30 <sup>k</sup> | 30 <sup>a</sup> | 29 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Midnight Club: Los Angeles | Free roam | 30 <sup>a</sup> | 30 <sup>b</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Mirror's Edge | Story, first chapter | 30 <sup>k</sup> | 30 <sup>b</sup> | 30 <sup>i</sup> | 30 <sup>a</sup> | 30 <sup>j</sup> |  |
| Mortal Kombat vs. DC Universe | Practice mode | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Mortal Kombat: Komplete Edition | Practice mode | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| MotoGP 08 | Quick Race, Losail at night, on the grid | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| MX vs. ATV Reflex | Career, the first race start | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| MX vs. ATV Supercross | Single race, Anaheim | 30 <sup>a</sup> | 30 <sup>b</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| NASCAR 09 | On the grid | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>b</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| NBA 2K11 | The Jordan intro game, Lakers at Bulls | 60 <sup>k</sup> | 60 <sup>a</sup> | 17 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>j</sup> |  |
| NBA 2K14 | Quick Game, CPU vs CPU | 60 <sup>a</sup> | 60 <sup>b</sup> | 60 <sup>a</sup> | 60 <sup>d</sup> | 60 <sup>j</sup> |  |
| NBA 2K18 | CPU vs CPU game | 56 <sup>k</sup> | 60 <sup>a</sup> | 52 <sup>a</sup> | 60 <sup>a</sup> | 31 <sup>j</sup> |  |
| NBA Ballers: Chosen One | 1-on-1 game | 60 <sup>a</sup> | 60 <sup>b</sup> | 59 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>j</sup> | A built-in game patch fixes the game's own loading hang |
| NBA Live 09 | Practice gym | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>d</sup> | 60 <sup>d</sup> | 60 <sup>j</sup> | Can crash loading the practice gym if buttons are pressed during the opening movies |
| NBA Street Homecourt | Venice Beach game | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>d</sup> | 60 <sup>j</sup> | Can stall on the EA SPORTS BIG logo at start-up |
| NCAA Football 14 | Exhibition, the opening coin toss | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Need for Speed: Carbon | Quick Race, the grid of a circuit race | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>c</sup> | 60 <sup>k</sup> |  |
| Need for Speed: Most Wanted | Quick Race, Ironwood Estates, on the start line | 60 <sup>a</sup> | 60 <sup>k</sup> | 60 <sup>b</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Need for Speed: ProStreet | Race Day, Portland, on the grid | 60 <sup>a</sup> | 60 <sup>b</sup> | 60 <sup>a</sup> | 60 <sup>d</sup> | 60 <sup>k</sup> |  |
| Need for Speed: The Run | Stage 1, the car-crusher escape | 30 <sup>i</sup> | 30 <sup>k</sup> | 30 <sup>i</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> | Sometimes stops in this opening scene. Fixed in 1.2.2: in 1.2 and 1.2.1 a checkerboard of shuffled tiles flashed over the picture. New in 1.2.2: on the M5 Max it stops in this scene in about two of three starts (1.2.1 ran it cleanly 7 times out of 7); being worked on |
| NHL 10 | Play Now, CPU vs CPU | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>d</sup> | 60 <sup>j</sup> |  |
| NHL 15 | Play Now, CPU vs CPU | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>d</sup> | 60 <sup>j</sup> | Replays and goal cut-ins run at 30 |
| Ninja Gaiden II | First fight, the shop balcony in Tokyo | 60 <sup>a</sup> | 60 <sup>b</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| The Outfit | Mission 1, the Allied base | 29 <sup>k</sup> | 29 <sup>a</sup> | 29 <sup>a</sup> | 29 <sup>a</sup> | 29 <sup>k</sup> |  |
| Overlord | New game, the tower pit | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>d</sup> | 30 <sup>k</sup> |  |
| Overlord II | New game, the snowy woods of Nordberg | 30 <sup>a</sup> | 30 <sup>b</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Painkiller: Hell & Damnation | First level, the cemetery gate | 30 <sup>b</sup> | 30 <sup>k</sup> | 30 <sup>d</sup> | 30 <sup>d</sup> | – |  |
| Perfect Dark Zero | Mission 0, Datacore | 30 <sup>a</sup> | 29 <sup>b</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>j</sup> |  |
| Persona 4 Arena | Training mode | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>b</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Pinball Hall of Fame: The Williams Collection | Medieval Madness table, first ball | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Portal 2 | Relaxation Vault | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>i</sup> | 30 <sup>a</sup> | 30 <sup>j</sup> |  |
| Prince of Persia: The Forgotten Sands | Opening | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>i</sup> | 30 <sup>a</sup> | 30 <sup>j</sup> |  |
| Project Gotham Racing 3 | Street race in Tokyo, on the grid | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>b</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Project Sylpheed: Arc of Deception | Stage 1, the asteroid field | 60 <sup>k</sup> | – | 60 <sup>a</sup> | 60 <sup>b</sup> | 60 <sup>k</sup> |  |
| Pure | Tutorial ride | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>b</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Quantum Theory | First control in the Tower | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Rage | Campaign opening | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>i</sup> | 60 <sup>d</sup> | 60 <sup>j</sup> |  |
| Rayman Legends | Teensies in Trouble | 60 <sup>i</sup> | 60 <sup>a</sup> | 60 <sup>i</sup> | 60 <sup>i</sup> | 60 <sup>j</sup> |  |
| Rayman Origins | Opening clearing | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>j</sup> |  |
| Red Dead Redemption | Opening cutscene | 30 <sup>i</sup> | 30 <sup>a</sup> | 30 <sup>j</sup> | 30 <sup>i</sup> | 30 <sup>j</sup> | Disc 1 of the Game of the Year Edition |
| Red Dead Redemption: Undead Nightmare | Opening cinematic | 30 <sup>a</sup> | 30 <sup>b</sup> | 29 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>j</sup> | Disc 2 of the Game of the Year Edition |
| Resident Evil 5 | Chapter 1-1 | 29 <sup>i</sup> | 27 <sup>a</sup> | 28 <sup>j</sup> | 28 <sup>i</sup> | 30 <sup>j</sup> |  |
| Ridge Racer 6 | Single race | 60 <sup>a</sup> | 60 <sup>b</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>j</sup> |  |
| Ridge Racer Unbounded | Domination race | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>i</sup> | 30 <sup>a</sup> | 30 <sup>j</sup> |  |
| Rio | Story mode, the first minigame | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Rise of the Tomb Raider | Ascension, the mountain | 30 <sup>h</sup> | 30 <sup>a</sup> | 30 <sup>i</sup> | 30 <sup>a</sup> | 9 <sup>j</sup> | The white flashes and rings in play are fixed. A single false-colour frame can still flash by now and then on M4 and newer Macs (about twice a minute on an M4 Pro). Only the opening mountain has been checked |
| Rock Band | Main menu | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>b</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> | Every mode asks for a microphone when played with a controller, so the test stops at the menu |
| Rockstar Games Presents Table Tennis | Training, the serve drill | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Rogue Warrior | First level, the night forest | 30 <sup>a</sup> | 30 <sup>b</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Saints Row | Campaign opening, outside the church | 29 <sup>a</sup> | 28 <sup>b</sup> | 30 <sup>a</sup> | 27 <sup>a</sup> | 30 <sup>j</sup> |  |
| Saints Row 2 | First mission, the prison infirmary | 28 <sup>k</sup> | 28 <sup>a</sup> | 30 <sup>a</sup> | 27 <sup>a</sup> | 30 <sup>j</sup> |  |
| Saints Row IV | Opening mission, the bunker tunnel | 63 <sup>a</sup> | 112 <sup>a</sup> | 53 <sup>h</sup> | 117 <sup>h</sup> | 125 <sup>k</sup> | Doesn't cap its own frame rate (see below) |
| Shadowrun | Training, chapter 1 | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Sid Meier's Civilization Revolution | Play Now, the first turn | 60 <sup>a</sup> | 60 <sup>b</sup> | 47 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Silent Hill: Homecoming | Opening nightmare, the operating room | 28 <sup>a</sup> | 28 <sup>a</sup> | 29 <sup>b</sup> | 28 <sup>a</sup> | 29 <sup>j</sup> | The gurney mattress shows a blocky green and magenta texture |
| Singularity | Katorga-12, the pier | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>b</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Skate 2 | Skating | 30 <sup>i</sup> | 30 <sup>a</sup> | 30 <sup>i</sup> | 30 <sup>i</sup> | 30 <sup>j</sup> |  |
| Skate 3 | Free skate, the first plaza | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>b</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Skate. | Freeskate, Downtown library plaza | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>j</sup> |  |
| Snoopy's Grand Adventure | New game, the backyard | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Sonic Generations | First stage | 30 <sup>i</sup> | 30 <sup>a</sup> | 30 <sup>i</sup> | 30 <sup>i</sup> | – |  |
| Sonic the Hedgehog (2006) | Sonic's story, the town of Soleanna | 60 <sup>a</sup> | 60 <sup>b</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Sonic Unleashed | Windmill Isle, Act 1 | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Space Chimps | First level | 60 <sup>a</sup> | 60 <sup>b</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Spider-Man: Friend or Foe | The Helicarrier hub | 60 <sup>a</sup> | 60 <sup>b</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>j</sup> |  |
| Spider-Man: Web of Shadows | Manhattan, after the opening | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>j</sup> |  |
| SSX | World Tour, the first drop | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>b</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Star Trek | First corridor as Kirk | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Star Trek: Legacy | Skirmish battle | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Stranglehold | Hong Kong marketplace | 30 <sup>k</sup> | 31 <sup>a</sup> | 32 <sup>a</sup> | 29 <sup>a</sup> | 32 <sup>k</sup> | Runs a little above its 30 limit, not yet explained |
| Surf's Up | Championship, the first surf run | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> | In 1.0.2 and 1.1, Create Game stops on the menu background (fixed for 1.2); the test continues without saving |
| Tales of Vesperia | Zaphias, the Lower Quarter | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Tekken Tag Tournament 2 | Practice mode | 60 <sup>i</sup> | 60 <sup>a</sup> | 60 <sup>j</sup> | 60 <sup>i</sup> | 60 <sup>j</sup> | VS screens show one name over all four portraits. Can stop during a load (rare). Fixed in 1.2.2: music and sound effects cut out and stuttered |
| Test Drive Unlimited | O'ahu, the first rental car | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>b</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Tetris Evolution | Marathon game | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>b</sup> | 60 <sup>a</sup> | 60 <sup>j</sup> |  |
| Thrillville: Off the Rails | New game, the first park | 60 <sup>f</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | – | 60 <sup>k</sup> | Fixed in 1.2: in 1.1 it usually closed before showing a picture |
| Tiger Woods PGA Tour 06 | Play Now, the 1st tee | 53 <sup>a</sup> | 52 <sup>a</sup> | 54 <sup>b</sup> | 50 <sup>a</sup> | 56 <sup>j</sup> |  |
| Tiger Woods PGA Tour 08 | Play Now, the 1st tee | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>b</sup> | 30 <sup>a</sup> | 30 <sup>j</sup> |  |
| Tiger Woods PGA Tour 13 | Augusta, the 1st tee | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>b</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Tiger Woods PGA Tour 14 | Augusta, the 1st tee | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>b</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> | Some menu text is missing letters. Can crash about 10 minutes in |
| TMNT | Mystical Jungle, first level | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>j</sup> |  |
| Tomb Raider: Anniversary | Peru, the mountain caves | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Tomb Raider: Legend | Bolivia, the jungle path | 30 <sup>a</sup> | 30 <sup>b</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Tony Hawk's American Wasteland | Free Skate, Hollywood | 60 <sup>a</sup> | 60 <sup>b</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>j</sup> |  |
| Tony Hawk's Project 8 | Free Skate, first level | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>j</sup> |  |
| Ultra Street Fighter IV | Arcade fight | 60 <sup>i</sup> | 60 <sup>a</sup> | 60 <sup>c</sup> | 60 <sup>i</sup> | – | Rarely crashes while starting |
| Vanquish | Chapter 1, the opening tutorial aboard the ship | 25 <sup>k</sup> | 28 <sup>a</sup> | 16 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> | Runs at about 21, below its 30 limit |
| Virtua Tennis 4 | Exhibition match, first serve | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>b</sup> | 60 <sup>a</sup> | 60 <sup>j</sup> |  |
| Viva Piñata | Garden | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>i</sup> | 30 <sup>d</sup> | 30 <sup>j</sup> |  |
| WALL-E | First level | 60 <sup>a</sup> | 60 <sup>b</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>j</sup> |  |
| Wanted: Weapons of Fate | Combat training, target practice | 60 <sup>a</sup> | 60 <sup>b</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| Warhammer 40,000: Space Marine | First fight with the orks | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Warriors Orochi 3 | Free Mode, the camp | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>b</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| WET | First level, the tea house | 30 <sup>k</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Wolfenstein | Train station, first control | 30 <sup>a</sup> | 30 <sup>b</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |
| Worms Collection | Worms, main menu | 60 <sup>a</sup> | 60 <sup>b</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>k</sup> |  |
| WWE SmackDown vs. Raw 2007 | Exhibition match, CPU vs CPU | 60 <sup>k</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>j</sup> |  |
| WWE SmackDown vs. Raw 2011 | One on One match, CPU vs CPU | 60 <sup>a</sup> | 60 <sup>b</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>j</sup> |  |
| X-Men: Destiny | First control in the wrecked street | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>b</sup> | 30 <sup>a</sup> | 30 <sup>k</sup> |  |

## Xbox Live Arcade

349 Xbox Live Arcade games are tested too, in the same way, with the same
columns and the same build letters.

| Game | Test reaches | M4 mini | M4 Pro | M1 Max | M5 Max | M6 | Notes |
| --- | --- | ---: | ---: | ---: | ---: | ---: | --- |
| 0 Day Attack on Earth | Single player, New York Day 1 | 60 <sup>k</sup> | 60 <sup>j</sup> | 60 <sup>i</sup> | – | 60 <sup>k</sup> |  |
| 1942: Joint Strike | Stage 1 over the Pacific islands | 60 <sup>k</sup> | 60 <sup>j</sup> | 60 <sup>i</sup> | – | 60 <sup>k</sup> |  |
| 3D Ultra Minigolf Adventures | Tournament, Traveler Course hole 1 | 60 <sup>k</sup> | 60 <sup>j</sup> | 60 <sup>i</sup> | – | 60 <sup>k</sup> |  |
| 3D Ultra Minigolf Adventures 2 | Tournament, Haunted Manor hole 1 | 60 <sup>k</sup> | 60 <sup>j</sup> | 60 <sup>i</sup> | – | 60 <sup>k</sup> |  |
| A Kingdom for Keflings | New game, the village from above | 60 <sup>k</sup> | 60 <sup>j</sup> | 60 <sup>i</sup> | – | 60 <sup>k</sup> |  |
| Abyss Odyssey | Katrien, the night camp above the Abyss | 30 <sup>k</sup> | 30 <sup>j</sup> | 30 <sup>i</sup> | – | – |  |
| Aces of the Galaxy | Solo game, the Destroyed card after the idle ship is lost | 106 <sup>k</sup> | 189 <sup>j</sup> | 95 <sup>i</sup> | – | – | Doesn't cap its own frame rate (see below) |
| After Burner Climax | Stage 1, pause menu over the ocean | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – | – |  |
| Age of Booty | Tutorial, the hex map at the Pirate Lair | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – | – |  |
| Alan Wake's American Nightmare | First control, the motel hillside at night | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>i</sup> | – | – |  |
| Alien Breed 2: Assault | "Ignition", the deck beside burning wreckage | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>i</sup> | – | – |  |
| Alien Breed 3: Descent | "Subversion", the engine-deck corridor | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>i</sup> | – | – |  |
| Alien Breed Evolution | Episode 1, the dark crew quarters | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>i</sup> | – | – |  |
| Alien Hominid HD | Level 1, the street by the FBI building | 55 <sup>k</sup> | 54 <sup>k</sup> | 60 <sup>i</sup> | – | – |  |
| Alien Spidy | Training 1, the forest hillside | 244 <sup>k</sup> | 323 <sup>k</sup> | 200 <sup>i</sup> | – | – | Doesn't cap its own frame rate (see below) |
| All Zombies Must Die! | First control, the town square at night | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>i</sup> | – | – |  |
| Altered Beast | Pause menu over stage 1 | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – | – |  |
| Amy | First control, the dark train corridor | 84 <sup>k</sup> | 85 <sup>k</sup> | 69 <sup>i</sup> | – | – | Doesn't cap its own frame rate (see below) |
| Ancients of Ooga | "The Last Chief", the opening scene | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>i</sup> | – | – |  |
| Anna - Extended Edition | First person, in front of the old sawmill | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – | – |  |
| Anomaly: Warzone Earth | Mission 1, the tactical map | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – | – | The 3D battlefield is washed out pink and white |
| Apples to Apples | Single-player puzzle, the letter board | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – | – |  |
| Aqua | Prologue, the sea between snowy islands | 198 <sup>k</sup> | 317 <sup>k</sup> | 197 <sup>i</sup> | – | – | Doesn't cap its own frame rate (see below) |
| Are You Smarter Than a 5th Grader? Make the Grade | Single player, choosing a classmate | – | 60 <sup>j</sup> | 32 <sup>i</sup> | – | – | Runs at about 32 fps rather than 30 |
| Arkadian Warriors | The town square by the oracle | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – | – |  |
| Arkanoid Live! | Pause menu over round 1 | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – | – |  |
| Assassin's Creed Liberation HD | New Orleans 1735, "Catch the chicken!" | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – | – |  |
| Assault Heroes | Area 1, the jeep on the beach | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – | – |  |
| Assault Heroes 2 | Area 1 at night, by the burning wreck | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – | – |  |
| Asteroids & Asteroids Deluxe | Pause menu over the playfield | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – | – |  |
| AstroPop Deluxe | Classic mode, level 1 board | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – | – |  |
| Awesomenauts | First-run tutorial, Lonestar at his base | 60 <sup>a</sup> | 60 <sup>j</sup> | 60 <sup>b</sup> | 60 <sup>a</sup> | – |  |
| Axel & Pixel | Spring chapter 1, the dream valley | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – | – |  |
| Babel Rising | Level 1, the tutorial prompt | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – | – |  |
| Band of Bugs | Tutorial 1, the first dialog | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – | – |  |
| Bang Bang Racing | The first race | 52 <sup>k</sup> | 55 <sup>k</sup> | 59 <sup>i</sup> | – | – |  |
| Bangai-O HD: Missile Fury | Tutorial, Basic Controls | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – | – |  |
| Banjo-Kazooie | Spiral Mountain | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>i</sup> | – | – |  |
| Banjo-Tooie | Spiral Mountain | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>i</sup> | – | – |  |
| Bankshot Billiards 2 | 8-Ball, the table | 60 <sup>k</sup> | 60 <sup>k</sup> | 30 <sup>i</sup> | – | – |  |
| Batman: Arkham Origins Blackgate - Deluxe Edition | The rooftop tutorial | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>i</sup> | – | – |  |
| Batman: The Telltale Series - Episode 1 | Episode 1, the gauntlet prompt | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>i</sup> | – | – |  |
| Battle Academy | Tutorial, the help card over the map | 258 <sup>k</sup> | 216 <sup>k</sup> | 150 <sup>i</sup> | – | – | Doesn't cap its own frame rate (see below) |
| Battle: Los Angeles | Level 1, first control | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – | – | Some surfaces draw as rainbow or green noise, different ones each run (3 of 4 runs) |
| Battlestar Galactica | Mission "33", in flight | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – | – |  |
| Battlezone | Pause menu over the first battle | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – | – |  |
| Bejeweled 2 Deluxe | Classic mode, the board | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – | – |  |
| Bejeweled 3 | Classic mode, the board | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – | – |  |
| Bejeweled Blitz LIVE | Pause menu over a Classic game | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – | – |  |
| Bellator: MMA Onslaught | Pause menu over a Super Fight | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Ben 10: The Rise of Hex | Level 1, at first control | 420 <sup>k</sup> | 495 <sup>k</sup> | 356 <sup>i</sup> | – | – | Doesn't cap its own frame rate (see below) |
| Beyond Good & Evil HD | The first fight | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – | – |  |
| Bionic Commando Rearmed 2 | The Puerto Calao pier | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Black Knight Sword | The first stage | 29 <sup>k</sup> | 30 <sup>k</sup> | 29 <sup>j</sup> | – | – |  |
| Blade Kitten | First control, after the opening cutscene | 30 <sup>a</sup> | 30 <sup>j</sup> | 30 <sup>b</sup> | 30 <sup>a</sup> | – | Half the screen can flash white in the opening cutscene |
| Bliss Island | Adventure game, the Fruit Smoothie mini-game | 60 <sup>b</sup> | 60 <sup>j</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | – | Tested as the trial |
| Blood Knights | Chapter 1, at first control | 35 <sup>k</sup> | 35 <sup>k</sup> | 33 <sup>j</sup> | – | – |  |
| Blood of the Werewolf | Level 1, the first room | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Bloodforge | At first control, after the intro | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>j</sup> | – | – |  |
| BloodRayne: Betrayal | Chapter 1, the graveyard | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Bloody Good Time | Arcade Mode, round 1 | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>j</sup> | – | – |  |
| The Bluecoats: North vs South | The 1861 campaign map | 702 <sup>k</sup> | 710 <sup>i</sup> | 698 <sup>k</sup> | – | – | Doesn't cap its own frame rate (see below) |
| Bomberman Battlefest | Pause menu over Battle round 1 | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Bomberman LIVE | Pause menu over a Classic round | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Boogie Bunnies | The level 1 tutorial hint | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Boom Boom Rocket | The Visualizer city fly-around | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Braid | World 2, Tim by the entry door | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Brain Challenge | Brain Test, the Balance rule demo | 60 <sup>b</sup> | 60 <sup>j</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | – | Tested as the trial |
| Brothers: A Tale of Two Sons | The village lane at dusk | 30 <sup>a</sup> | 30 <sup>j</sup> | 30 <sup>b</sup> | 30 <sup>a</sup> | – |  |
| Bubble Bobble Neo! | Pause menu over round 1 | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – | – |  |
| Buku Numeros | A Casual puzzle board | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Buku Sudoku | A Casual puzzle board | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| BurgerTime World Tour | Level 1, the chef idle | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>j</sup> | – | – |  |
| Call of Duty Classic | Camp Toccoa, the training ground | 60 <sup>a</sup> | 60 <sup>j</sup> | 60 <sup>b</sup> | 60 <sup>a</sup> | – |  |
| Call of Juarez: Gunslinger | Episode 1, the road by the ruined barn | 30 <sup>a</sup> | 30 <sup>j</sup> | 30 <sup>a</sup> | 30 <sup>b</sup> | – |  |
| Capcom Arcade Cabinet | The Black Tiger attract loop | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Carcassonne | The first turn of a Basic Game | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Castle Crashers | The castle bar, after the opening cutscene | 55 <sup>b</sup> | 55 <sup>j</sup> | 60 <sup>a</sup> | 60 <sup>d</sup> | – | Runs a little under its 60 limit, not yet explained |
| Castle of Illusion | Level 1, Mickey by the gate | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>j</sup> | – | – |  |
| CastleStorm | The first mission's ballista tutorial | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Castlevania: Harmony of Despair | Chapter 1, the castle view | 32 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Castlevania: Lords of Shadow – Mirror of Fate HD | The prologue's first encounter | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>j</sup> | – | – | Runs at about 32 fps rather than 30 |
| Catan | Board setup, placing the first settlement | 378 <sup>k</sup> | 433 <sup>k</sup> | 256 <sup>j</sup> | – | – | Doesn't cap its own frame rate (see below) |
| CellFactor: Psychokinetic Wars | The tutorial arena | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Centipede & Millipede | The Centipede Evolved attract loop | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Chessmaster LIVE | An Instant Game on the 3D board | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Child of Light | Chapter 1, Aurora in the dark forest | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Choplifter HD | The Training Day mission, on the rooftop pad | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>j</sup> | – | – |  |
| Cloning Clyde | Level 1, the cloning facility | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>j</sup> | – | – |  |
| Coffeetime Crosswords | The first Normal Challenge puzzle | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Comic Jumper: The Adventures of Captain Smiley | Level 1, the bank hall | – | – | 30 <sup>i</sup> | – | – |  |
| Comix Zone | Episode 1, the first panel | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Commanders: Attack of the Genos | Mission 1, the first turn | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>j</sup> | – | – |  |
| Contra | Pause menu over stage 1 | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Contrast | Chapter 1, Didi's attic | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>j</sup> | – | – |  |
| Counter-Strike: Global Offensive | The Weapons Course range | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>j</sup> | – | – |  |
| Crazy Machines Elements | The first Rigid Basics puzzle | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>j</sup> | – | – |  |
| Crazy Taxi | A 10-minute shift, the first street | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| CrazyMouse | Pause menu over Story stage 1 | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Crimson Alliance | Fall of Byzan, the first hall | 27 <sup>k</sup> | 28 <sup>k</sup> | 27 <sup>j</sup> | – | – |  |
| Crystal Defenders | The first tutorial card | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Crystal Quest | Wave 1 | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – | One of two test runs averaged 56 fps |
| Cyberball 2072 | A Rookie League match | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Dance! It's Your Stage | Pause menu over the rooftop stage | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Darkstalkers Resurrection | Training Mode, Romania stage | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Darwinia | The Garden island introduction | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Dash of Destruction | T-Rex level 1, Borderville | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>j</sup> | – | – |  |
| Days of Thunder Arcade | A Free Race at Las Vegas | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – | Menu backgrounds draw as flat grey shapes on black |
| Daytona USA | Pause menu over a Beginner race | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Dead Rising 2: Case West | Pause menu over the first fight | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>j</sup> | – | – |  |
| Dead Rising 2: Case Zero | The Still Creek safehouse | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>j</sup> | – | – |  |
| Dead Space Ignition | Pause menu over the first hack | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Deadlight | The first warehouse | 30 <sup>k</sup> | 30 <sup>k</sup> | 29 <sup>j</sup> | – | – |  |
| Death Tank | The tutorial round | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| DeathSpank | The first forest clearing | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>j</sup> | – | – |  |
| DeathSpank: The Baconing | The throne-room hub | 30 <sup>k</sup> | 30 <sup>i</sup> | 30 <sup>j</sup> | – | – |  |
| DeathSpank: Thongs of Virtue | The prison camp kitchen | 30 <sup>a</sup> | 30 <sup>j</sup> | 30 <sup>b</sup> | 30 <sup>a</sup> | – |  |
| Deep Black: Episode 1 | The tutorial docks | 179 <sup>k</sup> | 251 <sup>k</sup> | 183 <sup>j</sup> | – | – | Doesn't cap its own frame rate (see below) |
| Defender | Pause menu over wave 1 | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Defenders of Ardania | The tutorial map | 190 <sup>k</sup> | 272 <sup>k</sup> | 179 <sup>j</sup> | – | – | Doesn't cap its own frame rate (see below) |
| Defense Grid: The Awakening | The first map | 60 <sup>k</sup> | 60 <sup>k</sup> | 57 <sup>i</sup> | – | – | Runs at 52-60 fps rather than 60 |
| Defense Technica | Stage 01, the tutorial | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>i</sup> | – | – |  |
| Dig Dug | Pause menu over round 1 | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Discs of Tron | Pause menu over the first round | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – | – |  |
| Dogfight 1942 | The Midway runway tutorial | – | – | 200 <sup>i</sup> | – | – | Doesn't cap its own frame rate (see below) |
| Dollar Dash | The Boot Camp tutorial | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>i</sup> | – | – |  |
| Domino Master | A Straight game, the player's turn | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – | – |  |
| Doom | E1M1, the start | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – | – |  |
| Doom II | MAP01, Entryway | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Doritos Crash Course | USA 1, Safety First | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – | – | The player's avatar is never drawn in a level |
| Dragon's Lair | Pause menu over the game | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – |  |
| Dream Chronicles | The first dream room, under the tutorial dialog | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>i</sup> | – |  |
| Droplitz | Pause menu over the board | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – |  |
| DuckTales: Remastered | The Money Bin hallway, Scrooge idle | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – |  |
| Duke Nukem 3D | Hollywood Holocaust, the rooftop | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – |  |
| Duke Nukem: Manhattan Project | Pause menu over the first alley | 590 <sup>k</sup> | 574 <sup>k</sup> | 356 <sup>k</sup> | 600 <sup>i</sup> | – | Doesn't cap its own frame rate (see below) |
| Dungeon Defenders | The Tavern hub | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>i</sup> | – |  |
| Dungeon Fighter LIVE: Fall of Hendon Myre | The tutorial forest | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – |  |
| Dungeons & Dragons: Chronicles of Mystara | Pause menu over the first stage | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – |  |
| Dungeons & Dragons: Daggerdale | The first level, the mine yard | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>j</sup> | – | – | Says no save device is selected; plays on without saving |
| Dustforce | The Nexus hub at the Tutorial door | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – |  |
| E4: Every Extend Extra Extreme | The first stage in play | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – |  |
| Earthworm Jim HD | New Junk City, the start of the level | 57 <sup>b</sup> | 56 <sup>j</sup> | 60 <sup>a</sup> | 60 <sup>d</sup> | – |  |
| Ecco the Dolphin | Home Bay, the first level | 60 <sup>a</sup> | 60 <sup>j</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | – |  |
| Eets: Chowdown | Tutorial level 1 | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – |  |
| Elements of Destruction | Sunny Day Farm | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>i</sup> | – |  |
| Enclevement Experiment | Round 1 instructions | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – |  |
| EXIT | The training stage | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – |  |
| EXIT 2 | The training stage | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – |  |
| The Expendables 2 Videogame | Chapter 1, after the helicopter insertion | 30 <sup>k</sup> | 30 <sup>i</sup> | 30 <sup>k</sup> | – | – |  |
| Fable II Pub Games | The Fortune's Tower tutorial betting step | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – |  |
| The Fancy Pants Adventures | A Local Game, the opening room | 60 <sup>k</sup> | 60 <sup>i</sup> | 60 <sup>j</sup> | – | – |  |
| Far Cry 3: Blood Dragon | After the landing, under the first tutorial box | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>i</sup> | – |  |
| Far Cry Classic | Training, in the dark bunker tunnel | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>i</sup> | – | The Training load hung once in 4 runs |
| Feeding Frenzy | Stage 1, the angelfish idle | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – | A black box covers the HUD left of the score |
| Feeding Frenzy 2 | Story Mode level 1, the butterfly fish idle | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – | A black box covers the HUD left of the score |
| Fighting Vipers | Pause menu over the stage 1 fight | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – |  |
| Final Exam | The tutorial street | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>i</sup> | – |  |
| Final Fight: Double Impact | Final Fight stage 1, Guy idle at the start | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – |  |
| Flashback | The Titan jungle, by the waterfall | 30 <sup>b</sup> | 30 <sup>j</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | – |  |
| Flock! | The level-select hub over the island | 31 <sup>k</sup> | 31 <sup>k</sup> | 31 <sup>k</sup> | 31 <sup>i</sup> | – | Runs at about 31 fps rather than 30 |
| Foul Play | The prologue stage set, under the opening dialog | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – |  |
| Frogger | The arcade game, the frog waiting on the bank | 60 <sup>b</sup> | 60 <sup>j</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | – | Tested as the trial |
| Frogger 2 | Story mode, the first jungle island | 60 <sup>a</sup> | 60 <sup>j</sup> | 60 <sup>a</sup> | 60 <sup>b</sup> | – | Tested as the trial |
| Frogger: Hyper Arcade Edition | Tile Capture, a party game against three CPU frogs | 247 <sup>a</sup> | 239 <sup>j</sup> | 167 <sup>b</sup> | 256 <sup>a</sup> | – | Tested as the trial. Doesn't cap its own frame rate (see below) |
| From Dust | The first scene, the tribe on the night shore | 31 <sup>a</sup> | 32 <sup>j</sup> | 30 <sup>a</sup> | 41 <sup>a</sup> | – |  |
| FunTown Mahjong | The first hand, behind the rules panel | 328 <sup>k</sup> | 317 <sup>k</sup> | 197 <sup>k</sup> | 358 <sup>i</sup> | – | Doesn't cap its own frame rate (see below) |
| Galaga | Pause menu over stage 1 | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – |  |
| Galaga Legions | Adventure area 1 gameplay | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – |  |
| Galaga Legions DX | Pause menu over the first wave | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>i</sup> | – |  |
| Gatling Gears | The Bootcamp prologue, the mech idle | 138 <sup>k</sup> | 231 <sup>k</sup> | 129 <sup>j</sup> | 120 <sup>i</sup> | – | Doesn't cap its own frame rate (see below) |
| Gauntlet | Level 1, the player idle | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | 60 <sup>i</sup> | – |  |
| Gel: Set & Match | The Action Mode tutorial board | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | 60 <sup>i</sup> | – |  |
| Geometry Wars 3: Dimensions | Level 1, the ship idle on the sphere | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | 60 <sup>i</sup> | – |  |
| Geometry Wars: Retro Evolved | Pause menu over the arena | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | 60 <sup>i</sup> | – |  |
| Geometry Wars: Retro Evolved 2 | Deadline mode, the ship idle | – | – | 60 <sup>j</sup> | 60 <sup>i</sup> | – |  |
| Ghostbusters: Sanctum of Slime | The Training Day lobby | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | 60 <sup>i</sup> | – |  |
| Giana Sisters: Twisted Dreams | Level 1, the cavern | 30 <sup>k</sup> | 30 <sup>k</sup> | 30 <sup>j</sup> | 30 <sup>i</sup> | – |  |
| Gin Rummy | The card table | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | 60 <sup>i</sup> | – |  |
| Girl Fight | Pause menu over round 1 | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | 60 <sup>i</sup> | – |  |
| Guardian Heroes | Story mode, the tavern at the start of stage 1 | 60 <sup>a</sup> | 60 <sup>j</sup> | 60 <sup>b</sup> | 60 <sup>a</sup> | – | Tested as the trial |
| Guardians of Middle-Earth | Training match, first lesson card | 30 <sup>a</sup> | 30 <sup>j</sup> | 30 <sup>b</sup> | 30 <sup>a</sup> | – |  |
| Halo: Spartan Assault | Mission A-1, the outpost on an icy moon | 60 <sup>b</sup> | 60 <sup>j</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | – | Tested as the trial |
| Haunted House | The first room, Jacob on Spooky difficulty | 60 <sup>a</sup> | 60 <sup>j</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | – |  |
| Heavy Weapon: Atomic Tank | Mission 1, Tundra Flats | 60 <sup>b</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | – | Tested as the trial |
| Hydrophobia | Kate's apartment, first control | 30 <sup>b</sup> | 30 <sup>j</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | – |  |
| I Am Alive | First control on the ruined highway | 30 <sup>a</sup> | 30 <sup>j</sup> | 30 <sup>b</sup> | 30 <sup>a</sup> | – |  |
| Ion Assault | Echelon Territory, stage 1 | 60 <sup>b</sup> | 60 <sup>j</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | – |  |
| The King of Fighters '98 Ultimate Match | Arcade Play, the first fight | 60 <sup>a</sup> | 60 <sup>j</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | – |  |
| The King of Fighters 2002 Unlimited Match | Team Play, a CPU vs CPU team match | 60 <sup>b</sup> | 60 <sup>j</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | – | Tested as the trial |
| KOF SKY STAGE | Pause menu over stage 1 | 60 <sup>b</sup> | 60 <sup>j</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | – | Tested as the trial |
| Lara Croft and the Guardian of Light | The Temple of Light entrance, the first bomb prompt | 30 <sup>b</sup> | 30 <sup>j</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | – |  |
| The Legend of Korra | The Spirit World tutorial fight | 60 <sup>k</sup> | 60 <sup>i</sup> | 60 <sup>j</sup> | – | – |  |
| Marvel Puzzle Quest: Dark Reign | The first match board | 30 <sup>b</sup> | 30 <sup>j</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | – |  |
| Marvel vs. Capcom Origins | Arcade mode, pause menu over the first fight | 60 <sup>i</sup> | 60 <sup>j</sup> | 60 <sup>k</sup> | – | – |  |
| Masquerade: The Baubles of Doom | Medium, the town square after the opening movie | 60 <sup>i</sup> | 60 <sup>j</sup> | 60 <sup>k</sup> | – | – |  |
| Matt Hazard: Blood Bath and Beyond | The Hate Boat, the pool deck | 60 <sup>a</sup> | 60 <sup>j</sup> | 60 <sup>b</sup> | 60 <sup>a</sup> | – |  |
| The Maw | The crash site | 30 <sup>k</sup> | 30 <sup>i</sup> | 30 <sup>j</sup> | – | – |  |
| Max: The Curse of Brotherhood | New game, Max on the canyon ledge | 30 <sup>i</sup> | 30 <sup>j</sup> | 30 <sup>k</sup> | – | – |  |
| Mega Man 10 | Solar Man's stage, the first room | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>b</sup> | – | Tested as the trial |
| Mercury Hg | Discovery Mode, the tutorial board | 60 <sup>i</sup> | 60 <sup>j</sup> | 60 <sup>k</sup> | – | – |  |
| Merv Griffin's Crosswords | Local game, pause menu in round 1 | 60 <sup>i</sup> | 60 <sup>j</sup> | 60 <sup>k</sup> | – | – |  |
| Metal Slug 3 | Single player, pause menu in mission 1 | 60 <sup>i</sup> | 60 <sup>j</sup> | 60 <sup>k</sup> | – | – | Pausing early in mission 1 froze the game in 1 of 4 runs |
| Metal Slug XX | Combat Mission, pause menu in mission 1 | 60 <sup>i</sup> | 60 <sup>j</sup> | 60 <sup>k</sup> | – | – |  |
| Microbot | The first level, the bot idle | 30 <sup>i</sup> | 30 <sup>j</sup> | 30 <sup>k</sup> | – | – |  |
| Might & Magic: Clash of Heroes | A Quick Battle board | 60 <sup>k</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Military Madness: Nectaris | Normal campaign, the first lunar map | 60 <sup>i</sup> | 60 <sup>j</sup> | 60 <sup>k</sup> | – | – |  |
| Minecraft: Story Mode - Episode 1 | Trial, free roam in the treehouse | 30 <sup>i</sup> | 30 <sup>j</sup> | 30 <sup>k</sup> | – | – |  |
| Minecraft: Xbox 360 Edition | New Peaceful world, the player idle by a lake | 60 <sup>i</sup> | 60 <sup>j</sup> | 60 <sup>k</sup> | – | – |  |
| Minesweeper Flags | Game against the CPU, pause menu over the board | 60 <sup>i</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | – | – |  |
| Missile Command | A game in progress, pause menu over the bases | 60 <sup>i</sup> | 60 <sup>j</sup> | 60 <sup>k</sup> | – | – |  |
| Monaco: What's Yours Is Mine | Trial, The Prison Break, the Locksmith in his cell | 60 <sup>i</sup> | – | 60 <sup>k</sup> | – | – |  |
| Monday Night Combat | Exhibition Blitz, the Assault in the spawn room | 60 <sup>i</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | – | – |  |
| Monkey Island 2: LeChuck's Revenge Special Edition | New game, Guybrush and Largo on the bridge | 60 <sup>i</sup> | 60 <sup>j</sup> | 60 <sup>k</sup> | – | – |  |
| MONOPOLY DEAL | Tutorial, the first page over the card table | 60 <sup>i</sup> | 60 <sup>j</sup> | 60 <sup>k</sup> | – | – |  |
| MONOPOLY PLUS | Classic rules against the AI, the city board | 60 <sup>i</sup> | 60 <sup>j</sup> | 60 <sup>k</sup> | – | – |  |
| Monster Jam Battlegrounds | Forest event, the truck at the start line | 60 <sup>i</sup> | 60 <sup>j</sup> | 60 <sup>k</sup> | – | – |  |
| Mortal Kombat Arcade Kollection | Mortal Kombat, the attract loop | 54 <sup>a</sup> | 54 <sup>j</sup> | 54 <sup>a</sup> | 52 <sup>a</sup> | – | Runs at 54, the original arcade board's rate |
| Mr. DRILLER Online | Pause menu over the India stage | 60 <sup>i</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | – | – |  |
| Ms. Splosion Man | Level 1-1, the lab platform | 30 <sup>i</sup> | 30 <sup>k</sup> | 30 <sup>k</sup> | – | – |  |
| Mutant Storm Empire | Results panel over the live arena | 60 <sup>i</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | – | – |  |
| Mutant Storm Reloaded | Pause menu over the first room | 60 <sup>i</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | – | – |  |
| N+ | Pause menu over Episode 0, Level 0 | 60 <sup>i</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | – | – |  |
| Narco Terror | The first level, the junkyard | 30 <sup>i</sup> | 30 <sup>k</sup> | 30 <sup>k</sup> | – | – |  |
| Naughty Bear: Panic in Paradise | "Punish Cuddles", the resort | 60 <sup>i</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | – | – |  |
| NBA Jam | Play Now, Celtics vs Lakers in a live game | 60 <sup>a</sup> | 60 <sup>j</sup> | 60 <sup>b</sup> | 60 <sup>a</sup> | – | Tested as the trial |
| NBA Jam: On Fire Edition | Jam Now, a game in the Heat arena | 60 <sup>b</sup> | 60 <sup>j</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | – |  |
| NBA Unrivaled | Exhibition, CPU play around the idle player | 60 <sup>i</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | – | – |  |
| NEOGEO BATTLE COLISEUM | Pause menu over the first CPU fight | 60 <sup>i</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | – | – |  |
| NEW RALLY-X | Pause menu over round 1 | 60 <sup>i</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | – | – |  |
| Nexuiz | Start menu over a match on Tension | 31 <sup>i</sup> | 31 <sup>k</sup> | 31 <sup>k</sup> | – | – | Runs at about 31 fps rather than 30 |
| NFL Blitz | The first tip card over the field | 60 <sup>i</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | – | – |  |
| NiGHTS into dreams... | Pause menu over the first course | 30 <sup>i</sup> | 30 <sup>k</sup> | 30 <sup>k</sup> | – | – |  |
| NIN2-JUMP | Spring stage 1 | 60 <sup>i</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | – | – |  |
| Novadrome | Wrecking Ball event, CPU drones fighting | 43 <sup>i</sup> | 60 <sup>k</sup> | 40 <sup>k</sup> | – | – | Drops to 40-48 fps when a fight passes about 11,000 draws (one run of two held 60) |
| Omega Five | Pause menu over stage 1 | 60 <sup>i</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | – | – |  |
| Orcs Must Die! | The Hallway, the first level | 30 <sup>b</sup> | 30 <sup>j</sup> | 30 <sup>a</sup> | 30 <sup>a</sup> | – |  |
| Outland | The opening, the treehouse | 60 <sup>i</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | – | – |  |
| Outpost Kaloki X | The first tutorial message over the station | 60 <sup>i</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | – | – |  |
| Pacific Rim | Pause menu over the tutorial battle | 60 <sup>i</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| PAC-MAN | Pause menu over the maze | 60 <sup>i</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | – | – |  |
| PAC-MAN Championship Edition | Championship Mode, the replay after the run | 60 <sup>b</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | – | Tested as the trial |
| Panzer General: Allied Assault | The tutorial board | 60 <sup>i</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Peggle | Stage 1-1, the board before the first shot | 60 <sup>i</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Peggle 2 | The first board, under the tutorial bubble | 30 <sup>i</sup> | 30 <sup>k</sup> | 30 <sup>j</sup> | – | – |  |
| Penny Arcade Adventures: Episode One | Pause menu over the yard | 60 <sup>i</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Penny Arcade Adventures: Episode Two | Tycho's dialog over the suburb | 60 <sup>i</sup> | – | 60 <sup>j</sup> | – | – |  |
| Perfect Dark | The Carrington Institute | 60 <sup>i</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Phantasy Star II | The intro text | 60 <sup>i</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Phantom Breaker: Battle Grounds | Pause menu over stage 1 | 60 <sup>i</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Pid | The first area | 196 <sup>i</sup> | 220 <sup>k</sup> | 152 <sup>j</sup> | – | – | Doesn't cap its own frame rate (see below) |
| The Pinball Arcade | Arabian Nights, ball 1 | 60 <sup>i</sup> | 60 <sup>k</sup> | 53 <sup>j</sup> | – | – |  |
| Pinball FX | Pause menu over the Speed Machine table | 60 <sup>i</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Pinball FX2 | The Secrets of the Deep table's attract tour | 60 <sup>i</sup> | – | 60 <sup>k</sup> | – | – |  |
| Pirates vs Ninjas Dodgeball | Pause menu over Booty Island | 60 <sup>i</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Plants vs. Zombies | Level 1-1, the tutorial lawn | 60 <sup>i</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Poker Night at the Inventory 2 | The tutorial card over the table | 30 <sup>i</sup> | 30 <sup>k</sup> | 30 <sup>j</sup> | – | – |  |
| Poker Smash | The Action Mode tutorial board | 201 <sup>i</sup> | 330 <sup>k</sup> | 223 <sup>j</sup> | – | – | Doesn't cap its own frame rate (see below) |
| Polar Panic | Pause menu over Chapter 1, Stage 1 | 60 <sup>i</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Pool Nation | A Free Play table | 60 <sup>i</sup> | 60 <sup>k</sup> | 50 <sup>j</sup> | – | – |  |
| Portal: Still Alive | The first test chamber, at the first portal | 30 <sup>i</sup> | 30 <sup>k</sup> | 30 <sup>j</sup> | – | – |  |
| PowerUp Forever | Pause menu over Arcade mode | 30 <sup>i</sup> | 30 <sup>k</sup> | 30 <sup>j</sup> | – | – |  |
| Prince of Persia Classic | Dungeon level 1 | 60 <sup>i</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Prison Architect: Xbox 360 Edition | Prison Stories chapter 1, the canteen | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>b</sup> | 30 <sup>a</sup> | – | Tested as the trial |
| Puddle | Pause panel over Coffee Break | 60 <sup>i</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Putty Squad | The tutorial card over the Training Gym | 33 <sup>i</sup> | 33 <sup>k</sup> | 33 <sup>j</sup> | – | – | Runs at about 33 fps in the level rather than 30 |
| Puzzle Arcade | The 35-piece jigsaw board (trial) | 50 <sup>i</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – | Runs at 45-52 fps against its 60 cap |
| PUZZLE BOBBLE Live! | Pause menu over zone A-1 | 60 <sup>i</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Puzzle Chronicles | The tutorial prompt over the village map | 600 <sup>i</sup> | 744 <sup>k</sup> | 482 <sup>j</sup> | – | – | Doesn't cap its own frame rate (see below) |
| Puzzle Quest 2 | A Quick Battle board | 676 <sup>i</sup> | 711 <sup>k</sup> | 473 <sup>j</sup> | – | – | Doesn't cap its own frame rate (see below) |
| Puzzle Quest: Challenge of the Warlords | An Instant Action battle board | 58 <sup>i</sup> | – | 54 <sup>j</sup> | – | – | Some menus run at 30-55 fps |
| Puzzle Quest: Galactrix | A Quick Battle board | 327 <sup>i</sup> | 349 <sup>k</sup> | 213 <sup>j</sup> | – | – | Doesn't cap its own frame rate (see below) |
| Puzzlegeddon | The Basics tutorial board | 60 <sup>i</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| QIX++ | Pause menu over Section 1 | 60 <sup>i</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Quake Arena Arcade | Pause menu over the training arena | 60 <sup>i</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – | The arena is washed out (pinkish-white) |
| Quantum Conundrum | The first room | 30 <sup>i</sup> | 30 <sup>k</sup> | 30 <sup>j</sup> | – | – |  |
| Quarrel | A Quick Match, waiting for the player | 60 <sup>i</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Radiant Silvergun | Pause menu over Arcade stage 3A | 60 <sup>i</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | – | – | Play runs at about 30 fps at the start |
| Rainbow Islands: Towering Adventure! | Stage 1, the opening dialog | 60 <sup>i</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Raskulls | Pause menu over the first Story level | 60 <sup>i</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | – | – |  |
| The Raven: Legacy of a Master Thief | Chapter 1, the train compartment | – | 60 <sup>i</sup> | – | – | – |  |
| Rayman 3 HD | The opening forest tunnel | 60 <sup>i</sup> | 60 <sup>k</sup> | 60 <sup>k</sup> | – | – |  |
| RAYSTORM HD | Pause menu over stage 1 | 60 <sup>i</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| R.B.I. Baseball 14 | Bottom of the 1st, waiting for the pitch | 60 <sup>i</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Realms of Ancient War | The Mausoleum Ruins, the first level | 30 <sup>i</sup> | 30 <sup>k</sup> | 30 <sup>k</sup> | – | – |  |
| R.I.P.D. The Game | Pause menu over the first match | 58 <sup>i</sup> | 60 <sup>k</sup> | 58 <sup>j</sup> | – | – | Play runs at 40-46 fps |
| RISK: Factions | The campaign board | 30 <sup>i</sup> | – | 30 <sup>j</sup> | – | – |  |
| R-Type Dimensions | R-Type stage 1, in 3D | 43 <sup>a</sup> | 60 <sup>j</sup> | 41 <sup>a</sup> | 60 <sup>a</sup> | – |  |
| Rez HD | Pause menu over Area 1 | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>b</sup> | 60 <sup>a</sup> | – |  |
| RISK | World Domination, a game between three computer players | 60 <sup>c</sup> | 60 <sup>j</sup> | 60 <sup>k</sup> | – | – | Tested as the trial |
| RoboBlitz | Karl's workshop, first control | 30 <sup>a</sup> | 30 <sup>j</sup> | 30 <sup>b</sup> | 30 <sup>a</sup> | – |  |
| Sam & Max: Beyond Time and Space | Episode 1, first control in the office | 60 <sup>b</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | – | Tested as the trial |
| Samurai Shodown II | Round 1, paused | 60 <sup>a</sup> | 60 <sup>j</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | – |  |
| Scarygirl | Scarygirl's tree house, first control | 30 <sup>a</sup> | 30 <sup>a</sup> | 30 <sup>b</sup> | 30 <sup>a</sup> | – | Tested as the trial |
| The Secret of Monkey Island: Special Edition | New game, Guybrush on the dock at night | 60 <sup>i</sup> | 60 <sup>j</sup> | – | – | – |  |
| SEGA Bass Fishing | Arcade Mode, the Lodge | 60 <sup>a</sup> | 60 <sup>j</sup> | 60 <sup>b</sup> | 60 <sup>a</sup> | – |  |
| Serious Sam 3: BFE | Broken Wings demo, the Cairo park | 16 <sup>b</sup> | 13 <sup>j</sup> | 6 <sup>d</sup> | 11 <sup>d</sup> | – | Tested as the trial. The buildings behind the park can render solid black, and the level runs at about 15 on the M4 Macs and 6 on the M1 Max |
| The Simpsons Arcade Game | Pause menu over Stage 1, Downtown | – | 60 <sup>i</sup> | 60 <sup>k</sup> | – | – |  |
| Snoopy Flying Ace | Mission 1, the Frozen Fjord ring race | 31 <sup>a</sup> | 31 <sup>j</sup> | 31 <sup>b</sup> | 31 <sup>a</sup> | – | Tested as the trial |
| Sonic & Knuckles | Mushroom Hill Zone, act 1 | 60 <sup>a</sup> | 60 <sup>j</sup> | 60 <sup>b</sup> | 60 <sup>a</sup> | – |  |
| SoulCalibur II HD Online | Arcade fight, Mitsurugi vs Cassandra | 60 <sup>a</sup> | 60 <sup>j</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | – |  |
| The Splatters | Become a Talent, level 1 | 60 <sup>k</sup> | 60 <sup>i</sup> | 60 <sup>k</sup> | – | – |  |
| Star Raiders | Mission 1, the turret cockpit | 30 <sup>k</sup> | 30 <sup>i</sup> | 30 <sup>j</sup> | – | – |  |
| State of Decay | Pause menu over the opening campsite fight | 31 <sup>k</sup> | 31 <sup>i</sup> | 31 <sup>j</sup> | – | – | Much of the 3D scene is a flat lavender-blue; runs at about 31 fps rather than 30 |
| Storm | Spring Day 01, under the welcome sign | 60 <sup>k</sup> | 60 <sup>i</sup> | 60 <sup>j</sup> | – | – |  |
| Street Fighter II' Hyper Fighting | Training, Ryu against Ryu, idle | 60 <sup>k</sup> | 60 <sup>i</sup> | 60 <sup>j</sup> | – | – |  |
| Street Trace: NYC | Pause menu over a Takedown match | 161 <sup>k</sup> | 245 <sup>i</sup> | 180 <sup>j</sup> | – | – | Doesn't cap its own frame rate (see below) |
| Streets of Rage 2 | Pause menu over stage 1 | 60 <sup>k</sup> | 60 <sup>i</sup> | 60 <sup>j</sup> | – | – |  |
| Super Contra | Pause menu over stage 1 | 60 <sup>k</sup> | 60 <sup>i</sup> | 60 <sup>j</sup> | – | – |  |
| Super Meat Boy | Level 1-1, idle | 60 <sup>k</sup> | 60 <sup>i</sup> | 60 <sup>j</sup> | – | – |  |
| Super Puzzle Fighter II Turbo HD Remix | Pause menu over Arcade mode | 60 <sup>i</sup> | 60 <sup>k</sup> | 60 <sup>j</sup> | – | – |  |
| Super Street Fighter II Turbo HD Remix | Training mode, Ryu vs Ken | 60 <sup>a</sup> | 60 <sup>j</sup> | 60 <sup>b</sup> | 60 <sup>a</sup> | – |  |
| Super Time Force | The HQ dialog after the intro | 60 <sup>k</sup> | 60 <sup>i</sup> | 60 <sup>j</sup> | – | – |  |
| Swarm | Level 1, the swarm idle at the start | 60 <sup>k</sup> | 60 <sup>i</sup> | 60 <sup>j</sup> | – | – |  |
| Switchball | Sky World level 1, the ball at rest | 28 <sup>k</sup> | 27 <sup>i</sup> | 27 <sup>j</sup> | – | – | Runs at about 27 fps on every screen |
| Syberia | The Valadilene inn lobby, the first room | 60 <sup>k</sup> | 60 <sup>i</sup> | 60 <sup>j</sup> | – | – |  |
| Syberia II | The train compartment, the first room | 60 <sup>k</sup> | 60 <sup>i</sup> | 60 <sup>j</sup> | – | – |  |
| Takedown: Red Sabre | The Killhouse training mission | 30 <sup>k</sup> | 30 <sup>i</sup> | 30 <sup>j</sup> | – | – | The loading screen is corrupted |
| Tales from Space: Mutant Blobs Attack | Level 1, the dorm room | 9 <sup>k</sup> | 60 <sup>i</sup> | 60 <sup>k</sup> | – | – |  |
| Tales from the Borderlands | The main menu over the desert scene | 30 <sup>k</sup> | 30 <sup>i</sup> | 30 <sup>j</sup> | – | – |  |
| Tecmo Bowl Throwback | Pause menu over a Preseason game | 60 <sup>k</sup> | 60 <sup>i</sup> | 60 <sup>j</sup> | – | – |  |
| Teenage Mutant Ninja Turtles 1989 Arcade | Pause menu over Scene 1 | 30 <sup>k</sup> | 60 <sup>a</sup> | 30 <sup>k</sup> | 60 <sup>a</sup> | – |  |
| Teenage Mutant Ninja Turtles: Out of the Shadows | The Prelude, April's warehouse loft | – | 30 <sup>i</sup> | – | – | – |  |
| Teenage Mutant Ninja Turtles: Turtles in Time Re-Shelled | Story scene 1, Big Apple 3 AM | 140 <sup>k</sup> | 183 <sup>i</sup> | 116 <sup>j</sup> | – | – | Doesn't cap its own frame rate (see below) |
| Tempest | Pause menu over Evolved wave 1 | 60 <sup>k</sup> | 60 <sup>i</sup> | 60 <sup>j</sup> | – | – |  |
| Tetris Splash | The Marathon tutorial board | 519 <sup>k</sup> | 567 <sup>i</sup> | 376 <sup>j</sup> | – | – | Doesn't cap its own frame rate (see below) |
| Texas Cheat'em | Pause menu over a Career match | – | 60 <sup>i</sup> | – | – | – |  |
| Texas Hold 'em | A Tournament table | 60 <sup>k</sup> | 60 <sup>i</sup> | 60 <sup>j</sup> | – | – | Standard Game stops responding after the bankroll summary |
| Things on Wheels | The Prologue sandbox | 60 <sup>k</sup> | 60 <sup>i</sup> | 60 <sup>k</sup> | – | – |  |
| Thunder Wolves | Mission 1 | 141 <sup>k</sup> | 126 <sup>i</sup> | 88 <sup>k</sup> | – | – | Doesn't cap its own frame rate (see below) |
| Ticket to Ride | The tutorial board | 60 <sup>k</sup> | 60 <sup>i</sup> | 60 <sup>k</sup> | – | – |  |
| Time Pilot | Pause menu over stage 1 | 60 <sup>k</sup> | 60 <sup>i</sup> | 60 <sup>k</sup> | – | – |  |
| TiQal | The first stage | 60 <sup>k</sup> | 60 <sup>i</sup> | 60 <sup>k</sup> | – | – |  |
| TNT Racers | Pause menu over the tutorial race | 60 <sup>k</sup> | 60 <sup>i</sup> | 60 <sup>j</sup> | – | – | About 15 s of white frames at start-up |
| Torchlight | The town of Torchlight | 60 <sup>k</sup> | 60 <sup>i</sup> | 60 <sup>k</sup> | – | – |  |
| Tour de France 2009 | A stage race, the peloton | 60 <sup>k</sup> | 60 <sup>i</sup> | 60 <sup>k</sup> | – | – |  |
| Tower Bloxx Deluxe | A Quick Game | 60 <sup>k</sup> | 60 <sup>i</sup> | 60 <sup>k</sup> | – | – |  |
| Trials Evolution | First career event, on the start ramp | 60 <sup>b</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | – |  |
| Trials Fusion | Training Program 1, at the start line | 60 <sup>a</sup> | 60 <sup>b</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | – | A flat brown patch covers part of the track, and white specks show along some edges |
| Trials HD | Tutorial track, at the start gate | 60 <sup>a</sup> | 60 <sup>j</sup> | 60 <sup>b</sup> | 60 <sup>a</sup> | – |  |
| TRON | Pause menu over the first stage | 60 <sup>k</sup> | 60 <sup>i</sup> | 60 <sup>j</sup> | – | – | The arcade game itself runs at about 30 fps |
| The UnderGarden | The first level, the cavern | 60 <sup>k</sup> | 60 <sup>i</sup> | 60 <sup>k</sup> | – | – |  |
| Virtua Fighter 2 | Pause menu over the first Arcade fight | 60 <sup>a</sup> | 60 <sup>j</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | – |  |
| Virtual-On Oratorio Tangram | Observer mode CPU match, paused | 60 <sup>a</sup> | 60 <sup>j</sup> | 60 <sup>a</sup> | 60 <sup>a</sup> | – |  |
| The Walking Dead | Episode 1, after the opening | 30 <sup>k</sup> | 30 <sup>i</sup> | 30 <sup>k</sup> | – | – |  |
| The Walking Dead: Michonne | Episode 1, the bushes | 30 <sup>k</sup> | 30 <sup>i</sup> | 30 <sup>k</sup> | – | – |  |
| The Walking Dead: Season Two | Episode 1, the opening | 30 <sup>k</sup> | 30 <sup>i</sup> | 30 <sup>k</sup> | – | – |  |
| The War of the Worlds | The first gameplay, among the wreckage | 60 <sup>k</sup> | 60 <sup>i</sup> | 60 <sup>k</sup> | – | – |  |
| The Wolf Among Us | Episode 1, the opening | 30 <sup>k</sup> | 30 <sup>i</sup> | 30 <sup>k</sup> | – | – |  |

Every figure in the tables comes from a test where the game was still running
at the end and hit no GPU error. Notes list the problems still open in these games;
problems fixed before these runs are not listed.

Mafia II, Saints Row IV, 50 Cent: Blood on the Sand, Juiced 2: Hot Import
Nights, Blood Bowl, AFL Live, Dark, Darkest of Days, Darksiders and Darksiders
II, Gray Matter, Handball 16, History: Great Battles Medieval, Hunter's Trophy 2
and Iron Sky: Invasion don't limit their own frame rate, so they run as fast as the Mac allows, and the table measures them that way. To hold them at 60, set **Uncapped games** to **60 FPS** in the
Graphics settings. Frogger: Hyper Arcade Edition doesn't limit its frame rate
either. The game-select screen of Worms Collection is uncapped in
the same way, but the Worms menu the test measures holds 60.

## Intel Macs (Mac Pro 2019, x86_64 + AMD RX 6900 XT)

Intel Macs use the `x86_64` JIT and discrete AMD Metal drivers, so compatibility and scaling are tracked separately from Apple Silicon. Measured December 18–20, 2026 on a 2019 Mac Pro (16-core Xeon W-3245M, AMD Radeon RX 6900 XT, 192 GB RAM) with **macXenos 1.3 / 1.3.1** (`release/1.3` keys **j** and **k**): 426 titles at 1x plus 80 flagship titles at 2x (1440p) and 3x (4K).

- `*` Scripted controller did not reach the scene draw floor before measurement (measured on menu/intro with 0 GPU faults).
- `†` Hit AMD Metal GPU timeout/fault during gameplay load (see Notes).

| Game | 1x | 2x | 3x | Notes |
| --- | ---: | ---: | ---: | --- |
| 007 Legends | 60 <sup>j</sup> | – | – |  |
| 007: Blood Stone | 30 <sup>j</sup> | – | – |  |
| 007: Quantum of Solace | 30 <sup>j</sup> | – | – |  |
| 2006 FIFA World Cup Germany | 60 <sup>k</sup> | – | – |  |
| 2010 FIFA World Cup South Africa | 60 <sup>k</sup> | – | – |  |
| 2014 FIFA World Cup Brazil | 60 <sup>k</sup> | – | – |  |
| 50 Cent: Blood on the Sand | 125 <sup>j</sup> | 122 <sup>j</sup> | 81 <sup>j</sup> | Doesn't cap its own frame rate |
| Ace Combat 6: Fires of Liberation | 30 <sup>j</sup> | – | – |  |
| Ace Combat: Assault Horizon | 30 <sup>j</sup> | – | – |  |
| Adventure Time: Explore the Dungeon Because I Don't Know! | 60 <sup>k</sup> | – | – |  |
| Adventure Time: Finn & Jake Investigations | 30 <sup>k</sup> | – | – |  |
| Adventure Time: The Secret of the Nameless Kingdom | 60 <sup>k</sup> | – | – |  |
| AFL Live | 96 <sup>k</sup> | – | – | Doesn't cap its own frame rate |
| AFL Live 2 | 30 <sup>k</sup> | – | – |  |
| Afro Samurai | 30 <sup>j</sup> | – | – |  |
| Alan Wake | 30 <sup>j</sup> | 30 <sup>j</sup> | 30 <sup>j</sup> |  |
| Army of Two | 30 <sup>k</sup> | – | – |  |
| Assassin's Creed | 30 <sup>j</sup> | 30 <sup>j</sup> | 30 <sup>j</sup> |  |
| Assassin's Creed II | 30 <sup>j</sup> | 30 <sup>j</sup> | 30 <sup>j</sup> |  |
| Assassin's Creed III | 60 <sup>j</sup> | 60 <sup>j</sup> | 50 <sup>j</sup> |  |
| Banjo-Kazooie: Nuts & Bolts | 30 <sup>j</sup> | – | – |  |
| Batman: Arkham Asylum | 30 <sup>j</sup> | 30 <sup>j</sup> | 30 <sup>j</sup> |  |
| Batman: Arkham Origins | 30 <sup>j</sup> | 30 <sup>j</sup> | 30 <sup>j</sup> |  |
| Battlefield 3 | † <sup>j</sup> | † <sup>j</sup> | † <sup>j</sup> | Hit AMD Metal GPU timeout fault during gameplay load (guest stopped presenting) |
| Battlefield: Bad Company | 30 <sup>j</sup> | – | – |  |
| Bayonetta | 60 <sup>j</sup> | 60 <sup>j</sup> | 60 <sup>j</sup> |  |
| Beautiful Katamari | 60 <sup>j</sup> | – | – |  |
| Bionic Commando | 60 <sup>j</sup> | – | – |  |
| BioShock | 30 <sup>j</sup> | 30 <sup>j</sup> | 30 <sup>j</sup> |  |
| BioShock 2 | 30 <sup>j</sup> | 30 <sup>j</sup> | 30 <sup>j</sup> |  |
| Birds of Steel | 50 <sup>k</sup> | – | – |  |
| Black College Football: The Xperience | 30 <sup>k</sup> | – | – |  |
| Blades of Time | 30 <sup>k</sup> | – | – |  |
| Bladestorm: The Hundred Years' War | 30 <sup>k</sup> | – | – |  |
| BlazBlue: Calamity Trigger | 60 <sup>k</sup> | – | – |  |
| BlazBlue: Continuum Shift Extend | 60 <sup>k</sup> | – | – |  |
| Blazing Angels 2: Secret Missions of WWII | – | – | – | Guest stopped presenting prior to measurement (0 GPU faults) |
| Blazing Angels: Squadrons of WWII | 60 <sup>k</sup> | – | – |  |
| Blitz: The League | 60 <sup>k</sup> | – | – |  |
| Blitz: The League II | 60 <sup>j</sup> | – | – |  |
| Blood Bowl | 86 <sup>j</sup> | 94 <sup>j</sup> | 86 <sup>j</sup> | Doesn't cap its own frame rate |
| Blood Drive | 30 <sup>k</sup> | – | – |  |
| Bloodbath | 30 <sup>k</sup> | – | – |  |
| Blue Dragon | 30 <sup>k</sup> | – | – |  |
| Blur | 30 <sup>j</sup> | 30 <sup>j</sup> | 30 <sup>j</sup> |  |
| Brothers in Arms: Hell's Highway | 30 <sup>j</sup> | – | – |  |
| Bully: Scholarship Edition | 60 <sup>j</sup> | 60 <sup>j</sup> | 55 <sup>j</sup> |  |
| Burnout Paradise | 30 <sup>j</sup> | 50 <sup>j</sup> | 36 <sup>j</sup> |  |
| Burnout Revenge | 60 <sup>j</sup> | – | – |  |
| Cabela's Big Game Hunter 2010 | 30 <sup>j</sup> | – | – |  |
| Call of Duty 2 | 60 <sup>j</sup> | 60 <sup>j</sup> | 60 <sup>j</sup> |  |
| Call of Duty 3 | 60 <sup>j</sup> | – | – |  |
| Call of Duty 4: Modern Warfare | 45 <sup>j</sup> | 60 <sup>j</sup> | 60 <sup>j</sup> |  |
| Call of Duty: Black Ops | 60 <sup>j</sup> | 57 <sup>j</sup> | 59 <sup>j</sup> |  |
| Call of Duty: Black Ops II | 60 <sup>j</sup> | 60 <sup>j</sup> | 60 <sup>j</sup> |  |
| Call of Duty: Ghosts | 60 <sup>j</sup> | – | – |  |
| Call of Duty: Modern Warfare 2 | 44 <sup>j</sup> | 40 <sup>j</sup> | 44 <sup>j</sup> |  |
| Call of Duty: Modern Warfare 3 | 53 <sup>j</sup> | 53 <sup>j</sup> | 57 <sup>j</sup> |  |
| Call of Juarez | 60 <sup>k</sup> | – | – |  |
| Call of Juarez: Bound in Blood | 60 <sup>j</sup> | – | – |  |
| Capcom Digital Collection | 60 <sup>k</sup> | – | – |  |
| Captain America: Super Soldier | 60 <sup>j</sup> | – | – |  |
| Carrier Command: Gaea Mission | 60 <sup>k</sup> | – | – |  |
| Cartoon Network: Punch Time Explosion XL | 60 <sup>k</sup> | – | – |  |
| Catherine | 30 <sup>k</sup> | – | – |  |
| Champion Jockey: G1 Jockey & Gallop Racer | 30 <sup>k</sup> | – | – |  |
| Chaotic: Shadow Warriors | 60 <sup>k</sup> | – | – |  |
| Chikyuu Boueigun 4 (Earth Defense Force 4, Japan) | 25 <sup>k</sup> | – | – |  |
| Child of Eden | 60 <sup>k</sup> | – | – |  |
| Chromehounds | 60 <sup>j</sup> | – | – |  |
| Civil War: A Nation Divided | 30 <sup>k</sup> | – | – |  |
| Civilization Revolution | 59 <sup>k</sup> | – | – |  |
| Clash of the Titans: The Videogame | 30 <sup>j</sup> | – | – |  |
| Clive Barker's Jericho | 60 <sup>j</sup> | – | – |  |
| Command & Conquer: Red Alert 3 | 30 <sup>k</sup> | – | – |  |
| Conan | 18 <sup>k</sup> | – | – |  |
| Condemned: Criminal Origins | 44 <sup>k</sup> | – | – |  |
| Conflict: Denied Ops | 30 <sup>k</sup> | – | – |  |
| Crackdown | 30 <sup>k</sup> | – | – |  |
| Crackdown 2 | 30 <sup>k</sup> | – | – |  |
| Crash Time 4: The Syndicate | 30 <sup>k</sup> | – | – |  |
| Crash Time 5: Undercover | 30 <sup>k</sup> | – | – |  |
| Crash Time: Autobahn Pursuit | 30 <sup>k</sup> | – | – |  |
| Crash: Mind over Mutant | 30 <sup>k</sup> | – | – |  |
| Create | 30 <sup>k</sup> | – | – |  |
| Cross Channel: In Memory of All People | 60 <sup>k</sup> | – | – |  |
| Crysis 2 | 31 <sup>j</sup> | 31 <sup>j</sup> | 31 <sup>j</sup> | 1x, 2x, and 3x clean (0 faults after >=3x discrete resolve-split fix) |
| Crysis 3 | 31 <sup>j</sup> | 31 <sup>j</sup> | 31 <sup>j</sup> |  |
| CSI: Deadly Intent | 60 <sup>k</sup> | – | – |  |
| CSI: Fatal Conspiracy | 60 <sup>k</sup> | – | – |  |
| Dante's Inferno | 60 <sup>j</sup> | 60 <sup>j</sup> | 60 <sup>j</sup> |  |
| Dark | 188 <sup>k</sup> | – | – | Doesn't cap its own frame rate |
| Dark Messiah of Might and Magic: Elements | 30 <sup>k</sup> | – | – |  |
| Dark Sector | 60 <sup>k</sup> | – | – |  |
| Dark Souls | 30* <sup>j</sup> | 30* <sup>j</sup> | 30* <sup>j</sup> | `*` scripted route did not reach draw floor before measurement (menu/intro reading, 0 GPU faults) |
| Dark Souls II | 60 <sup>j</sup> | 60 <sup>j</sup> | 60 <sup>j</sup> |  |
| Dark Void | 30 <sup>k</sup> | – | – |  |
| Darkest of Days | 70 <sup>j</sup> | 142 <sup>j</sup> | 81 <sup>j</sup> | Doesn't cap its own frame rate |
| Darksiders | 117 <sup>j</sup> | 100 <sup>j</sup> | 76 <sup>j</sup> | Doesn't cap its own frame rate |
| Darksiders II | 31 <sup>k</sup> | – | – |  |
| Dead or Alive 4 | 60 <sup>j</sup> | – | – |  |
| Dead or Alive 5 | 60 <sup>j</sup> | – | – |  |
| Dead or Alive Xtreme 2 | 30 <sup>k</sup> | – | – |  |
| Dead Rising | 30* <sup>j</sup> | 30 <sup>j</sup> | 30 <sup>j</sup> | `*` scripted route did not reach draw floor before measurement (menu/intro reading, 0 GPU faults) |
| Dead Rising 2: Off the Record | 30 <sup>k</sup> | – | – |  |
| Dead Space | 30 <sup>j</sup> | 30 <sup>j</sup> | 30 <sup>j</sup> |  |
| Dead Space 2 | 30 <sup>j</sup> | 30 <sup>j</sup> | 30 <sup>j</sup> |  |
| Dead Space 3 | 30 <sup>k</sup> | – | – |  |
| Dead to Rights: Retribution | 30* <sup>j</sup> | 30* <sup>j</sup> | 30* <sup>j</sup> | `*` scripted route did not reach draw floor before measurement (menu/intro reading, 0 GPU faults) |
| Def Jam: Icon | 30 <sup>j</sup> | – | – |  |
| Deus Ex: Human Revolution | 30 <sup>j</sup> | 30* <sup>j</sup> | 30* <sup>j</sup> | `*` scripted route did not reach draw floor before measurement (menu/intro reading, 0 GPU faults) |
| Devil May Cry 4 | 60* <sup>j</sup> | 30 <sup>j</sup> | 30 <sup>j</sup> | `*` scripted route did not reach draw floor before measurement (menu/intro reading, 0 GPU faults) |
| Diablo III | 60 <sup>j</sup> | 60 <sup>j</sup> | 60 <sup>j</sup> |  |
| Dishonored | 30 <sup>j</sup> | 30* <sup>j</sup> | 30* <sup>j</sup> | `*` scripted route did not reach draw floor before measurement (menu/intro reading, 0 GPU faults) |
| Doom 3: BFG Edition | 60 <sup>j</sup> | 60 <sup>j</sup> | 60 <sup>j</sup> |  |
| Dragon Age II | 30 <sup>j</sup> | – | – |  |
| Dragon Age: Origins | 30 <sup>j</sup> | – | – |  |
| Dragon Age: Origins - Awakening | 30 <sup>j</sup> | – | – |  |
| Dynasty Warriors 6 | 60 <sup>j</sup> | – | – |  |
| Dynasty Warriors 7 | 60 <sup>j</sup> | – | – |  |
| Earth Defense Force 2017 | 60 <sup>k</sup> | – | – |  |
| Earth Defense Force 2025 | 25 <sup>k</sup> | – | – |  |
| Earth Defense Force: Insect Armageddon | 30 <sup>k</sup> | – | – |  |
| Eat Lead: The Return of Matt Hazard | 30 <sup>k</sup> | – | – |  |
| El Shaddai: Ascension of the Metatron | 60 <sup>k</sup> | – | – |  |
| Enchanted Arms | 30 <sup>j</sup> | – | – |  |
| Enemy Territory: Quake Wars | 30 <sup>k</sup> | – | – |  |
| Enslaved: Odyssey to the West | 30 <sup>k</sup> | – | – |  |
| Eragon | 60 <sup>k</sup> | – | – |  |
| Eternal Sonata | 30 <sup>k</sup> | – | – |  |
| F.E.A.R. | 30 <sup>k</sup> | 30 <sup>j</sup> | 30 <sup>j</sup> |  |
| F.E.A.R. 2: Project Origin | 44 <sup>k</sup> | – | – |  |
| F1 2011 | 30 <sup>k</sup> | – | – | `*` scripted route did not reach draw floor before measurement (menu/intro reading, 0 GPU faults) |
| F1 Race Stars | 60 <sup>k</sup> | – | – |  |
| Fable II | 30 <sup>j</sup> | 29 <sup>j</sup> | 30 <sup>j</sup> |  |
| Fable III | 30 <sup>j</sup> | 30 <sup>j</sup> | 30 <sup>j</sup> |  |
| Fallout: New Vegas | 30 <sup>j</sup> | 30 <sup>j</sup> | 30 <sup>j</sup> |  |
| Family Games (demo disc) | 60 <sup>k</sup> | – | – |  |
| Family Guy: Back to the Multiverse | 60 <sup>k</sup> | – | – |  |
| Far Cry 2 | 29 <sup>j</sup> | 30 <sup>j</sup> | 30 <sup>j</sup> |  |
| Far Cry 3 | 29 <sup>j</sup> | 24 <sup>j</sup> | 24 <sup>j</sup> |  |
| Far Cry 4 | 30 <sup>j</sup> | – | – |  |
| Farming Simulator | 30 <sup>k</sup> | – | – |  |
| Farming Simulator 15 | 30 <sup>k</sup> | – | – |  |
| Fast & Furious: Showdown | 30 <sup>k</sup> | – | – |  |
| Fatal Inertia | 30 <sup>k</sup> | – | – |  |
| Field & Stream: Total Outdoorsman Challenge | 32 <sup>k</sup> | – | – |  |
| FIFA 06: Road to FIFA World Cup | 60 <sup>k</sup> | – | – |  |
| FIFA 07 | 60 <sup>k</sup> | – | – |  |
| FIFA 09 | 60 <sup>k</sup> | – | – |  |
| FIFA 10 | 60 <sup>k</sup> | – | – |  |
| FIFA 14 | 60 <sup>k</sup> | – | – |  |
| FIFA 16 | 60 <sup>j</sup> | – | – |  |
| FIFA Street 3 | 60 <sup>j</sup> | – | – |  |
| Fight Night Champion | 30 <sup>j</sup> | – | – |  |
| Fight Night Round 4 | 30 <sup>k</sup> | – | – |  |
| Final Fantasy XIII | 30 <sup>j</sup> | 30 <sup>j</sup> | 30 <sup>j</sup> |  |
| Fist of the North Star: Ken's Rage | 30 <sup>j</sup> | – | – |  |
| FlatOut: Ultimate Carnage | 30 <sup>k</sup> | – | – |  |
| Football Manager 2007 | 6690 <sup>k</sup> | – | – |  |
| Football Manager 2008 | 6605 <sup>k</sup> | – | – |  |
| Forza Horizon | 30 <sup>j</sup> | 30* <sup>j</sup> | 30* <sup>j</sup> | `*` scripted route did not reach draw floor before measurement (menu/intro reading, 0 GPU faults) |
| Forza Horizon 2 | 30 <sup>j</sup> | 30 <sup>j</sup> | 30 <sup>j</sup> |  |
| Forza Motorsport 2 | 60 <sup>j</sup> | – | – |  |
| Forza Motorsport 3 | 60 <sup>j</sup> | – | – |  |
| Forza Motorsport 4 | 60 <sup>j</sup> | 60 <sup>j</sup> | 60 <sup>j</sup> |  |
| Frontlines: Fuel of War | 50 <sup>j</sup> | – | – |  |
| Fuel | 30 <sup>j</sup> | – | – |  |
| Full Auto | 28 <sup>k</sup> | – | – |  |
| Fuzion Frenzy 2 | – | – | – | Guest stopped presenting prior to measurement (0 GPU faults) |
| G.I. Joe: The Rise of Cobra | 30 <sup>k</sup> | – | – |  |
| Game of Thrones | 30 <sup>k</sup> | – | – |  |
| Game of Thrones: A Telltale Games Series | 30 <sup>k</sup> | – | – |  |
| Gears of War | 30 <sup>j</sup> | 30 <sup>j</sup> | 30 <sup>j</sup> |  |
| Gears of War 2 | 30 <sup>j</sup> | 30* <sup>j</sup> | 30* <sup>j</sup> | `*` scripted route did not reach draw floor before measurement (menu/intro reading, 0 GPU faults) |
| Gears of War 3 | 30 <sup>j</sup> | 30* <sup>j</sup> | 30* <sup>j</sup> | `*` scripted route did not reach draw floor before measurement (menu/intro reading, 0 GPU faults) |
| Gears of War: Judgment | 30 <sup>j</sup> | – | – | 2x/3x reached 30 fps with 0 GPU faults before guest stopped presenting prior to measurement |
| Generator Rex: Agent of Providence | 60 <sup>k</sup> | – | – |  |
| Ghost Recon Advanced Warfighter | 60 <sup>j</sup> | – | – |  |
| Golden Axe: Beast Rider | † <sup>k</sup> | – | – | Hit AMD Metal GPU faults during gameplay load (7,155 faults, ~8 fps) |
| GoldenEye 007: Reloaded | 60 <sup>j</sup> | – | – |  |
| Grand Slam Tennis 2 | 60 <sup>k</sup> | – | – |  |
| Grand Theft Auto IV | 56 <sup>j</sup> | 60 <sup>j</sup> | 60 <sup>j</sup> |  |
| Grand Theft Auto V | 30 <sup>j</sup> | 30 <sup>j</sup> | 30 <sup>j</sup> | Fixed AMD GFX10 `SIGBUS` at 1x/2x via vertex-shader rectangle-list expansion (`545408A7.config.toml`) |
| Gray Matter | 206 <sup>k</sup> | – | – | Doesn't cap its own frame rate |
| Green Lantern: Rise of the Manhunters | 30 <sup>k</sup> | – | – |  |
| Greg Hastings Paintball 2 | 60 <sup>k</sup> | – | – |  |
| Grid 2 | 30 <sup>k</sup> | – | – |  |
| Grid Autosport | 30 <sup>k</sup> | – | – |  |
| Guilty Gear 2: Overture | 60 <sup>k</sup> | – | – |  |
| Guitar Hero II | 60 <sup>k</sup> | – | – |  |
| Gun | 30 <sup>k</sup> | – | – |  |
| Gundam Musou 3 | 60 <sup>k</sup> | – | – |  |
| Gundam Musou International | 60 <sup>k</sup> | – | – |  |
| Half-Life 2 (The Orange Box) | 30 <sup>j</sup> | – | – |  |
| Halo 3 | 30 <sup>j</sup> | 30 <sup>j</sup> | 30 <sup>j</sup> |  |
| Halo 3: ODST | 30 <sup>j</sup> | 30 <sup>j</sup> | 30 <sup>j</sup> |  |
| Halo 4 | 30 <sup>j</sup> | 30 <sup>j</sup> | 30 <sup>j</sup> |  |
| Halo 4 (campaign) | 30 <sup>j</sup> | – | – |  |
| Halo Wars | – | – | – | Guest stopped presenting prior to measurement (0 GPU faults) |
| Halo: Reach | 30* <sup>j</sup> | 30* <sup>j</sup> | 30* <sup>j</sup> | `*` scripted route did not reach draw floor before measurement (menu/intro reading, 0 GPU faults) |
| Handball 16 | 72 <sup>k</sup> | – | – | Doesn't cap its own frame rate |
| Hannah Montana: The Movie | 30 <sup>k</sup> | – | – |  |
| Happy Feet Two | 60 <sup>k</sup> | – | – |  |
| Harry Potter and the Deathly Hallows – Part 1 | 30 <sup>k</sup> | – | – |  |
| Harry Potter and the Deathly Hallows – Part 2 | 30 <sup>k</sup> | – | – |  |
| Harry Potter and the Half-Blood Prince | 30 <sup>k</sup> | – | – |  |
| Harry Potter and the Order of the Phoenix | 30 <sup>j</sup> | – | – |  |
| Hasbro Family Game Night | 30 <sup>k</sup> | – | – |  |
| Hellboy: The Science of Evil | 30 <sup>k</sup> | – | – |  |
| Heroes over Europe | 30 <sup>k</sup> | – | – |  |
| History Civil War: Secret Missions | 30 <sup>k</sup> | – | – |  |
| History Legends of War: Patton | 30 <sup>k</sup> | – | – |  |
| History: Great Battles Medieval | 120 <sup>k</sup> | – | – | Doesn't cap its own frame rate |
| Hitman HD Trilogy (Disc 1) | 30 <sup>k</sup> | – | – |  |
| Hitman: Absolution | 30 <sup>j</sup> | – | – |  |
| Hitman: Blood Money | 30 <sup>j</sup> | – | – |  |
| Homefront | 60 <sup>k</sup> | – | – |  |
| Hot Wheels: Beat That! | 30 <sup>k</sup> | – | – |  |
| Hot Wheels: World's Best Driver | 30 <sup>k</sup> | – | – |  |
| Hunted: The Demon's Forge | 30 <sup>k</sup> | – | – |  |
| Hunter's Trophy 2: Europa | 93 <sup>k</sup> | – | – | Doesn't cap its own frame rate |
| Ice Age: Dawn of the Dinosaurs | 60 <sup>k</sup> | – | – |  |
| IHF Handball Challenge 14 | 60 <sup>k</sup> | – | – |  |
| IL-2 Sturmovik: Birds of Prey | 60 <sup>k</sup> | – | – |  |
| Indianapolis 500 Evolution | 60 <sup>k</sup> | – | – |  |
| Infernal: Hell's Vengeance | 60 <sup>k</sup> | – | – |  |
| Infinite Undiscovery | 30 <sup>j</sup> | – | – |  |
| Injustice: Gods Among Us | 60 <sup>k</sup> | – | – |  |
| International Cricket 2010 | 29 <sup>k</sup> | – | – |  |
| Inversion | 60* <sup>k</sup> | – | – | `*` scripted route did not reach draw floor before measurement (menu/intro reading, 0 GPU faults) |
| Iron Man | 60† <sup>j</sup> | – | – | Hit 1 transient AMD Metal GPU timeout during load, then recovered and held 60 fps |
| Iron Man 2 | 30 <sup>k</sup> | – | – |  |
| Iron Sky: Invasion | 260 <sup>k</sup> | – | – | Doesn't cap its own frame rate |
| James Cameron's Avatar: The Game | 56 <sup>k</sup> | – | – |  |
| JASF: Jane's Advanced Strike Fighters | 30 <sup>k</sup> | – | – |  |
| Jeopardy! | 60 <sup>k</sup> | – | – |  |
| Juiced 2: Hot Import Nights | 75 <sup>j</sup> | 75 <sup>j</sup> | 74 <sup>j</sup> | Doesn't cap its own frame rate |
| Jumper: Griffin's Story | 59 <sup>j</sup> | – | – |  |
| Jurassic Park: The Game | 60 <sup>j</sup> | – | – |  |
| Jurassic: The Hunted | 30 <sup>j</sup> | – | – |  |
| Just Cause | 30 <sup>k</sup> | – | – |  |
| Just Cause 2 | 30 <sup>j</sup> | 30 <sup>j</sup> | 30 <sup>j</sup> |  |
| Kameo: Elements of Power | 30 <sup>j</sup> | – | – |  |
| Kane & Lynch 2: Dog Days | 60 <sup>j</sup> | – | – |  |
| Kane & Lynch: Dead Men | 30 <sup>j</sup> | – | – |  |
| Kengo: Legend of the 9 | 60 <sup>k</sup> | – | – |  |
| Killer Is Dead | 31 <sup>k</sup> | – | – |  |
| King's Quest: The Complete Collection | 30 <sup>k</sup> | – | – |  |
| Kingdom Under Fire: Circle of Doom | 30 <sup>k</sup> | – | – |  |
| Kingdoms of Amalur: Reckoning | 30 <sup>k</sup> | – | – |  |
| Knights Contract | 30 <sup>k</sup> | – | – |  |
| L.A. Noire | 30* <sup>j</sup> | 28 <sup>j</sup> | 28 <sup>j</sup> | `*` scripted route did not reach draw floor before measurement (menu/intro reading, 0 GPU faults) |
| Left 4 Dead 2 | 30 <sup>k</sup> | – | – |  |
| Legend of the Guardians: The Owls of Ga'Hoole | 30 <sup>k</sup> | – | – |  |
| Legendary | 30 <sup>k</sup> | – | – |  |
| LEGO Batman 3: Beyond Gotham | 30 <sup>k</sup> | – | – |  |
| LEGO Batman: The Videogame | 30 <sup>k</sup> | – | – |  |
| LEGO Harry Potter: Years 1–4 | 60 <sup>k</sup> | – | – |  |
| LEGO Indiana Jones 2: The Adventure Continues | 60 <sup>k</sup> | – | – |  |
| LEGO Marvel Super Heroes | 30 <sup>k</sup> | – | – |  |
| LEGO Marvel's Avengers | 30* <sup>j</sup> | – | – | `*` scripted route did not reach draw floor before measurement (menu/intro reading, 0 GPU faults) |
| LEGO Pirates of the Caribbean | 30 <sup>j</sup> | – | – |  |
| LEGO Star Wars II | 60 <sup>j</sup> | 60 <sup>j</sup> | 60 <sup>j</sup> |  |
| LEGO Star Wars III: The Clone Wars | 30 <sup>k</sup> | – | – |  |
| LEGO Star Wars: The Complete Saga | 60 <sup>k</sup> | – | – |  |
| LEGO Star Wars: The Force Awakens | 30 <sup>k</sup> | – | – |  |
| LEGO The Hobbit | 30 <sup>k</sup> | – | – |  |
| LEGO The Lord of the Rings | 30 <sup>k</sup> | – | – |  |
| Leisure Suit Larry: Box Office Bust | 32* <sup>k</sup> | – | – | `*` scripted route did not reach draw floor before measurement (menu/intro reading, 0 GPU faults) |
| Little League World Series Baseball 2010 | 60 <sup>k</sup> | – | – |  |
| LMA Manager 2007 | 60† <sup>k</sup> | – | – | Hit 4 transient AMD Metal GPU timeouts during load, then recovered and held 60 fps |
| Lollipop Chainsaw | 30 <sup>k</sup> | – | – |  |
| London 2012 | 30 <sup>k</sup> | – | – |  |
| Looney Tunes: Acme Arsenal | 60 <sup>k</sup> | – | – |  |
| Lost Odyssey | 30 <sup>k</sup> | – | – |  |
| Lost Planet 2 | 30 <sup>k</sup> | – | – |  |
| Lost Planet 3 | 30 <sup>k</sup> | – | – |  |
| Lost Planet: Colonies | 30* <sup>j</sup> | – | – | `*` scripted route did not reach draw floor before measurement (menu/intro reading, 0 GPU faults) |
| Lost Planet: Extreme Condition | 30 <sup>k</sup> | – | – |  |
| Lost: Via Domus | 30 <sup>k</sup> | – | – |  |
| Lucha Libre AAA: Heroes del Ring | 60* <sup>k</sup> | – | – | `*` scripted route did not reach draw floor before measurement (menu/intro reading, 0 GPU faults) |
| Madden NFL 07 | 35 <sup>k</sup> | – | – |  |
| Madden NFL 08 | 60 <sup>k</sup> | – | – |  |
| Madden NFL 09 | 60 <sup>k</sup> | – | – |  |
| Madden NFL 10 | 60 <sup>k</sup> | – | – |  |
| Madden NFL 11 | 30 <sup>k</sup> | – | – |  |
| Madden NFL 12 | 60 <sup>k</sup> | – | – |  |
| Madden NFL 13 | 60 <sup>k</sup> | – | – |  |
| Madden NFL 15 | 30* <sup>k</sup> | – | – | `*` scripted route did not reach draw floor before measurement (menu/intro reading, 0 GPU faults) |
| Madden NFL 16 | 60 <sup>k</sup> | – | – |  |
| Madden NFL 17 | 60 <sup>k</sup> | – | – |  |
| Madden NFL 25 | 60 <sup>j</sup> | – | – |  |
| Mafia II | 116 <sup>j</sup> | 109 <sup>j</sup> | 82 <sup>j</sup> | Doesn't cap its own frame rate |
| Major League Baseball 2K13 | 60 <sup>j</sup> | – | – |  |
| Major League Baseball 2K7 | 46 <sup>j</sup> | – | – |  |
| Marvel: Ultimate Alliance | 31 <sup>j</sup> | – | – |  |
| Marvel: Ultimate Alliance 2 | 30 <sup>j</sup> | – | – |  |
| Mass Effect | 30 <sup>j</sup> | 30 <sup>j</sup> | 30 <sup>j</sup> |  |
| Mass Effect 3 | 30 <sup>j</sup> | 30 <sup>j</sup> | 30 <sup>j</sup> |  |
| Max Payne 3 | 33 <sup>j</sup> | 33 <sup>j</sup> | 33 <sup>j</sup> |  |
| Medal of Honor: Warfighter | – | – | – | Guest stopped presenting during gameplay load (0 GPU faults) |
| Mercenaries 2: World in Flames | 60 <sup>j</sup> | – | – |  |
| Metal Gear Solid HD Collection | 60 <sup>j</sup> | – | – |  |
| Metal Gear Solid HD Collection (Peace Walker) | 52 <sup>k</sup> | – | – |  |
| Metal Gear Solid V: Ground Zeroes | 45 <sup>j</sup> | – | – |  |
| Metal Gear Solid V: The Phantom Pain | 58 <sup>j</sup> | 58 <sup>j</sup> | 48 <sup>j</sup> |  |
| Metro 2033 | 30 <sup>j</sup> | – | – |  |
| Midnight Club: Los Angeles | 30† <sup>j</sup> | – | – | Hit 7 transient AMD Metal GPU timeouts during load, then recovered and held 30 fps |
| Mirror's Edge | 30 <sup>j</sup> | 30 <sup>j</sup> | 30 <sup>j</sup> |  |
| Mortal Kombat vs. DC Universe | 60 <sup>j</sup> | – | – |  |
| Mortal Kombat: Komplete Edition | 60 <sup>j</sup> | – | – |  |
| MotoGP 08 | 30 <sup>j</sup> | – | – |  |
| MX vs. ATV Reflex | 30 <sup>k</sup> | – | – |  |
| MX vs. ATV Supercross | 30 <sup>j</sup> | – | – |  |
| Naruto Shippuden: Ultimate Ninja Storm 3 Full Burst | 30 <sup>k</sup> | – | – |  |
| NASCAR 09 | 30 <sup>j</sup> | – | – |  |
| NBA 2K11 | 9 <sup>j</sup> | – | – |  |
| NBA 2K14 | 12 <sup>j</sup> | – | – |  |
| NBA 2K18 | 12 <sup>j</sup> | – | – |  |
| NBA Ballers: Chosen One | 59 <sup>j</sup> | – | – |  |
| NBA Live 09 | 60 <sup>j</sup> | – | – |  |
| NBA Street Homecourt | 60 <sup>j</sup> | – | – |  |
| NCAA Football 14 | 30 <sup>k</sup> | – | – |  |
| Need for Speed: Carbon | 60 <sup>k</sup> | – | – |  |
| Need for Speed: Most Wanted | 56 <sup>j</sup> | 54 <sup>j</sup> | 55 <sup>j</sup> |  |
| Need for Speed: ProStreet | 30 <sup>j</sup> | – | – |  |
| Need for Speed: The Run | † <sup>j</sup> | – | – | Hit AMD Metal GPU faults during gameplay load (17,730 faults, ~7 fps) |
| NHL 10 | 32 <sup>j</sup> | – | – |  |
| NHL 15 | 60 <sup>j</sup> | – | – |  |
| Ninja Gaiden II | 60 <sup>j</sup> | – | – |  |
| Overlord | 30 <sup>j</sup> | – | – |  |
| Overlord II | 30 <sup>j</sup> | – | – |  |
| Painkiller: Hell & Damnation | 30 <sup>j</sup> | – | – |  |
| Perfect Dark Zero | 30 <sup>j</sup> | – | – |  |
| Persona 4 Arena | 60 <sup>j</sup> | – | – |  |
| Pinball Hall of Fame: The Williams Collection | 60 <sup>j</sup> | – | – |  |
| Portal 2 | 30 <sup>j</sup> | – | – |  |
| Prince of Persia: The Forgotten Sands | 30 <sup>j</sup> | – | – |  |
| Project Gotham Racing 3 | 30 <sup>j</sup> | 30 <sup>j</sup> | 30 <sup>j</sup> |  |
| Project Sylpheed: Arc of Deception | 60* <sup>k</sup> | – | – | `*` scripted route did not reach draw floor before measurement (menu/intro reading, 0 GPU faults) |
| Pure | 30 <sup>j</sup> | – | – |  |
| Quake Arena Arcade | 60 <sup>j</sup> | – | – |  |
| Quantum Theory | 30 <sup>j</sup> | – | – |  |
| Rage | 60 <sup>j</sup> | – | – |  |
| Rayman Legends | 60 <sup>j</sup> | 60 <sup>j</sup> | 60 <sup>j</sup> |  |
| Rayman Origins | 60 <sup>j</sup> | – | – |  |
| Red Dead Redemption | 29 <sup>j</sup> | 30 <sup>j</sup> | 30 <sup>j</sup> |  |
| Red Dead Redemption: Undead Nightmare | 30 <sup>j</sup> | – | – |  |
| Resident Evil 5 | 30 <sup>j</sup> | 30 <sup>j</sup> | 30 <sup>j</sup> |  |
| Ridge Racer 6 | 60 <sup>j</sup> | – | – |  |
| Ridge Racer Unbounded | 30 <sup>j</sup> | – | – |  |
| Rio | 60 <sup>k</sup> | – | – |  |
| Rise of the Tomb Raider | 12 <sup>j</sup> | – | – | Heavy discrete-GPU lazy-publish readback churn (~12 fps in gameplay, ~16–20 fps with eager readback; 0 GPU faults) |
| Rock Band | 60 <sup>k</sup> | – | – |  |
| Rockstar Games Presents Table Tennis | 60 <sup>k</sup> | – | – |  |
| Rogue Warrior | 30 <sup>k</sup> | – | – |  |
| Saints Row | 30 <sup>j</sup> | – | – |  |
| Saints Row 2 | 30 <sup>j</sup> | 30 <sup>j</sup> | 30 <sup>j</sup> |  |
| Saints Row IV | 73* <sup>j</sup> | 50 <sup>j</sup> | 35 <sup>j</sup> | Doesn't cap its own frame rate; `*` scripted route did not reach draw floor before measurement (menu/intro reading, 0 GPU faults) |
| Shadowrun | 30 <sup>k</sup> | – | – |  |
| Sid Meier's Civilization Revolution | 59 <sup>k</sup> | – | – |  |
| Silent Hill: Homecoming | 29 <sup>j</sup> | – | – |  |
| Singularity | 30 <sup>j</sup> | – | – |  |
| Skate 2 | 30 <sup>j</sup> | 30 <sup>j</sup> | 30 <sup>j</sup> |  |
| Skate 3 | 60 <sup>j</sup> | – | – |  |
| Skate. | 60 <sup>j</sup> | – | – |  |
| Snoopy's Grand Adventure | 30 <sup>k</sup> | – | – |  |
| Sonic Generations | 30 <sup>j</sup> | 30 <sup>j</sup> | 30 <sup>j</sup> |  |
| Sonic the Hedgehog (2006) | 60 <sup>j</sup> | – | – |  |
| Sonic Unleashed | 30 <sup>j</sup> | – | – |  |
| Space Chimps | 60 <sup>k</sup> | – | – |  |
| Spider-Man: Friend or Foe | 60 <sup>j</sup> | – | – |  |
| Spider-Man: Web of Shadows | 30 <sup>j</sup> | – | – |  |
| SSX | 30 <sup>j</sup> | – | – |  |
| Star Trek | 30 <sup>j</sup> | – | – |  |
| Star Trek: Legacy | 60 <sup>k</sup> | – | – |  |
| Stranglehold | 32 <sup>j</sup> | – | – |  |
| Surf's Up | 30 <sup>k</sup> | – | – |  |
| Tales of Vesperia | 30 <sup>j</sup> | 30 <sup>j</sup> | 30 <sup>j</sup> |  |
| Tekken 6 | 60 <sup>k</sup> | – | – |  |
| Tekken Tag Tournament 2 | 60 <sup>j</sup> | 60 <sup>j</sup> | 60 <sup>j</sup> |  |
| Test Drive Unlimited | 24 <sup>j</sup> | – | – |  |
| Tetris Evolution | 60 <sup>j</sup> | – | – |  |
| The Chronicles of Narnia: Prince Caspian | 30 <sup>k</sup> | – | – |  |
| The Chronicles of Riddick: Assault on Dark Athena | 30 <sup>j</sup> | – | – |  |
| The Conveni 200X | 60 <sup>k</sup> | – | – |  |
| The Darkness | 30 <sup>k</sup> | – | – |  |
| The Darkness II | 32* <sup>k</sup> | – | – | `*` scripted route did not reach draw floor before measurement (menu/intro reading, 0 GPU faults) |
| The Elder Scrolls IV: Oblivion | 30 <sup>j</sup> | 30 <sup>j</sup> | 30 <sup>j</sup> |  |
| The Elder Scrolls V: Skyrim | 30 <sup>j</sup> | 30 <sup>j</sup> | 30 <sup>j</sup> |  |
| The First Templar | 200 <sup>k</sup> | – | – |  |
| The Godfather | 30 <sup>k</sup> | – | – |  |
| The Godfather II | 30 <sup>j</sup> | – | – |  |
| The Golden Compass | 30 <sup>k</sup> | – | – |  |
| The History Channel: Battle for the Pacific | 30 <sup>k</sup> | – | – |  |
| The Idolmaster 2 | 60 <sup>k</sup> | – | – |  |
| The Incredible Hulk | 30 <sup>j</sup> | – | – |  |
| The King of Fighters XII | 60 <sup>j</sup> | – | – |  |
| The Last Remnant | 30 <sup>k</sup> | – | – |  |
| The Legend of Spyro: Dawn of the Dragon | 60 <sup>k</sup> | – | – |  |
| The Lord of the Rings: Conquest | 30 <sup>k</sup> | – | – |  |
| The Lord of the Rings: The Battle for Middle-Earth II | 30 <sup>k</sup> | – | – |  |
| The Lord of the Rings: War in the North | 30 <sup>k</sup> | – | – |  |
| The Outfit | 29 <sup>j</sup> | – | – |  |
| The Peanuts Movie: Snoopy's Grand Adventure | 30 <sup>k</sup> | – | – |  |
| Thrillville: Off the Rails | 40 <sup>k</sup> | – | – |  |
| Tiger Woods PGA Tour 06 | 33 <sup>j</sup> | – | – |  |
| Tiger Woods PGA Tour 08 | 30 <sup>j</sup> | – | – |  |
| Tiger Woods PGA Tour 13 | 30 <sup>k</sup> | – | – |  |
| Tiger Woods PGA Tour 14 | 30 <sup>j</sup> | – | – |  |
| TMNT | 60 <sup>j</sup> | – | – |  |
| Tomb Raider: Anniversary | 30 <sup>j</sup> | – | – |  |
| Tomb Raider: Legend | 30 <sup>j</sup> | – | – |  |
| Tony Hawk's American Wasteland | 60 <sup>j</sup> | – | – |  |
| Tony Hawk's Project 8 | 30 <sup>j</sup> | – | – |  |
| Ultra Street Fighter IV | 60 <sup>j</sup> | 60 <sup>j</sup> | 60 <sup>j</sup> |  |
| Vanquish | 10 <sup>k</sup> | – | – |  |
| Virtua Tennis 4 | 60 <sup>j</sup> | – | – |  |
| Viva Piñata | 30 <sup>j</sup> | – | – |  |
| WALL-E | 60 <sup>j</sup> | – | – |  |
| Wanted: Weapons of Fate | 60 <sup>j</sup> | – | – |  |
| Warhammer 40,000: Space Marine | 30 <sup>j</sup> | – | – |  |
| Warriors Orochi 3 | 30 <sup>k</sup> | – | – |  |
| WET | 30 <sup>j</sup> | – | – |  |
| Wolfenstein | 30† <sup>j</sup> | – | – | Hit 2 transient AMD Metal GPU timeouts during load, then recovered and held 30 fps |
| Worms Collection | 60 <sup>k</sup> | – | – |  |
| WWE SmackDown vs. Raw 2007 | 60 <sup>j</sup> | – | – |  |
| WWE SmackDown vs. Raw 2011 | 60 <sup>j</sup> | – | – |  |
| X-Men: Destiny | 30 <sup>j</sup> | – | – |  |

## Games that don't work yet

These games were tried and stop before they can be played. They are tracked
as open problems; once one works it moves into the tables above.

| Game | What happens |
| --- | --- |
| Madden NFL 06 | Stays on its loading screen and never responds to the controller |
| Supreme Commander 2 | The main menu appears but doesn't respond to the controller |
| Qubed | The game-select menu works, but picking Lumines Live or Rez HD leaves a black screen (the separate Xbox Live Arcade release of Rez HD works; see above) |
| Grand Theft Auto: Episodes from Liberty City | Both episodes reach gameplay and menus, subtitles and the pause map draw cleanly, but the 3D world renders solid black |
| Konami Classics Vol. 1 | The game-select menu works, but picking a game freezes on a black screen |
| Konami Classics Vol. 2 | The game-select menu works, but picking a game freezes on a black screen |
| Love Football: Aoki Senshi-tachi no Kiseki | Freezes on a black screen immediately after start-up |
| Blazing Birds (Xbox Live Arcade) | Never shows a picture. It is built on Microsoft's XNA framework, which macXenos doesn't support yet |
| Darts VS Zombies (Xbox Live Arcade) | Stays on its Loading screen |

## Games that need hardware macXenos doesn't have

These games can't be played with a controller, so they aren't tested.
Kinect: ABC Wipeout 3, Wipeout 2, Adidas miCoach, Body and Brain Connection,
Carnival Games: Monkey See, Monkey Do, Crossboard 7, Fable: The Journey, The
Gunstringer, Hole in the Wall: Deluxe Edition, Hulk Hogan's Main Event, Ice
Age: Continental Drift – Arctic Games, NBA Baller Beats, Power Rangers Super Samurai and Intel
Discovered (Xbox Live Arcade). Each one stops at its Kinect setup or "Kinect
Tuner" screen, or says a Kinect sensor is required. Skylanders: Trap Team
needs its Portal of Power and Tony Hawk: Ride its skateboard controller.
World of Tanks and Call of Duty: Black Ops III need an Xbox Live connection
to start.

A game not listed here may still work; these are only the ones tested on every
build. If one of them, or another game, misbehaves, see
[Troubleshooting](troubleshooting.md).
