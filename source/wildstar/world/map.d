module wildstar.world.map;

import std.exception : enforce;
import core.time : MonoTime, seconds, msecs;
import std.algorithm : min;
import std.math : abs, atan2, ceil, cos, sin, sqrt, PI;
import wildstar.world.combat;
import wildstar.world.loot;
import wildstar.world.character : Character, CharacterLocation;
import wildstar.world.experience;
import wildstar.world.quest : CreatureKill;
import wildstar.world.creature : CreatureSpawn;

enum MovementKind : uint
{
    time = 0, platform = 1, position = 2, velocity = 8, clearVelocity = 10,
    move = 11, clearMove = 13, rotation = 14, faceUnit = 18, spin = 20, state = 24, mode = 27
}

struct MovementCommand
{
    MovementKind kind;
    uint platform;
    float[3] vector;
    // Validated command bits, including the five-bit type, in the decoded packet.
    const(ubyte)[] wire;
    size_t offset, length;
}

struct MovementBatch
{
    uint time;
    MovementCommand[] commands;
}

struct ChatLine
{
    ushort chatId;
    string text;
}

enum MapAction { ignored, controlReceipt, ready, movement, zoneChange, logoutStart, logoutCancel, logoutConfirm }

struct MapRequest
{
    MapAction action;
    uint controlTicket;
    ushort zone;
    MovementBatch movement;
}

enum MapEvent { none, entered, logoutStarted, left, portal }

enum PeerAction { appeared, moved, disappeared }
private alias ObserveLife = void delegate(WorldUnit);
private alias ObserveHit = void delegate(const ref CombatHit, bool showCast);
private alias ObserveHealth = void delegate(uint, uint);
private alias Observe = void delegate(PeerAction, WorldUnit, MovementBatch, bool);
private alias Hear = void delegate(WorldUnit, ChatLine);
private alias ObserveCreature = void delegate(const ref CreatureSpawn, PeerAction);

/// One visit to the map. Only the owning session's worker dispatches requests to this unit.
final class WorldUnit
{
    const uint id;
    const Character character;
    private uint currentLevel;
    uint level() const @safe { return currentLevel; }
    private CharacterLocation currentLocation;
    CharacterLocation location() const @safe { return currentLocation; }
    enum uint maxHealth = 1000;
    private uint currentHealth = maxHealth;
    uint health() const @safe { return currentHealth; }

    private enum Phase { loading, spawned, loggingOut }
    private Phase phase;
    private bool hasControl;
    private uint grantTicket;
    uint controlTicket() const @safe { return grantTicket; }
    private bool onPlatform;

    private LocalMap map;
    private Observe observe;
    private ObserveLife observeLife;
    private bool delegate() saveDeath;
    private void delegate(const ref GroundLoot, LootEvent) observeLoot;
    private bool[uint] visibleLoot;
    private ObserveCreature observeCreature;
    private ObserveHit observeHit;
    private ObserveHealth observeHealth;
    private void delegate(uint, uint) observeLevel;
    private MonoTime nextCast;
    private uint power = maxSuitPower;
    private ulong nextPowerTick;
    private void delegate(uint, uint) observePower;
    int suitPower() const @safe { return cast(int)power; }
    private uint selectedCreature;
    private bool[uint] visibleCreatures;
    private Hear hear;
    // A viewer is present from create to destroy. Its first relay resets the clock.
    private bool[uint] viewers;
    private bool hasMoved;
    private uint lastTime;
    private MovementCommand[4] motion;
    uint senderTime() const @safe { return lastTime; }
    const(MovementCommand)[] activeMotion() const @safe { return motion[]; }

    private this(LocalMap map, uint id, Character character)
    {
        this.map = map;
        this.id = id;
        this.character = character;
        currentLevel = character.level;
        grantTicket = id;
        currentLocation = character.location;
        if (character.dead) currentHealth = 0;
    }

    private alias ReportLocation = void delegate(CharacterLocation);

    private void move(MovementBatch batch)
    {
        if (!batch.commands.length || (hasMoved && cast(int)(batch.time - lastTime) < 0))
            return;
        auto next = currentLocation;
        auto nextMotion = motion;
        foreach (ref command; batch.commands)
        {
            switch (command.kind)
            {
                case MovementKind.platform:
                    onPlatform = command.platform != 0;
                    break;
                case MovementKind.position:
                    if (!onPlatform)
                        next.position = command.vector;
                    break;
                case MovementKind.rotation:
                    if (!onPlatform)
                        next.yaw = command.vector[0];
                    break;
                case MovementKind.clearVelocity:
                case MovementKind.velocity:
                    nextMotion[0] = command;
                    break;
                case MovementKind.clearMove:
                case MovementKind.move:
                    nextMotion[1] = command;
                    break;
                case MovementKind.state:
                    nextMotion[2] = command;
                    break;
                case MovementKind.mode:
                    nextMotion[3] = command;
                    break;
                default:
                    break;
            }
        }
        currentLocation = next;
        lastTime = batch.time;
        hasMoved = true;
        motion = nextMotion;
        map.updateVisibility(this, batch);
    }

