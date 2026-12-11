# WildStar in D

A standalone D emulator targeting WildStar build 16042. Players authenticate through STS with individual MySQL-backed accounts and connect to a local PvE realm. Players can create level-one characters, select them from their saved roster on later logins, and enter the local world.

## Run locally

Build the two Linux executables with DMD and DUB. The servers use OpenSSL 3, libxml2 and a MySQL C client library (`libmysqlclient.so.21`, `libmysqlclient.so.24`, or `libmariadb.so.3`). The database schema targets MySQL 8 with InnoDB.

```sh
dub build -c authserver
dub build -c worldserver
```

From the project directory, open the MySQL CLI as a database administrator and run the following for a new local installation. MySQL prints the generated application password once.

```sql
CREATE DATABASE wildstar CHARACTER SET utf8mb4;
USE wildstar;
SOURCE sql/schema.sql
CREATE USER 'wildstar'@'127.0.0.1' IDENTIFIED BY RANDOM PASSWORD;
GRANT SELECT, INSERT, UPDATE, DELETE ON wildstar.* TO 'wildstar'@'127.0.0.1';
```

Auth, User and World read the same database settings. The defaults are `WILDSTAR_DB_HOST=127.0.0.1`, `WILDSTAR_DB_PORT=3306`, `WILDSTAR_DB_USER=wildstar` and `WILDSTAR_DB_NAME=wildstar`. Set `WILDSTAR_DB_PASSWORD` to the application password. To use a Unix socket, set `WILDSTAR_DB_SOCKET` and use a MySQL account authorized for the local socket.

For an existing MySQL installation, run `SOURCE sql/schema.sql` in the emulator database to add the player accounts table. Provision the previous startup login with the same name to retain access to its saved characters.

### Create a player account

From a shell with the database settings exported, run this once for each player. Enter the player's password at the prompt.

```bash
read -rsp 'Player password: ' password && echo
WILDSTAR_PASSWORD="$password" ./bin/wildstar-auth --create-account pilot@example.test
unset password
```

The command assigns a permanent account ID and stores a random salt and SRP verifier. Logins are case-insensitive. Creating an existing login fails and preserves its credentials. New accounts can log in immediately while Auth is running.

### GM commands

Apply `sql/schema.sql` on upgrade. Accounts start as players. With the database settings exported,
run `./bin/wildstar-auth --grant-gm pilot@example.test` to enable GM commands for an existing login.
Use `--revoke-gm` to remove access. Both take effect on the next command, including during an active session.

Enter commands in local chat, for example `/say .gps`. Replies go only to the caller.

| Command | Behavior |
| --- | --- |
| `.help`, `.access whoami` | List available commands or show the account role. Available to every player. |
| `.gps` or `.where` | Show the selected player or creature's live position, world, zone and instance. Defaults to yourself. |
| `.npc info` | Inspect a selected creature's runtime unit ID, saved spawn and template IDs, creature ID, level, health, life state, home and wander radius. |
| `.npc spawn <template-id>` | Create a persistent creature at your position and facing in the public realm. Use template `27379` for the local Rowsdower. |
| `.npc move` | Move the selected public spawn to your position and facing, saving its new home. |
| `.npc wander <radius>` | Set the selected public spawn’s idle wander radius in world units (0–9999.99). Use zero to stop wandering. |
| `.modify level <1-50>` | Set your character to the specified level. Raising grants XP and updates learned abilities in-game. Lowering returns you to the roster to reload the lower-level spellbook and allowed bindings. Repeating the current level preserves progress. |
| `.kill`, `.kill self` | Kill a selected player or creature, or explicitly kill yourself. A GM creature kill runs the corpse and respawn cycle without loot, XP or quest credit. |
| `.revive`, `.revive self` | Revive the selected player or yourself at the Holocrypt. |

### Start the realm

Run these commands in separate terminals with the database settings exported. Start the World worker first. User serves the roster and forwards gameplay to that worker. Auth supplies the player's realm endpoint.

```bash
./bin/wildstar-world --worker realm1
./bin/wildstar-world --connect-worker realm1 --creation-table /path/to/CharacterCreation.tbl
./bin/wildstar-auth
```

User and World communicate over named Linux abstract Unix sockets and must run under the same OS user on the same host. The worker name must match on both commands. For single-process development, run `./bin/wildstar-world --creation-table /path/to/CharacterCreation.tbl` to host User and World together.

All player endpoints bind to IPv4 loopback. Auth serves STS on 6600 and binary auth on 23115. User listens on 24000. Set `--world-port` and `--realm-name` consistently on User and Auth. For an ephemeral realm port, start User with `--world-port 0` and pass its printed port to Auth. Use `--sts-port` and `--port` on Auth to change its own ports.

### Import existing characters

With the previous server stopped and the MySQL schema initialized with empty character tables, run the following once. The importer opens the SQLite file read-only and writes the roster and available locations in one MySQL transaction. It preserves IDs, owner names and appearance blobs. Older saves without a location table use the novice spawn.

```bash
set -o pipefail
python3 tools/import_sqlite.py /path/to/wildstar-characters.sqlite3 | mysql -h 127.0.0.1 -u wildstar -p wildstar
```

## Realm ownership

WildStar follows the dmangos layout of one DUB package with separate server entry points. Both executables use `wildstar.net` for TCP connections, `wildstar.mysql` for database access and `wildstar.handoff` for realm tickets. The WildStar wire formats live in `wildstar.protocol`.

| DUB target | Entry point | Responsibilities |
| --- | --- | --- |
| `authserver` | [auth/main.d](source/wildstar/auth/main.d) | Account management, STS login, game-token exchange and realm handoff |
| `worldserver` | [world/main.d](source/wildstar/world/main.d) | Realm listener, User sessions and character storage, live World simulation |