    MapEvent update(MapRequest request, ReportLocation report)
    {
        CharacterLocation before, after;
        MapEvent event;
        synchronized (map)
        {
            before = currentLocation;
            event = apply(request);
            after = currentLocation;
        }
        // Only the owning session writes positions, in input order.
        if (before != after) report(after);
        return event;
    }

    private MapEvent apply(MapRequest request)
    {
        final switch (request.action)
        {
            case MapAction.ready:
                if (phase == Phase.loading)
                {
                    if (health && request.zone) currentLocation.zone = request.zone;
                    phase = Phase.spawned;
                    return MapEvent.entered;
                }
                break;
            case MapAction.controlReceipt:
                if (health && request.controlTicket == grantTicket) hasControl = true;
                break;
            case MapAction.movement:
                if (hasControl && phase != Phase.loading)
                    move(request.movement);
                break;
            case MapAction.zoneChange:
                if (hasControl && phase != Phase.loading && request.zone && currentLocation.zone != request.zone)
                {
                    currentLocation.zone = request.zone;
                    foreach (ref drop; map.drops) map.updateLootVisibility(this, drop);
                }
                break;
            case MapAction.logoutStart:
                if (phase == Phase.spawned)
                {
                    phase = Phase.loggingOut;
                    return MapEvent.logoutStarted;
                }
                break;
            case MapAction.logoutCancel:
                if (phase == Phase.loggingOut)
                    phase = Phase.spawned;
                break;
            case MapAction.logoutConfirm:
                if (phase == Phase.loggingOut)
                    return MapEvent.left;
                break;
            case MapAction.ignored:
                break;
        }
        return MapEvent.none;
    }

    void revive(ReportLocation saveRevival)
    {
        // While dead the map accepts no movement or hits. Only this session can revive.
        CharacterLocation destination;
        synchronized (map)
        {
            if (health || phase != Phase.spawned) return;
            enum localHolocrypt = CharacterLocation(3460, [121.1861f, -880.52594f, -448.56503f],
                -1.6206311f, 5966);
            destination = location.world == localHolocrypt.world ? localHolocrypt : location;
        }
        saveRevival(destination);
        synchronized (map)
        {
            currentLocation = destination;
            currentHealth = maxHealth;
            ++grantTicket;
            hasMoved = false;
            lastTime = 0;
            observeLife(this);
            if (power != maxSuitPower)
            {
                power = maxSuitPower;
                nextPowerTick = 0;
                map.publishPower(this);
            }
            map.updateVisibility(this, MovementBatch.init, true);
        }
    }
}

final class LocalMap
{
    private WorldUnit[ulong] units;
    private uint lastUnit;
    private immutable uint unitLimit;
    private uint lastCast;
    private ulong simulationTime;
    private enum meleeReach = 2.5;
    private enum leashRadius = 20;
    private enum swingInterval = 2_000;
    private CreatureSpawn[][ushort] creaturesByWorld;

    this(CreatureSpawn[] spawns, bool privateInstance = false)
    {
        // Keep stale selection and control IDs from resolving to units on the other worker.
        enum firstPrivateId = 0x4000_0000u;
        lastUnit = privateInstance ? firstPrivateId - 1 : 0;
        unitLimit = privateInstance ? uint.max : firstPrivateId - 1;
        foreach (spawn; spawns)
        {
            spawn.unitId = allocateUnitId();
            creaturesByWorld[spawn.location.world] ~= spawn;
        }
    }

    private GroundLoot[uint] drops;

    private void dropLoot(WorldUnit killer, const ref CreatureSpawn creature)
    {
        import std.uuid : randomUUID;
        GroundLoot drop;
        drop.sourceId = allocateUnitId();
        drop.lootId = allocateUnitId();
        drop.characterId = killer.character.id;
        drop.claimKey = randomUUID().data;
        drop.location = creature.location;
        drop.item = creature.loot;
        drop.expiresAt = simulationTime + 60_000;
        drops[drop.sourceId] = drop;
        updateLootVisibility(killer, drop);
    }

    private void updateLootVisibility(WorldUnit unit, const ref GroundLoot drop)
    {
        if (unit.character.id != drop.characterId || unit.observeLoot is null) return;
        bool visible = (drop.sourceId in unit.visibleLoot) !is null;
        auto radius = visible ? leaveRadius : enterRadius;
        bool nearby = unit.location.world == drop.location.world && unit.location.zone == drop.location.zone &&
            distanceSquared(unit.location, drop.location) <= radius * radius;
        if (nearby == visible) return;
        if (nearby) unit.visibleLoot[drop.sourceId] = true;
        else unit.visibleLoot.remove(drop.sourceId);
        unit.observeLoot(drop, nearby ? LootEvent.appeared : LootEvent.disappeared);
    }

    // The session owns collection for this character. Snapshot eligible drops
    // under the map lock, then let User commit to MySQL outside the simulation.
    GroundLoot[] nearbyLoot(WorldUnit unit, uint source, uint item, bool vacuum)
    {
        GroundLoot[] found;
        synchronized (this)
        {
            if (!unit.health || unit.phase != WorldUnit.Phase.spawned) return found;
            foreach (id; unit.visibleLoot.byKey)
            {
                auto d = drops[id];
                if ((vacuum || (source == id && item == d.lootId)) && d.characterId == unit.character.id &&
                    unit.location.world == d.location.world && unit.location.zone == d.location.zone &&
                    distanceSquared(unit.location, d.location) <= 16 * 16)
                    found ~= d;
            }
        }
        return found;
    }

    void removeLoot(uint source, bool taken)
    {
        synchronized (this)
        {
            auto drop = source in drops;
            if (!drop) return;
            auto owner = drop.characterId in units;
            if (owner && (*owner).visibleLoot.remove(source))
                (*owner).observeLoot(*drop, taken ? LootEvent.taken : LootEvent.disappeared);
            drops.remove(source);
        }
    }

    private uint allocateUnitId()
    {
        enforce(lastUnit < unitLimit, "World unit IDs exhausted");
        return ++lastUnit;
    }

    WorldUnit enter(Character character, uint health = WorldUnit.maxHealth)
    {
        synchronized (this)
        {
            if (character.id in units)
                return null;
            auto unit = new WorldUnit(this, allocateUnitId(), character);
            enforce(health > 0 && health <= WorldUnit.maxHealth, "Invalid arrival health");
            if (!character.dead) unit.currentHealth = health;
            units[character.id] = unit;
            return unit;
        }
    }

    private enum enterRadius = 128;
    private enum leaveRadius = 160;
    private enum sayRadius = 155;

    private static double distanceSquared(CharacterLocation a, CharacterLocation b) @safe
    {
        double squared = 0;
        foreach (i; 0 .. 3)
        {
            double delta = cast(double)a.position[i] - b.position[i];
            squared += delta * delta;
        }
        return squared;
    }

    // Called under the map lock after entry or a committed movement batch.
    // The create already includes the movement that brought the pair into range.
    private void updateVisibility(WorldUnit unit, MovementBatch batch, bool revived = false)
    {
        foreach (other; units)
        {
            if (other is unit || other.observe is null || other.location.world != unit.location.world)
                continue;

            auto first = other.id in unit.viewers;
            auto squared = distanceSquared(unit.location, other.location);
            if (!first)
            {
                if (squared <= enterRadius * enterRadius)
                {
                    unit.viewers[other.id] = true;
                    other.viewers[unit.id] = true;
                    other.observe(PeerAction.appeared, unit, MovementBatch.init, false);
                    unit.observe(PeerAction.appeared, other, MovementBatch.init, false);
                }
            }
            else if (squared > leaveRadius * leaveRadius)
            {
                unit.viewers.remove(other.id);
                other.viewers.remove(unit.id);
                other.observe(PeerAction.disappeared, unit, MovementBatch.init, false);
                unit.observe(PeerAction.disappeared, other, MovementBatch.init, false);
            }
            else if (revived)
            {
                other.observeLife(unit);
                *first = true; // next client movement starts a new clock
            }
            else if (batch.commands.length)
            {
                other.observe(PeerAction.moved, unit, batch, *first);
                *first = false;
            }
        }

        foreach (ref drop; drops)
            updateLootVisibility(unit, drop);
        auto creatures = unit.location.world in creaturesByWorld;
        if (creatures is null) return;
        foreach (ref creature; *creatures)
            updateCreatureVisibility(unit, creature, false);
    }

    private void updateCreatureVisibility(WorldUnit unit, const ref CreatureSpawn creature, bool movementChanged)
    {
        bool visible = (creature.unitId in unit.visibleCreatures) !is null;
        auto radius = visible ? leaveRadius : enterRadius;
        bool nearby = creature.life != CreatureSpawn.Life.absent &&
            distanceSquared(unit.location, creature.location) <= radius * radius;
        if (nearby != visible)
        {
            if (nearby)
                unit.visibleCreatures[creature.unitId] = true;
            else
            {
                unit.visibleCreatures.remove(creature.unitId);
                if (unit.selectedCreature == creature.unitId) unit.selectedCreature = 0;
            }
            unit.observeCreature(creature, nearby ? PeerAction.appeared : PeerAction.disappeared);
        }
        else if (visible && movementChanged)
            unit.observeCreature(creature, PeerAction.moved);
    }