The auth process owns STS, game tokens and the initial realm handoff. One User process routes the realm's visits to the worker that owns each character's instance. An established player session continues through an auth restart. User accepts the realm handoff and keeps the player's socket and encryption key from the roster through gameplay and back. User handles character creation, reads the account's roster from MySQL, and passes the selected character to World.

World creates a live unit for each visit and owns its unit ID, position, health and loading state. World reports entry and logout events to User, which sends the corresponding client packets on the realm socket. When a movement batch changes the live location, World reports a snapshot to User. User commits the world, zone, coordinates and facing together in MySQL. On logout User releases the unit and resumes roster requests. A disconnect releases the unit and ends the session.

User owns the realm-wide whisper directory and all character writes. World sends movement, death, revival and pickup requests to User over an ordered callback channel. User acknowledges each write after MySQL commits. If a worker exits, players visiting that instance disconnect. Players on other workers can continue playing. Players at the roster can still list and create characters. Restarting the worker under the same name restores world entry at the last committed character state.

### Two-worker test portal

Apply `sql/schema.sql` to an existing installation before starting the updated services. Start the public worker, the private worker, and the User listener in separate terminals. Start Auth as usual.

```bash
./bin/wildstar-world --worker realm1
./bin/wildstar-world --worker practice --private-instance
./bin/wildstar-world --connect-worker realm1 --private-worker practice --creation-table /path/to/CharacterCreation.tbl
```

Stand within eight units of the Target Dummy in world 3460, zone 5966, and type `/say !portal` while alive and out of combat. The portal uses the dummy's location at `(145.397, -881.608, -417.391)` in both copies. A chat message confirms which instance you entered. Use the same command there to return. Each character gets a personal practice instance. Two players can kill and loot their own Sabotaged Servicebots at the same coordinates. Realm whispers work between the copies.

User stores each instance ID, owner and worker name in MySQL’s `practice_instance` table. To add capacity, start another named worker with `--private-instance` and add a second `--private-worker NAME` to User. For a new instance, User rotates the preferred worker by character ID and tries the other configured workers if that worker is unavailable. Existing assignments keep their worker across restarts and configuration reordering. Characters saved in the former shared copy receive a personal instance on their next world entry.

A worker keeps an empty private map running for two minutes so a quick reconnect can see an existing corpse or uncollected drop. After that, or after a worker restart, the next visit recreates the NPCs from their spawn templates. The instance ID and collected inventory persist in MySQL.

User reserves space on the destination worker, waits for the source to save the position and remove the unit, then starts the new visit on the same connection. Health, facing and inventory carry across. Players can see and hear `/say` only within their instance. MySQL remembers the selected instance on logout. If its worker is offline at login, character selection becomes available again when the worker restarts. Attempting the portal while the destination is offline keeps the player on the source.

## Characters

Each login has two character slots on the local realm. Create a character with a two-part name (5–30 UTF-16 units, one space). Names are case-insensitively unique within the realm. A successful creation returns the permanent character ID after the database write commits. Log in again with the same account to retrieve its roster.

Character ownership stays keyed by the normalized login name, including for imported rosters. STS and realm tickets identify each authenticated player by their MySQL account ID.

For a build-16042 client, extract `DB/CharacterCreation.tbl` from the client’s `Patch/ClientData` archive and pass `--creation-table /path/to/CharacterCreation.tbl` on the User listener. The final English client supplies 64 free level-one templates. User logs the number it loaded. Without the table, User offers build-16042 human male templates for all six classes on both factions, plus ID 1 for older headless clients. The roster retains the race, sex, class and faction resolved at creation even if the table changes later.

Select a character by its permanent roster ID. The server checks its owner and realm, reserves it for the session, and spawns it at its last saved location. Characters without a saved location start at the novice spawn in world 3460. A missing, foreign, or already active character returns a selection failure and leaves the roster available. Logging out returns the player to the roster on the same connection. Disconnecting releases the character even during loading.

The spawned unit carries the saved name, race, sex, class, faction, path and up to 63 bone settings, the limit of the unit packet. The roster preserves the full bone list. The local starting health is 1000. Appearance options remain stored for future item visuals. Players can walk and turn locally. World accepts movement after world entry and acknowledgement of movement control. It keeps the latest finite absolute coordinates and facing reported by the client. While riding a platform, the character retains its last absolute location for the next login.

### Seeing other players

Once both players have entered the same world on the local realm, they see each other when their positions are at most 128 world units apart. World measures straight-line distance in three dimensions, including across zone boundaries. Each client receives the other unit’s current position, facing, path and active movement state.