    void tick(ulong milliseconds)
    {
        synchronized (this)
        {
            simulationTime = milliseconds;
            foreach (unit; units)
                if (unit.nextPowerTick && milliseconds >= unit.nextPowerTick && unit.health)
                {
                    auto ticks = 1 + (milliseconds - unit.nextPowerTick) / 1000;
                    unit.power += cast(uint)min(maxSuitPower - unit.power, ticks * suitPowerPerSecond);
                    unit.nextPowerTick = unit.power == maxSuitPower ? 0 : unit.nextPowerTick + 1000 * ticks;
                    publishPower(unit);
                }
            uint[] expired;
            foreach (id, ref drop; drops)
                if (drop.expiresAt <= milliseconds) expired ~= id;
            foreach (id; expired) removeLoot(id, false);
            foreach (creatures; creaturesByWorld)
                foreach (ref creature; creatures)
                {
                    if (creature.life != CreatureSpawn.Life.alive)
                    {
                        advanceRespawn(creature);
                        continue;
                    }
                    if (creature.trainingTarget && !creature.meleeDamage && creature.health < creature.maxHealth &&
                        MonoTime.currTime >= creature.recoverAt)
                    {
                        creature.health = creature.maxHealth;
                        foreach (viewer; units)
                            if (creature.unitId in viewer.visibleCreatures)
                                viewer.observeHealth(creature.unitId, creature.health);
                    }
                    bool changed;
                    if (creature.opponentCharacter || creature.returningHome)
                        changed = advanceMelee(creature);
                    else if (creature.wanderRadius)
                        changed = creature.advance(milliseconds);
                    else continue;
                    refreshCreatureVisibility(creature, changed);
                }
        }
    }

    private void refreshCreatureVisibility(const ref CreatureSpawn creature, bool movementChanged)
    {
        foreach (unit; units)
            if (unit.location.world == creature.location.world && unit.observeCreature !is null)
                updateCreatureVisibility(unit, creature, movementChanged);
    }

    private void advanceRespawn(ref CreatureSpawn creature)
    {
        if (simulationTime < creature.lifeDeadline) return;
        if (creature.life == CreatureSpawn.Life.corpse)
        {
            creature.life = CreatureSpawn.Life.absent;
            creature.lifeDeadline += CreatureSpawn.absentDurationMs;
            // Forget the old ID and its selections before publishing the replacement.
            refreshCreatureVisibility(creature, false);
        }
        if (simulationTime >= creature.lifeDeadline)
        {
            creature.respawn(allocateUnitId(), simulationTime);
            refreshCreatureVisibility(creature, false);
        }
    }

    private bool returnHome(ref CreatureSpawn creature)
    {
        creature.opponentCharacter = 0;
        if (creature.location.position != creature.home.position)
        {
            creature.returningHome = true;
            if (creature.walking && creature.destination == creature.home.position) return false;
            creature.walkTo(creature.home.position, 4);
            return true;
        }
        creature.walkEnd = 0;
        creature.returningHome = false;
        creature.location = creature.home;
        if (creature.health != creature.maxHealth)
        {
            creature.health = creature.maxHealth;
            foreach (viewer; units)
                if (creature.unitId in viewer.visibleCreatures)
                    viewer.observeHealth(creature.unitId, creature.health);
        }
        return true;
    }

    private bool advanceMelee(ref CreatureSpawn creature)
    {
        bool changed = creature.sampleWalk(simulationTime);
        auto opponent = creature.opponentCharacter in units;
        if (!opponent || creature.returningHome) return returnHome(creature);
        auto player = *opponent;
        auto target = player.location;
        if (target.world != creature.home.world || target.zone != creature.home.zone ||
            distanceSquared(target, creature.home) > leashRadius * leashRadius ||
            abs(target.position[1] - creature.home.position[1]) >= meleeReach ||
            !player.health)
            return returnHome(creature);

        auto dx = target.position[0] - creature.location.position[0];
        auto dz = target.position[2] - creature.location.position[2];
        if (distanceSquared(target, creature.location) > meleeReach * meleeReach)
        {
            // These practice spawns walk on their home plane. Replan when the
            // target moves appreciably so observers can interpolate each leg.
            auto point = target.position;
            point[1] = creature.home.position[1];
            auto previous = creature.destination;
            if (creature.walking && abs(point[0]-previous[0]) < 0.25 &&
                abs(point[2]-previous[2]) < 0.25) return false;
            creature.walkTo(point, 4);
            return true;
        }
        auto facing = dx || dz ? atan2(-dx, -dz) : creature.location.yaw;
        changed = changed || creature.walking || abs(facing - creature.location.yaw) > 0.01;
        creature.walkEnd = 0;
        creature.location.yaw = facing;
        if (simulationTime >= creature.nextSwing)
        {
            creature.nextSwing = simulationTime + swingInterval;
            auto damage = min(creature.meleeDamage, player.health);
            if (damage == player.health && player.saveDeath !is null && !player.saveDeath())
                return changed; // retry the lethal swing after the next interval
            player.currentHealth -= damage;
            player.observeHealth(player.id, player.health);
            foreach (viewer; units)
                if (player.id in viewer.viewers)
                    viewer.observeHealth(player.id, player.health);
            if (!player.health)
            {
                player.hasControl = false;
                player.onPlatform = false;
                player.motion[] = MovementCommand.init;
                player.selectedCreature = 0;
                releaseOpponents(player);
                player.observeLife(player);
                foreach (viewer; units)
                    if (player.id in viewer.viewers)
                        viewer.observeLife(player);
                return returnHome(creature);
            }
        }
        return changed;
    }

    void say(WorldUnit speaker, ChatLine line)
    {
        synchronized (this)
        {
            if (speaker.hear is null)
                return;
            speaker.hear(speaker, line);
            foreach (listener; units)
            {
                if (listener !is speaker && listener.hear !is null &&
                    listener.location.world == speaker.location.world &&
                    distanceSquared(speaker.location, listener.location) <= sayRadius * sayRadius)
                    listener.hear(speaker, line);
            }
        }
    }

    void selectTarget(WorldUnit player, uint target)
    {
        synchronized (this)
            player.selectedCreature = (target in player.visibleCreatures) !is null ? target : 0;
    }

    uint dialogCreature(WorldUnit player, uint unitId)
    {
        synchronized (this)
        {
            if (!player.health || player.phase != WorldUnit.Phase.spawned || unitId !in player.visibleCreatures)
                return 0;
            foreach (ref npc; creaturesByWorld.get(player.location.world, null))
                if (npc.unitId == unitId && npc.life == CreatureSpawn.Life.alive &&
                    npc.location.zone == player.location.zone && distanceSquared(npc.location, player.location) <= 8 * 8)
                    return npc.creatureId;
            return 0;
        }
    }

    private void publishPower(WorldUnit player)
    {
        foreach (viewer; units)
            if (viewer.observePower !is null && (viewer is player || player.id in viewer.viewers))
                viewer.observePower(player.id, player.power);
    }

    private static double forwardTo(CharacterLocation origin, CharacterLocation target)
    {
        return -sin(origin.yaw) * (target.position[0] - origin.position[0]) -
            cos(origin.yaw) * (target.position[2] - origin.position[2]);
    }

    private CastResult checkTarget(WorldUnit caster, const ref CreatureSpawn target, bool impale)
    {
        if (target.unitId !in caster.visibleCreatures) return CastResult.noTarget;
        if (target.life != CreatureSpawn.Life.alive) return CastResult.targetDead;
        if (!target.trainingTarget && !target.meleeDamage) return CastResult.friendly;
        if (target.returningHome) return CastResult.evading;
        if (target.meleeDamage && (caster.location.zone != target.home.zone ||
            distanceSquared(caster.location, target.home) > leashRadius * leashRadius))
            return CastResult.tooFar;
        auto range = impale ? 7.0 : shredRange;
        if (distanceSquared(caster.location, target.location) > range * range) return CastResult.tooFar;
        auto forward = forwardTo(caster.location, target.location);
        auto dx = target.location.position[0] - caster.location.position[0];
        auto dz = target.location.position[2] - caster.location.position[2];
        if (forward < (impale ? sqrt(dx*dx + dz*dz) * cos(35.0 * PI / 180) : 0))
            return CastResult.facing;
        return CastResult.ok;
    }

    private CreatureKill defeated(ref CreatureSpawn target)
    {
        import std.uuid : randomUUID;
        bool wasWalking = target.walking;
        target.die(simulationTime);
        if (wasWalking) refreshCreatureVisibility(target, true);
        CreatureKill kill;
        kill.creature = target.creatureId;
        kill.unitId = target.unitId;
        kill.xp = target.killXp;
        kill.key = randomUUID().data;
        foreach (id, player; units)
            if (player.health && player.phase == WorldUnit.Phase.spawned &&
                player.location.world == target.location.world && player.location.zone == target.location.zone &&
                distanceSquared(player.location, target.location) <= 50 * 50)
                kill.nearby ~= id;
        return kill;
    }

    uint actionSetStatus(WorldUnit player)
    {
        synchronized (this)
        {
            if (player.phase != WorldUnit.Phase.spawned || player.character.option.classId != stalkerClass) return 0x17;
            if (!player.health) return 0x1b;
            if (MonoTime.currTime < player.nextCast) return 0x1e;
            foreach (ref c; creaturesByWorld.get(player.location.world, null))
                if (c.opponentCharacter == player.character.id) return 0x1e;
            return 1;
        }
    }