While the pair is visible, World sends each player’s movement to the other. When their distance exceeds 160 units, both clients remove the other unit. The gap between the two distances keeps small movements near the boundary from repeatedly spawning and removing peers. Coming back within 128 units sends a fresh snapshot of the same live unit. Logging out or disconnecting removes the unit from its current viewers. Selecting the character again creates a new unit. The two visibility radii match [NexusTomorrow’s map defaults](https://github.com/NexusTomorrow/server/blob/dd9b230268004f02e6dc088b7c56d44171fe58ed/Source/NexusTomorrow.Maps/MapSettings.cs).

### Persistent NPC spawns

World loads its realm's NPCs from MySQL at startup. The public World applies GM spawn edits immediately. Private workers use the spawn data they loaded when they started. Each `creature_template` identifies a build-16042 creature, display model, faction, level and health. Each `creature_spawn` gives one instance a home world, zone, position and facing. World assigns each instance a live unit ID from the same sequence as players. Each player sees an NPC appear within 128 units and disappear beyond 160 units in the same world.

To install the local test spawn, run these commands from the project directory in the MySQL CLI, then restart World.

```sql
USE wildstar;
SOURCE sql/schema.sql
SOURCE sql/local_rowsdower.sql
```

The fixture places one level-one Rowsdower at `(149.397, -881.608, -417.391)` in realm 1, world 3460, zone 5966. It uses spawn ID 1. Reapplying it preserves the existing placement. The client supplies the localized name from Creature2 ID 27379 and renders Creature2DisplayInfo ID 21619. [Non-player unit packet](https://github.com/NexusTomorrow/server/blob/dd9b230268004f02e6dc088b7c56d44171fe58ed/Source/NexusTomorrow.Network.World/Entity/Model/Server0262Union0Arm00.cs)

The fixture enables wandering with a five-unit radius in `creature_spawn_wander`. World chooses short walks around the home point at two units per second and pauses for 1.5 seconds between them. The client interpolates each walk, including when a player comes into range partway through it. The path stays at the spawn's elevation. Choose an open, level spot when enabling wandering on another spawn. Spawns without a wander row stand still.

### Level-one combat

Each class enters with its faction’s starting weapon equipped, three tier-one abilities in the ability book, and the following default bindings.

| Class | Key 1 | Key 2 | Key 3 |
| --- | --- | --- | --- |
| Warrior | Relentless Strikes | Rampage | Kick |
| Engineer | Pulse Blast | Electrocute | Zap |
| Esper | Telekinetic Strike | Mind Burst | Crush |
| Medic | Discharge | Gamma Rays | Paralytic Surge |
| Stalker | Shred | Impale | Stagger |
| Spellslinger | Quick Draw | Charged Shot | Gate |

Use the Ability Builder out of combat to move abilities between unlocked slots. User saves each character’s bindings in MySQL. Existing saved layouts take precedence over the defaults, and newly learned abilities appear in the book.

World resolves casts against the practice creatures on its clock. A cast or channel can miss if the target leaves its area before impact. Pulse Blast builds Volatility for Electrocute, Telekinetic Strike builds Psi Points for Mind Burst, and Discharge rebuilds Actuators for Gamma Rays. Charged Shot fires when released or when its hold expires. Gate blinks forward on the current plane and saves the destination through User.

Damage uses practice values with zero gear power. Targeting uses creature centers and simplified beam and cone geometry. Terrain collision for Gate, interrupt armor, and higher tiers are outside this level-one action-bar implementation.

### Starting class innates

Use the client’s class innate button or the key bound to **Cast Innate Ability**. The button has its own ability inventory entry, so it leaves all eight editable action slots available. World tracks the active effect and cooldown for the current visit. Both the owner and nearby players receive the buff when it starts, expires, or comes into view.

| Class | Starting innate | Effect on the practice realm | Cooldown |
| --- | --- | --- | --- |
| Warrior | Onslaught | Raises outgoing damage by 20% for eight seconds. | 60 s |
| Engineer | Eradication ExoSuit | Restores 10 Volatility per second for ten seconds. | 60 s |
| Esper | Spectral Form | Restores one psi point per second for five seconds. Hit a practice creature first to enter combat. | 30 s |
| Medic | Energize | Refills the four actuators. Spend some with Gamma Rays to see the refill. | 30 s |
| Stalker | Stealth | Enters stealth. An attack breaks it. Analyze Weakness can mark a target while you remain stealthed. | 25 s |
| Spellslinger | Spell Surge | Toggles surge. Quick Draw, Charged Shot and Ignite use their surged versions and spend 25 spell power per cast. | 0.5 s |

The practice realm uses the first stance in each class’s build-16042 data. Spell power recovers at five per second. Gear-derived rating and absorption bonuses, higher-level stance choices, and cooldowns across World transfers or logout are outside this implementation.

### Level-four class unlocks

At 2,860 total XP, the Ability Builder unlocks a fourth action slot and one new ability. Open it out of combat and assign the ability to an unlocked slot. User saves the layout in MySQL. Levels two and three keep the starting ability book.

| Class | Ability | Local practice behavior |
| --- | --- | --- |
| Warrior | Leap | Jump forward and hit enemies near the landing point. |
| Engineer | Artillerybot | Summon a bot that follows you and fires at your target. Use the same ability again to command a Barrage. |
| Esper | Concentrated Blade | Spend one of two charges for a delayed strike that awards a psi point on hit. |
| Medic | Fissure | Place a damaging field in front of you that exposes enemies to increased damage. |
| Stalker | Analyze Weakness | Activate the Stalker innate, then mark enemies. Your attacks deal more damage to marked enemies, and killing one refreshes Analyze Weakness. |
| Spellslinger | Ignite | Apply an eight-second burn. The final tick deals the most damage. |

Leap uses flat-ground movement. The previous `/say !stealth` practice command also uses the Stalker innate cooldown.

### Level-five class unlocks

At **4,320 total XP**, the fifth action slot opens. The new ability appears in the Ability Builder immediately on level-up and on login for existing level-five or higher characters. Assign it out of combat. An earned ability stays in the book when removed from the bar.

| Class | Ability | How to use it on the local realm |
| --- | --- | --- |
| Warrior | Whirlwind | Build 250 Kinetic Energy or activate Onslaught. Channel five physical hits around yourself and gain Swiftness. |
| Engineer | Volatile Injection | Cast with or without an enemy target. Gain five Volatility per second for ten seconds. Empower and Defense also reach living party members within 25 units in the same zone and instance. |
| Esper | Reap | At three or more psi points, hit one foe in front of you and build a psi point. |
| Medic | Atomize | Land a multi-hit, then cast within five seconds to hit nearby foes in front of you and build an actuator. |
| Stalker | Punish | Strike up to five foes in front of you. A hit restores 30 Suit Power when you have less than 35. The two charges recharge in sequence, one every 15 seconds. |
| Spellslinger | Flame Burst | Land a critical hit, then cast within five seconds to hit up to five foes in a line. |

For repeatable practice, every fourth damaging impact from a Medic with Atomize learned rolls a multi-hit, and every fourth from a Spellslinger with Flame Burst learned rolls a critical. These fixed rates and the local damage multipliers are practice settings. They can be tested on the Target Dummy with Discharge and Quick Draw.

The build joins combat implementations to the class, level, and spell IDs in `data/ability_grants.csv`. The same catalog drives the ability book, binding checks, and World casting. To reproduce the grants from an extracted build-16042 table, run `python3 tools/export_ability_grants.py /path/to/SpellLevel.tbl --through 12`. Raising the supported level also requires implementing each newly granted ability. User and the World workers use visit protocol version 12. Restart them together when upgrading.

### Level-six tanking and healing

At **6,280 total XP**, three more tier-one abilities appear in the book. Five action slots are available at this level. Put the abilities you want on your bar in the Ability Builder before engaging the Servicebot.

| Class | New abilities | Practice encounter |
| --- | --- | --- |
| Warrior | Shield Burst, Menacing Strike, Atomic Surge | Menacing Strike builds Kinetic Energy on both hits. Shield Burst generates extra threat. Atomic Surge intimidates for four seconds and leaves periodic damage on the enemies it hit. |
| Engineer | Particle Ejector, Hyper Wave, Flak Cannon | Flak Cannon builds Volatility, Particle Ejector spends it on a channel, and Hyper Wave takes the target’s attention for six seconds. |
| Esper | Mind Over Body, Phantasmal Armor, Reverie | Select an injured ally for Mind Over Body, then spend Psi Points on a party heal with Reverie. Phantasmal Armor absorbs incoming damage and grants temporary interrupt armor. |
| Medic | Mending Probes, Crisis Wave, Emission | Probes attach to allies and heal every two seconds for twelve seconds. Crisis Wave spends two actuators on a group heal. Emission rebuilds actuators as it heals. |
| Stalker | Whiplash, Frenzy, Razor Storm | Whiplash hits twice. Frenzy spends Suit Power and gains an absorb shield when started from stealth. Razor Storm hits three times and intimidates for six seconds. |
| Spellslinger | Runes of Protection, Vitality Burst, Runic Healing | Runes grant absorption. Hold and release Vitality Burst for a stronger heal. Runic Healing channels into the most injured ally. Spell Surge improves the shield, charge speed, or healing respectively. |

World tracks threat per creature. Damage builds threat, and effective healing of a participant adds half the restored health as threat. Intimidate matches the current leader and holds the creature’s attention for its duration. If someone dies, leaves, or exceeds the leash, the creature selects another eligible participant. Nearby clients receive the target change. Solo and party play use the same rules in both server modes.

Heals affect living allies in the same world instance and zone. Direct heals check range again on impact. The practice realm gives healers 1,000 Focus and restores 20 per second after spending it. Healing combines the level component with the caster’s equipped Support Power. Frenzy uses a practice absorb of six health per character level. Resource pools and active combat effects belong to the World visit.

For a two-player check, have an Esper attack the Servicebot and wait for its first swing. Use Razor Storm on a Stalker in melee range. When the Stalker takes damage, select them on the Esper and cast Mind Over Body. Both clients should see the bot targeting the Stalker and the same restored health.

### Level-seven class abilities

At **8,920 total XP**, the Ability Builder opens slot six and grants two abilities to each class. Bind either ability out of combat. The binding persists across login and private-instance transfers.

| Class | New abilities | What to try |
| --- | --- | --- |
| Warrior | Grapple, Jolt | Face the Servicebot from outside melee range. Grapple pulls up to two enemies into reach and roots them for 1.2 seconds. Jolt deals technology damage, generates extra threat and builds 250 Kinetic Energy on hit. |
| Engineer | Urgent Withdrawal, Unsteady Miasma | Withdrawal hits and snares foes in front while moving you eight metres backward. Build 35 Volatility with Pulse Blast, then fire Miasma. Its field stays at the impact point for three one-second pulses and weakens foes against the caster. |
| Esper | Bolster, Geist | Select an injured ally for eight one-second healing ticks. Summon a Geist near an enemy. It attacks every 2.25 seconds, generates its own threat and reduces damage to its owner while alive, for up to 15 seconds. |
| Medic | Urgency, Dual Shock | Urgency moves you 20 metres forward and boosts speed for five seconds. Heal an injured player to trigger a multi-heal. Cast Dual Shock within five seconds to damage enemies, heal nearby allies and gain an actuator. |
| Stalker | Pounce, Steadfast | Face an enemy from outside Shred range and Pounce, then Shred from the landing point. Steadfast grants three stacks of Evasion for eight seconds and has two charges. Deflecting a swing consumes one stack. |
| Spellslinger | Flash Freeze, Dual Fire | Root enemies in front of you for four seconds. Line up an injured ally and a foe, then cast Dual Fire. Spell Surge increases both the healing and the damage. |

For repeatable tests, the practice realm gives the Medic a multi-heal on every fourth effective heal at level seven. Steadfast accumulates ten percentage points of deflect chance per active stack on each incoming swing and deflects when the total reaches 100. Forced movement uses the local map’s straight-line geometry. User saves the player’s landing position, and World replicates player and creature positions to nearby clients.

### Level 8–10 class abilities

Each class learns one tier-one ability at level 8 (12,510 cumulative XP), two at level 9 (17,330 XP) and two at level 10 (23,860 XP). Open Ability Builder to bind them. The seventh and eighth action slots unlock at levels 9 and 10.

| Class | Level 8 | Level 9 | Level 10 |
| --- | --- | --- | --- |
| Warrior | Polarity Field | Breaching Strikes, Savage Strike | Plasma Wall, Defense Grid |
| Engineer | Bolt Caster | Quick Burst, Feedback | Personal Defense Unit, Obstruct Vision |
| Esper | Telekinetic Storm | Projected Spirit, Pyrokinetic Flame | Incapacitate, Psychic Frenzy |
| Medic | Nullifier | Devastator Probes, Triage | Magnetic Lockdown, Flash |
| Stalker | Neutralize | Ruin, Decimate | False Retreat, Nano Virus |
| Spellslinger | Wild Barrage | Astral Infusion, Chill | Healing Salve, Arcane Shock |

Build Psi Points before Telekinetic Storm or Volatility before Bolt Caster. Breaching Strikes opens after a critical hit, Quick Burst after a multi-hit, and Feedback after a glance. World uses deterministic practice rolls. False Retreat saves both landing positions through User and gives you five seconds to return to the marker. Damage fields, attached effects, absorbs, and healing procs run on the World clock.

The practice creatures have melee attacks. Abilities that also interrupt a cast, purge an enemy buff, drain Endurance, or penetrate armor need an opponent with those systems to exercise that part of the spell. Triage restores health, replenishes an equipped shield and generates an Actuator. Temporary absorbs and equipment shields track their own remaining amounts.

The build-16042 player grant catalog in `data/spell_catalog.csv` covers levels 1–50. Each row preserves the class, grant ID, level, prerequisite, base ability, localized name, granted spell and tier, other tiers, mechanic alternate, direct cast triggers, and direct effects. Prerequisite terms use the table’s type/comparison/object/value order. To regenerate it, run `python3 tools/export_spell_catalog.py /path/to/extracted/tables /path/to/en-US.bin`. The catalog includes conditional grants and higher tiers for reference. World enables the implemented tier-one grants in `data/ability_grants.csv`.

### Level 12 class abilities

At 43,830 cumulative XP each class learns two more tier-one abilities. The eight action slots remain available. On a GM account, enter `/say .modify level 12` and bind the new abilities in Ability Builder.

| Class | Abilities | What to try |
| --- | --- | --- |
| Warrior | Atomic Spear, Emergency Reserves | Glance an incoming swing to open Atomic Spear for five seconds. Emergency Reserves restores an equipped shield and grants one Interrupt Armor for five seconds. |
| Engineer | Mortar Strike, Bruiserbot | Spend 25 Volatility on a blast that deals more damage within three metres of impact. Summon Bruiserbot alongside Artillerybot. Select an enemy and press Bruiserbot again to command Blitz and draw its attacks for four seconds. |
| Esper | Fade Out, Soothe | Jump back eight metres and pacify nearby enemies for four seconds. Hold Soothe for 1.25 or 2.5 seconds before releasing for a stronger heal and one or two Psi Points. |
| Medic | Restrictor, Quantum Cascade | Blink back twelve metres and draw a creature through the field at the departure point. Quantum Cascade costs one Actuator and allows another ability to start while its pulses continue. |
| Stalker | Tether Mine, Razor Disk | A mine lasts thirty seconds and tethers the first foe that enters its trigger area. The tether allows three metres of movement for 7.5 seconds. Razor Disk hits enemies in a line and applies a ten-second deflect debuff. |
| Spellslinger | Rapid Fire, Void Slip | Press Rapid Fire repeatedly during its seven-second sequence. Spell Surge waives the ability cooldown. Void Slip drops enemy threat and separates you from ordinary units for 3.5 seconds. Press again to return early. |

World places Tether Mine at the selected foe within twenty metres or at the caster’s feet. These cast packets carry a unit ID. Free cursor placement still needs a stock-client targeting trace. Bruiserbot taunts the practice creatures, which currently attack with melee swings.

To test shield restoration, apply `sql/local_practice_shield.sql` after the Servicebot fixture and restart the World workers. The bot drops **Scout’s Resonant Aegis**. Equip it in shield slot 15 at level six or higher. On this realm it holds 250 shield, redirects half of incoming melee damage, and begins recharging six seconds after a hit. Those values are practice tuning. Triage and Emergency Reserves can restore it during combat.

### Stalker combat practice

Run `SOURCE sql/schema.sql` and `SOURCE sql/local_training_target.sql` in the realm database, then restart World. The second fixture places a hostile **Target Dummy** in world 3460, zone 5966 at `(145.397, -881.608, -417.391)`. It can share the area with the friendly Rowsdower.

For Shred, select the dummy and face it within 6.5 units. With the starter weapon alone, each hit deals 25 physical damage and starts a one-second cooldown. For Impale, face up to two enemies within seven units and press 2. World checks a 70-degree cone, spends 35 suit power on a hit and starts a half-second cooldown. With starter equipment, level-one Impale deals 32 damage from the front or 35 from behind. Nearby players receive the cast and the resulting health changes.

The local realm gives a Stalker 100 suit power on world entry or Holocrypt revival and regenerates five per second. The dummy starts at 200 health, survives at one health, and recovers fully after five seconds without a hit.

For a sparring partner, apply the current schema and `sql/local_practice_bot.sql`, then restart World. The **Sabotaged Servicebot** probe bot spawns four units west of the Target Dummy in zone 5966. It stays idle until struck, follows its current threat target on level ground, and stops within 2.5 units to deal 25 damage every two seconds. Moving more than 20 units from its spawn or leaving the session removes you from its threat list. The fight ends when the list is empty. The bot walks home and regains its 150 health. Six hits of Shred kill a full-health bot. Its corpse remains for four seconds, then disappears. Ten seconds after death a fresh bot appears at the saved spawn with 150 health and a new unit ID. These timers are local realm settings. Restarting World reloads a live bot from MySQL.

To test player death, hit the Servicebot once and stay in melee range. From full health its 40th unmitigated swing kills the player. When fighting a solo player, it then returns home. The stock death dialog offers the Holocrypt. Choosing it restores 1,000 health and movement control at the local revive point in zone 5966, near `(121.186, -880.526, -448.565)`. Nearby players see the death and revival. User records deaths in MySQL so a player who signs out while dead returns to the dialog. On revival, User saves the new location and clears the death record in one transaction.

### A hostile encounter in zone 5966

Apply `sql/schema.sql`, `sql/local_practice_bot.sql`, and `sql/local_servicebot_encounter.sql`, then restart the World workers. A second Sabotaged Servicebot stands 24 units east of the Target Dummy at (169.397, -881.608, -417.391). Approach within eight units and it chases and attacks without a player casting first. Both player factions are hostile to the bot according to build-16042 `Faction2Relationship` row 746 and the player faction parent in `Faction2`. Placement, detection distance, and the level-ground check are practice settings. The original sparring bot still waits for the first hit.

World picks the nearest living, unstealthed player of an eligible faction in its zone. Stalker stealth prevents initial detection. Each World instance runs its own encounter. The sentry uses the Servicebot template’s threat, leash, respawn, loot and XP configuration, and counts toward the local kill quest.

All six classes recover health after combat. Once hostile creatures have dropped the player from their threat lists and the five-second combat timeout has elapsed, the next second restores 1% of maximum health. Recovery repeats once per second up to full health. This is a local recovery rate. The owner and nearby players receive each health change.

### Servicebot loot

Apply `sql/schema.sql` and `sql/local_practice_bot.sql`, then restart World. The character who lands the killing blow gets one **Broken Gears** drop at the kill site. Use **Vacuum Loot** within 16 units to collect it. The ground drop lasts 60 seconds, independently of the corpse and the next spawn.

User saves pickups in `character_inventory` and sends the saved item IDs, bag slots and stack counts on world entry. Broken Gears stack to 100. If all 16 base bag slots are occupied, a pickup can still fill a partial stack. A drop that cannot fit stays on the ground until it expires.

### Equipping a Servicebot drop

Apply `sql/local_practice_gear.sql` after the Servicebot fixture and restart User and all World workers together. The Servicebot now drops **Remarkable Stalker’s Exanweave Augment** alongside Broken Gears. Any class can equip this build-16042 implant at level 5. Open the character equipment panel and drag the augment from your bag to the implant slot. Drag it back to a bag slot to unequip it.

The implant contributes 20.0475 Assault Power and 20.0475 Support Power on the practice realm. World uses the equipped totals and each ability’s damage, healing or absorption coefficients. A Stalker’s Shred hits the Target Dummy for 27 with the implant and 25 after removing it. A level-six Esper’s Mind Over Body heals for 112 with the implant and 106 without it, before overheal. User saves the item’s GUID and location in MySQL. Entering a private instance or signing back in restores the item and both ratings.

### Managing bag slots

Drag a bag item to an empty slot to move it, or onto a different item to exchange their slots. Dragging Broken Gears onto another stack fills the destination up to 100 and leaves any excess at the source. Use the client’s split-stack action to move part of a stack into an empty slot, or its destroy action to free a slot. These operations cover the 16 base inventory slots. User saves each change in MySQL before sending the inventory update.

For an existing installation, stop User, apply `sql/schema.sql`, and restart User. The schema copies existing loot claims to character-owned receipts so that merging or discarding a stack keeps its pickups recorded.

### Noelia’s practice quest

Apply `sql/schema.sql`, `sql/local_practice_bot.sql` and `sql/local_servicebot_quest.sql`, then restart User and the World workers together. Talk to **Noelia** near the Target Dummy in zone 5966 at `(150.397, -881.608, -421.391)`. Both factions can accept **Cryo Awakening Protocol**. The build-16042 journal asks for ten Holobots. On the local realm, killing Sabotaged Servicebots also counts toward those ten. Return to Noelia for one **Broken Gears**. This extra target and item reward are local practice settings.

Each living party member with the quest gets one kill credit within 50 units of the creature, in the same zone and instance. Each character turns in individually. User saves progress, tracking and completion in MySQL. A full bag leaves the reward available for a later turn-in.

### Character experience

After applying the schema and the Servicebot and Noelia fixtures, apply `sql/local_practice_xp.sql` and restart User and all World workers together. A Sabotaged Servicebot kill awards 70 XP to its killer and to living party members within 50 units in the same zone and instance. Players can earn kill XP before accepting the quest or after turning it in. Completing Noelia’s quest awards another 100 XP once, together with the bag item. These amounts are local practice settings.

The roster, XP bar and live player level use the cumulative thresholds from build 16042’s `XpPerLevel` table. Level two begins at 655 XP. Starting at zero, ten kills and one turn-in leave the character at 800 total XP, or 145 into level two. Existing characters start at zero XP. The experience curve ends at level 50.

### Local chat

Type `/say Hello` after entering the world. Players in the same world on the same realm hear plain-text messages from up to 155 units away, measured in three dimensions from the speaker’s current position. This range applies even across zone boundaries. The speaker receives one acknowledgement, including when speaking alone. Each nearby listener receives the line with the speaker’s character name and live unit ID. Lines can contain up to 499 UTF-16 code units. [Local chat protocol and routing](https://github.com/NexusTomorrow/server/blob/dd9b230268004f02e6dc088b7c56d44171fe58ed/Source/NexusTomorrow.Maps/Chat/MapChat.cs)

### Parties

Use the client's group invitation by character name. The invitee can accept or decline in the group dialog. User maintains the five-character roster, publishes party membership for visible units, and keeps the group together during World transfers. The leader can invite or disband. Members can leave individually. Logging out releases the member. When the leader leaves, the next member leads if at least two members remain. A party with one remaining member disbands. Invitations expire after one minute. [Build-16042 group packet layouts](https://github.com/NexusTomorrow/server/blob/dd9b230268004f02e6dc088b7c56d44171fe58ed/Source/NexusTomorrow.Network.Codec/Facts/wire-facts-16042.jsonl)

At the Target Dummy, each party member can use `/say !portal` from the public instance to enter the party’s shared practice map. The first reservation pins a private worker for this party. Members keep the same party and map when the leader changes. In combat both members see the same Servicebot health and death. The character landing the killing blow receives the drop. Solo practice maps keep their own creatures and loot.

Using the portal inside any private map returns you to public. Leaving or disbanding a party ends new admissions to its map for departing members. Characters already inside can finish their visit. Logging out of a party map ends party membership and returns the character to public on the next login at the saved position. Personal map assignments and collected items remain in MySQL.

### Private whispers

Use `/whisper` with another online character’s full name to send a plain-text message anywhere on the same realm, including across worlds. Names are case-insensitive. Only the addressed character receives the message. The sender gets an acknowledgement naming the recipient, or a delivery failure if the character is unavailable. A character can send and receive whispers from world entry until logout or disconnect. Whispers use the same 499 UTF-16 code unit limit as `/say`. [Whisper request format](https://github.com/NexusTomorrow/server/blob/dd9b230268004f02e6dc088b7c56d44171fe58ed/Source/NexusTomorrow.Network.World/Message/Model/Chat/ChatWhisper.cs)

## Login and handoff

1. STS accepts `/Sts/Connect`. On `/Auth/LoginStart` it looks up the requested login in MySQL and sends a fresh SRP challenge using that account’s stored salt and verifier.
2. On `/Auth/KeyData` the server verifies the client proof and returns its own proof. Subsequent STS messages use separate RC4 streams for each direction, including `/Auth/LoginFinish`.
3. After login, the client can list its game account and call `/Auth/RequestGameToken`. Each request issues a random UUID and replaces the account's previous token. Tokens live in memory for two minutes and disappear on restart.
4. On the binary connection, the client answers `ServerHello` with `ClientHelloAuth`, including its account name and the token in Windows GUID byte order. The server checks build 16042, validates the frame, and atomically spends the token for the matching account. It sends `ServerAuthAccepted` on success or `ServerAuthDenied` for a build or token mismatch. Malformed frames close only the affected connection.
5. On acceptance, auth sends the realm announcements and `ServerRealmInfo` with the local realm name, endpoint, account ID and a fresh 16-byte session key. Auth records a digest of the session key and a two-minute expiration in MySQL. User redeems the ticket with one conditional delete that matches the account, realm, digest and expiration. A subsequent successful binary login replaces any unspent ticket for that account.
6. The client connects to the advertised endpoint. User sends an enveloped greeting and validates the account name, ID and ticket in `ClientHelloRealm`. The client sends that hello under the build key. Subsequent traffic uses the key derived from the validated ticket. The auth socket can stay open alongside the world socket.
7. User grants two character slots. Character-list requests return that account's saved characters and offered creation options. Realm selection reports the account's character count. Choosing the current realm keeps the world connection open.
8. Selecting a saved character starts the loading screen. The server sends the world and spawn position, creates the character's unit, assigns it to the player, and supplies the path, world settings, movement control and initial player state. Once the client sends its tagged `WorldReady` message, the server sends `WorldEntryComplete` once for that arrival.

The legacy SRP variant and RC4 are used for client compatibility on loopback. Each listener serves up to 16 concurrent connections. STS caps headers at 4 KiB and bodies at 16 KiB. Binary auth and world cap frames at 64 KiB. Both answer bare transport pings with the same one-byte index before and after authentication. World allows five seconds for the initial hello and two minutes between subsequent world frames, including keepalives.

## Verify the exchange

The socket suite requires the MySQL CLI and a test database account allowed to create and drop databases named `wildstar_test_*`. It uses the same `WILDSTAR_DB_*` connection settings and generates a new database name per test.

```sh
dub test
dub build -c authserver
dub build -c worldserver
python3 tests/test_spell_catalog.py
python3 tests/auth_smoke.py -v
```

The Python suite starts Auth, User and a separate World worker, assigns ephemeral client ports, and exercises simultaneous SRP logins for separate players, ticket expiry and concurrent redemption, account isolation, character creation, world entry, movement and persistence after restart. It also checks that stopping Auth preserves an established realm session, and that characters imported from SQLite can enter at their saved location. The multiplayer tests decode spawns, movements and removals on both sockets as players cross the visibility thresholds, return to range, log out and disconnect. A worker interruption test keeps a roster socket open, kills and restarts only World, and re-enters at the saved position. Set `WILDSTAR_TEST_STANDALONE=1` to run the gameplay suite with User and World in one process.

## Lessons carried over from dmangos

| Experience in dmangos | Decision here |
| --- | --- |
| Moving packet construction out of gameplay required a dedicated migration (`docs/PROTOCOL.md`). | `wildstar.protocol` owns opcodes, framing and bit layout. The auth listener receives a typed login request and asks the protocol layer to encode the result. |
| Separating the connection from the character made it possible to reason about their lifetimes independently (`docs/DESIGN.md`). | User owns the realm session and character persistence. World owns the live unit for the duration of a visit. |
| The socket harness and per-module provenance made regressions and protocol assumptions traceable (`tools/harness`, `PROVENANCE.md`). | The first exchange has an independent TCP fixture and pinned wire references below. |

## Wire reference

The reference implementation targets build 16042. Its binary frame starts with a little-endian 32-bit total length and a 16-bit opcode. The greeting body contains a five-bit connection type, so the following 32-bit field starts partway through a byte. [NexusForever build target](https://github.com/NexusForever/NexusForever/blob/65773cff3afdc14a5c00e068260d021d0d46608d/README.md) · [Frame](https://github.com/NexusForever/NexusForever/blob/65773cff3afdc14a5c00e068260d021d0d46608d/Source/NexusForever.Network/Packet/ServerGamePacket.cs) · [Bit order](https://github.com/NexusForever/NexusForever/blob/65773cff3afdc14a5c00e068260d021d0d46608d/Source/NexusForever.Network/GamePacketWriter.cs)

The greeting uses the auth listener’s defaults and field order. The reply starts with a 32-bit build. [Auth greeting values](https://github.com/NexusForever/NexusForever/blob/65773cff3afdc14a5c00e068260d021d0d46608d/Source/NexusForever.AuthServer/Network/AuthSession.cs) · [Greeting layout](https://github.com/NexusForever/NexusForever/blob/65773cff3afdc14a5c00e068260d021d0d46608d/Source/NexusForever.Network/Message/Model/ServerHello.cs) · [Opcodes](https://github.com/NexusForever/NexusForever/blob/65773cff3afdc14a5c00e068260d021d0d46608d/Source/NexusForever.Network/Message/GameMessageOpcode.cs) · [Client hello layout](https://github.com/NexusForever/NexusForever/blob/65773cff3afdc14a5c00e068260d021d0d46608d/Source/NexusForever.Network.Auth/Message/Model/ClientHelloAuth.cs)

STS framing, proof material and key switching follow the published login flow. The packet cipher has an independent build-key test vector. [STS request and response framing](https://github.com/NexusForever/NexusForever/blob/65773cff3afdc14a5c00e068260d021d0d46608d/Source/NexusForever.StsServer/Network/StsSession.cs) · [Login exchange](https://github.com/NexusForever/NexusForever/blob/65773cff3afdc14a5c00e068260d021d0d46608d/Source/NexusForever.StsServer/Network/Message/Handler/AuthenticationHandler.cs) · [SRP variant](https://github.com/NexusForever/NexusForever/blob/65773cff3afdc14a5c00e068260d021d0d46608d/Source/NexusForever.Cryptography/Srp6Provider.cs) · [Binary envelope](https://github.com/NexusForever/NexusForever/blob/65773cff3afdc14a5c00e068260d021d0d46608d/Source/NexusForever.Cryptography/PacketCrypt.cs) · [Cipher vectors](https://github.com/NexusTomorrow/server/blob/dd9b230268004f02e6dc088b7c56d44171fe58ed/Tests/NexusTomorrow.Transport.Tests/PacketCipherTests.cs)

The auth listener selects the one local realm for the initial handoff. The explicit realm list and selection messages run on the authenticated world socket. [Realm handoff layout](https://github.com/NexusForever/NexusForever/blob/65773cff3afdc14a5c00e068260d021d0d46608d/Source/NexusForever.Network.Auth/Message/Model/ServerRealmInfo.cs) · [World hello](https://github.com/NexusForever/NexusForever/blob/65773cff3afdc14a5c00e068260d021d0d46608d/Source/NexusForever.Network.World/Message/Model/Pregame/ClientHelloRealm.cs) · [Realm list entry](https://github.com/NexusForever/NexusForever/blob/65773cff3afdc14a5c00e068260d021d0d46608d/Source/NexusForever.Network.World/Message/Model/Pregame/RealmInfo.cs) · [Current realm selection](https://github.com/NexusForever/NexusForever/blob/65773cff3afdc14a5c00e068260d021d0d46608d/Source/NexusForever.WorldServer/Network/Message/Handler/Character/ClientSelectRealmHandler.cs) · [Character list layout](https://github.com/NexusForever/NexusForever/blob/65773cff3afdc14a5c00e068260d021d0d46608d/Source/NexusForever.Network.World/Message/Model/Pregame/ServerCharacterList.cs)

Creation uses the nested world request and returns a six-bit result code. The optional catalog reads the numeric fields of the 16042 client table. [Character create request](https://github.com/NexusTomorrow/server/blob/dd9b230268004f02e6dc088b7c56d44171fe58ed/Source/NexusTomorrow.Network.World/Message/Model/Pregame/CharacterCreate.cs) · [Create result](https://github.com/NexusTomorrow/server/blob/dd9b230268004f02e6dc088b7c56d44171fe58ed/Source/NexusTomorrow.Network.World/Message/Model/Pregame/CharacterCreateResult.cs) · [Character creation fields](https://github.com/NexusForever/NexusForever/blob/65773cff3afdc14a5c00e068260d021d0d46608d/Source/NexusForever.GameTable/Model/CharacterCreationEntry.cs)

The arrival order and tagged ready handshake follow the build-16042 world-entry exchange. The local realm uses the common novice starting coordinates for both factions. [World-entry sequence](https://github.com/NexusTomorrow/server/blob/dd9b230268004f02e6dc088b7c56d44171fe58ed/Source/NexusTomorrow.Maps/WorldEntry.cs) · [Client world-ready message](https://github.com/NexusTomorrow/server/blob/dd9b230268004f02e6dc088b7c56d44171fe58ed/Source/NexusTomorrow.Network.World/Message/Model/WorldEntry/WorldReady.cs) · [Novice starting locations](https://github.com/NexusForever/NexusForever/blob/65773cff3afdc14a5c00e068260d021d0d46608d/Source/NexusForever.Database.Character/CharacterContext.cs#L546)

The local realm reads tagged client movement batches and zone changes. Movement commands in a batch can change the platform, position and facing independently. [ClientMovement layout](https://github.com/NexusTomorrow/server/blob/dd9b230268004f02e6dc088b7c56d44171fe58ed/Source/NexusTomorrow.Network.World/Message/Model/Movement/ClientMovement.cs) · [Position and platform handling](https://github.com/NexusTomorrow/server/blob/dd9b230268004f02e6dc088b7c56d44171fe58ed/Source/NexusTomorrow.Gateway/World/MovementReads.cs)

Observers receive unit creation and path packets, movement batches with the moving unit’s ID and clock, and a unit destruction packet on departure. [Remote unit creation](https://github.com/NexusTomorrow/server/blob/dd9b230268004f02e6dc088b7c56d44171fe58ed/Source/NexusTomorrow.Maps/WorldEntry.cs) · [UnitMovement layout](https://github.com/NexusTomorrow/server/blob/dd9b230268004f02e6dc088b7c56d44171fe58ed/Source/NexusTomorrow.Network.World/Message/Model/Movement/UnitMovement.cs) · [UnitDestroyed layout](https://github.com/NexusTomorrow/server/blob/dd9b230268004f02e6dc088b7c56d44171fe58ed/Source/NexusTomorrow.Network.World/Message/Model/Entity/UnitDestroyed.cs)