    CastResult castAbility(WorldUnit caster, CastRequest request, uint base, LevelChange[] delegate(CreatureKill) report = null)
    {
        CreatureKill[] kills;
        scope (success) if (report !is null)
            foreach (kill; kills) applyLevels(report(kill));
        synchronized (this)
        {
            if (caster.observeHit is null || caster.phase != WorldUnit.Phase.spawned ||
                caster.character.option.classId != stalkerClass) return CastResult.unknown;
            if (!caster.health) return CastResult.casterDead;
            if (base != shredBase && base != impaleBase) return CastResult.invalidSlot;
            bool impale = base == impaleBase;
            if (!request.target || request.target == caster.id) request.target = caster.selectedCreature;

            // Prefer a selected foe in the cone, then the closest remaining foes.
            CreatureSpawn*[] targets;
            CastResult miss = CastResult.noTarget;
            foreach (ref target; creaturesByWorld.get(caster.location.world, null))
            {
                if (!impale && target.unitId != request.target) continue;
                auto result = checkTarget(caster, target, impale);
                if (result == CastResult.ok) targets ~= &target;
                else if (target.unitId == request.target) miss = result;
            }
            if (!targets.length) return miss;
            if (targets.length > 1)
            {
                import std.algorithm : sort;
                targets.sort!((a,b) => a.unitId != b.unitId && (a.unitId == request.target ||
                    (b.unitId != request.target && distanceSquared(caster.location, a.location) <
                        distanceSquared(caster.location, b.location))));
                targets = targets[0 .. min(targets.length, 2)];
            }
            auto now = MonoTime.currTime;
            if (now < caster.nextCast) return CastResult.cooldown;
            if (impale && caster.power < impaleCost) return CastResult.lowSuitPower;
            uint cooldown = impale ? 500 : shredCooldownMs;
            caster.nextCast = now + cooldown.msecs;
            if (impale)
            {
                caster.power -= impaleCost;
                if (!caster.nextPowerTick) caster.nextPowerTick = simulationTime + 1000;
            }
            if (++lastCast == 0) ++lastCast;
            auto hit = CombatHit(lastCast, caster.id, impale ? impaleSpell : shredSpell, cooldown,
                caster.location, null, request);
            foreach (target; targets)
            {
                uint raw = shredDamage;
                if (impale)
                {
                    // The realm currently supplies zero assault power. Use the per-level
                    // terms of effects 86304 and 86308 (front and rear) before mitigation.
                    bool behind = forwardTo(target.location, caster.location) < 0;
                    raw = cast(uint)ceil(caster.level * (behind ? 34.573 : 31.43));
                }
                auto damage = min(target.meleeDamage ? target.health : target.health - 1, raw);
                target.health -= damage;
                hit.impacts ~= Impact(target.unitId, damage, target.health, target.location);
                if (!target.health) kills ~= defeated(*target);
                else if (target.meleeDamage && !target.opponentCharacter)
                {
                    target.opponentCharacter = caster.character.id;
                    target.nextSwing = simulationTime + swingInterval;
                }
                else if (target.trainingTarget) target.recoverAt = now + 5.seconds;
            }
            foreach (viewer; units)
            {
                auto seen = hit;
                seen.impacts = null;
                foreach (impact; hit.impacts)
                    if (impact.target in viewer.visibleCreatures) seen.impacts ~= impact;
                if (seen.impacts.length)
                    viewer.observeHit(seen, viewer is caster || (caster.id in viewer.viewers) !is null);
            }
            if (impale) publishPower(caster);
            foreach (target; targets)
                if (!target.health && target.loot.itemId) dropLoot(caster, *target);
            return CastResult.ok;
        }
    }

    void applyLevels(LevelChange[] changes)
    {
        synchronized (this)
            foreach (change; changes)
            {
                auto player = units.get(change.character, null);
                if (!player || player.level >= change.level) continue;
                player.currentLevel = change.level;
                foreach (viewer; units)
                    if (viewer.observeLevel !is null && (viewer is player || player.id in viewer.viewers))
                        viewer.observeLevel(player.id, change.level);
            }
    }

    // The owner's entry-complete packet has already been queued.
    void show(WorldUnit unit, Observe observe, Hear hear, ObserveCreature observeCreature,
        ObserveHit observeHit, ObserveHealth observeHealth, ObserveLife observeLife,
        void delegate(const ref GroundLoot, LootEvent) observeLoot = null, bool delegate() saveDeath = null,
        void delegate(uint, uint) observeLevel = null, void delegate(uint, uint) observePower = null)
    {
        synchronized (this)
        {
            unit.observe = observe;
            unit.hear = hear;
            unit.observeCreature = observeCreature;
            unit.observeHit = observeHit;
            unit.observeHealth = observeHealth;
            unit.observeLevel = observeLevel;
            unit.observePower = observePower;
            unit.observeLife = observeLife;
            unit.observeLoot = observeLoot;
            unit.saveDeath = saveDeath;
            if (!unit.health) observeLife(unit);
            updateVisibility(unit, MovementBatch.init);
        }
    }

    private void releaseOpponents(WorldUnit unit)
    {
        auto creatures = unit.location.world in creaturesByWorld;
        if (creatures)
            foreach (ref creature; *creatures)
                if (creature.opponentCharacter == unit.character.id)
                {
                    creature.opponentCharacter = 0;
                    creature.returningHome = true;
                }
    }

    // The test portal shares the Target Dummy's position in both copies.
    uint departAtPortal(WorldUnit unit, void delegate(CharacterLocation) save,
        void delegate(uint) removeVisible)
    {
        enum portal = CharacterLocation(3460, [145.397f, -881.608f, -417.391f], 0, 5966);
        synchronized (this)
        {
            if (unit.phase != WorldUnit.Phase.spawned || !unit.health || !unit.hasControl ||
                unit.location.world != portal.world || unit.location.zone != portal.zone ||
                distanceSquared(unit.location, portal) > 8 * 8 || MonoTime.currTime < unit.nextCast)
                return 0;
            foreach (ref creature; creaturesByWorld.get(portal.world, null))
                if (creature.opponentCharacter == unit.character.id) return 0;

            save(unit.location);
            foreach (id; unit.viewers.byKey) removeVisible(id);
            foreach (id; unit.visibleCreatures.byKey) removeVisible(id);
            foreach (id; unit.visibleLoot.byKey) removeVisible(id);
            leave(unit);
            return unit.health;
        }
    }

    void leave(WorldUnit unit)
    {
        synchronized (this)
        {
            auto current = unit.character.id in units;
            if (!current || *current !is unit)
                return;
            releaseOpponents(unit);
            foreach (other; units)
            {
                if (other.id in unit.viewers)
                {
                    other.viewers.remove(unit.id);
                    other.observe(PeerAction.disappeared, unit, MovementBatch.init, false);
                }
            }
            unit.observe = null;
            unit.observeLife = null;
            unit.observeLoot = null;
            unit.saveDeath = null;
            unit.visibleLoot = null;
            unit.hear = null;
            unit.observeCreature = null;
            unit.observeHit = null;
            unit.observeHealth = null;
            unit.observeLevel = null;
            unit.observePower = null;
            unit.visibleCreatures = null;
            unit.viewers = null;
            units.remove(unit.character.id);
        }
    }
}

unittest
{
    import std.math : isClose, sqrt;
    CreatureSpawn spawn;
    spawn.home = CharacterLocation(3460, [0f, 0f, 0f], 0);
    spawn.location = spawn.home;
    spawn.wanderRadius = 5;
    auto map = new LocalMap([spawn]);
    map.tick(1_000);
    auto leg = map.creaturesByWorld[3460][0];
    assert(leg.walking);
    auto distance = sqrt(LocalMap.distanceSquared(leg.home,
        CharacterLocation(3460, leg.destination, leg.location.yaw)));

    // A stationary observer starts just outside entry range along the walk.
    Character player;
    player.id = 1;
    player.location = leg.home;
    foreach (i; 0 .. 3)
        player.location.position[i] = cast(float)(leg.destination[i] * (128 + distance/4) / distance);
    auto unit = map.enter(player);
    PeerAction[] events;
    void observe(const ref CreatureSpawn c, PeerAction action)
    {
        events ~= action;
        if (action == PeerAction.appeared)
        {
            assert(c.walking && c.sampleTime < c.walkEnd);
            assert(isClose(c.location.position[0], leg.destination[0]/2, 0.01, 0.005));
            assert(isClose(c.location.position[2], leg.destination[2]/2, 0.01, 0.005));
        }
    }
    map.show(unit, (action, other, movement, reset) {}, (speaker, line) {}, &observe,
        (hit, showCast) {}, (id, health) {}, (player) {});
    assert(events.length == 0);
    map.tick((1_000 + leg.walkEnd) / 2);
    map.tick(leg.walkEnd);
    assert(events == [PeerAction.appeared, PeerAction.moved]);
    map.leave(unit);
    map.tick(leg.walkEnd + 2_000);
    assert(events.length == 2);
}

unittest
{
    // Disconnect and re-enter between two simulation ticks. The old fight
    // must not follow the character into its new visit, even with the same ID.
    CreatureSpawn spawn;
    spawn.home = CharacterLocation(3460, [0f, 0f, 0f], 0);
    spawn.location = spawn.home;
    spawn.meleeDamage = 25;
    spawn.health = spawn.maxHealth = 150;
    auto map = new LocalMap([spawn]);
    Character character;
    character.id = 1;
    character.option.classId = stalkerClass;
    character.location = CharacterLocation(3460, [0f, 0f, 5f], 0);
    auto unit = map.enter(character);
    unit.update(MapRequest(MapAction.ready), (loc) {});
    map.show(unit, (action, other, movement, reset) {}, (speaker, line) {},
        (ref const CreatureSpawn c, PeerAction action) {}, (hit, showCast) {}, (id, hp) {}, (player) {});
    CastRequest castRequest;
    castRequest.target = map.creaturesByWorld[3460][0].unitId;
    assert(map.castAbility(unit, castRequest, shredBase) == CastResult.ok);
    map.tick(100);
    map.tick(500);
    assert(map.creaturesByWorld[3460][0].location.position[2] > 0);
    map.leave(unit);
    auto next = map.enter(character);
    map.tick(600);
    map.tick(3_000);
    auto bot = map.creaturesByWorld[3460][0];
    assert(!bot.walking && !bot.returningHome && !bot.opponentCharacter);
    assert(bot.location == bot.home && bot.health == bot.maxHealth);
    assert(next.health == next.maxHealth);
}

unittest
{
    // Both deadlines advance even on an empty map. A delayed tick may cross both.
    CreatureSpawn spawn;
    spawn.maxHealth = 150;
    spawn.home = CharacterLocation(3460, [0f, 0f, 0f], 0);
    spawn.location = CharacterLocation(3460, [3f, 0f, 0f], 0);
    auto map = new LocalMap([spawn]);
    auto bot = &map.creaturesByWorld[3460][0];
    auto first = bot.unitId;
    bot.die(0);
    map.tick(3_999);
    assert(bot.life == CreatureSpawn.Life.corpse && bot.unitId == first);
    map.tick(4_000);
    assert(bot.life == CreatureSpawn.Life.absent);
    map.tick(9_999);
    assert(bot.life == CreatureSpawn.Life.absent);
    map.tick(10_000);
    assert(bot.life == CreatureSpawn.Life.alive && bot.unitId != first);
    assert(bot.health == 150 && bot.location == bot.home);
    auto second = bot.unitId;
    bot.health = 0;
    bot.die(10_000);
    map.tick(21_000);
    assert(bot.life == CreatureSpawn.Life.alive && bot.unitId != second && bot.health == 150);
}

unittest
{
    Character character;
    character.id = 7;
    auto map = new LocalMap(null);
    auto player = map.enter(character);
    LootEvent[] events;
    void appear(WorldUnit owner)
    {
        owner.update(MapRequest(MapAction.ready), (loc) {});
        map.show(owner, (a, u, m, r) {}, (u, l) {}, (ref const CreatureSpawn c, PeerAction a) {},
            (hit, showCast) {}, (id, hp) {}, (u) {},
            (ref const GroundLoot drop, LootEvent e) { events ~= e; });
    }
    appear(player);
    CreatureSpawn creature;
    creature.location = player.location;
    creature.loot = LootTemplate(8115, 100, 1);
    map.dropLoot(player, creature);
    auto original = map.nearbyLoot(player, 0, 0, true)[0];
    map.leave(player);
    player = map.enter(character);
    appear(player);
    auto pending = map.nearbyLoot(player, original.sourceId, original.lootId, false);
    assert(pending.length == 1 && pending[0].claimKey == original.claimKey);
    map.tick(59_999);
    assert(events == [LootEvent.appeared, LootEvent.appeared]);
    map.tick(60_000);
    assert(events[$-1] == LootEvent.disappeared && !player.visibleLoot.length && !map.drops.length);
}

unittest
{
    auto map = new LocalMap(null);
    Character character;
    character.id = 42;
    character.location = CharacterLocation(3460, [145f, -882f, -417f], 0, 5966);
    auto player = map.enter(character, 375);
    CharacterLocation saved;
    auto save = (CharacterLocation loc) { saved = loc; };
    void delegate(uint) removeVisible = (uint id) { assert(false, "Unexpected visible unit"); };
    assert(!map.departAtPortal(player, save, removeVisible)); // still loading
    player.update(MapRequest(MapAction.ready), save);
    player.update(MapRequest(MapAction.controlReceipt, player.controlTicket), save);
    player.currentLocation.position[2] += 10;
    assert(!map.departAtPortal(player, save, removeVisible)); // outside the pad
    player.currentLocation = character.location;
    player.currentLocation.zone++;
    assert(!map.departAtPortal(player, save, removeVisible));
    player.currentLocation = character.location;
    import std.exception : assertThrown;
    assertThrown(map.departAtPortal(player, (loc) { throw new Exception("save failed"); }, removeVisible));
    assert(map.enter(character) is null); // failed save keeps the source authoritative
    assert(map.departAtPortal(player, save, removeVisible) == 375);
    assert(saved == character.location);
    assert(map.enter(character) !is null);
}

unittest
{
    // Advance the caster's cooldown and the map clock independently to verify
    // that rejected inputs cannot spend power or delay its recovery.
    CreatureSpawn dummy;
    dummy.home = dummy.location = CharacterLocation(3460, [0f, 0f, -3f], 0);
    dummy.maxHealth = dummy.health = 200;
    dummy.trainingTarget = true;
    auto map = new LocalMap([dummy]);
    Character c;
    c.id = 1;
    c.option.classId = stalkerClass;
    c.location = CharacterLocation(3460, [0f, 0f, 0f], 0);
    auto player = map.enter(c);
    player.update(MapRequest(MapAction.ready), (loc) {});
    map.show(player, (action, other, movement, reset) {}, (speaker, line) {},
        (ref const CreatureSpawn npc, PeerAction action) {}, (hit, showCast) {}, (id, hp) {}, (unit) {});
    CastRequest request;
    assert(map.castAbility(player, request, impaleBase) == CastResult.ok && player.power == 65);
    assert(map.castAbility(player, request, impaleBase) == CastResult.cooldown && player.power == 65);
    player.nextCast = MonoTime.init;
    assert(map.castAbility(player, request, impaleBase) == CastResult.ok && player.power == 30);
    player.nextCast = MonoTime.init;
    assert(map.castAbility(player, request, impaleBase) == CastResult.lowSuitPower && player.power == 30);
    map.tick(1000);
    assert(map.castAbility(player, request, impaleBase) == CastResult.ok && player.power == 0);
    map.tick(100000);
    assert(player.power == maxSuitPower);
}
