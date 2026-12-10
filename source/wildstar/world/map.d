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

enum PeerAction { appeared, moved, disappeared, relocated, controlApplied, controlRemoved, innateApplied, innateRemoved, combatChanged, opponentChanged, gearChanged }
private struct TimedBuff
{
    InnateBuff buff;
    ulong expiresAt;
    uint absorption;
}

private alias ObserveBuff = void delegate(WorldUnit, InnateBuff, bool);
private alias ObserveLife = void delegate(WorldUnit);
private alias ObserveHit = void delegate(const ref CombatHit, bool showCast);
private alias ObserveHealth = void delegate(uint, uint);
private alias Observe = void delegate(PeerAction, WorldUnit, MovementBatch, bool);
private alias Hear = void delegate(WorldUnit, ChatLine);
private alias ObserveCreature = void delegate(const ref CreatureSpawn, PeerAction);

private alias ReportKill = LevelChange[] delegate(CreatureKill);
private struct Award
{
    ReportKill report;
    CreatureKill kill;
}

private struct ActiveCast
{
    immutable(Ability)* ability;
    CombatHit hit;
    ulong started, due;
    uint remaining, spent;
    ReportKill report;
    uint[] victims;
    bool attached;
    const(ulong)[] party;
}

/// One visit to the map. Only the owning session's worker dispatches requests to this unit.
final class WorldUnit
{
    const uint id;
    const Character character;
    private GearPower equipmentPower;
    GearPower gear() const @safe { return equipmentPower; }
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
    private void delegate(uint, uint, uint) observeLevel;
    private MonoTime nextCast;
    private uint power;
    private uint currentFocus = practiceFocus;
    private ulong nextFocusTick;
    uint focus() const pure @safe { return currentFocus; }
    private ActiveCast casting;
    private ActiveCast[] ongoing;
    private struct Charges
    {
        uint maximum, remaining, interval;
        ulong next;
    }
    private Charges[uint] recharges; // keyed by the client spell ID
    private void delegate(uint, uint) observeCharges;
    private TimedBuff[uint] timedBuffs;
    private ObserveBuff observeBuff;
    private uint procHits, incomingSwings;
    private ulong nextInjectionTick, injectionEnds;

    void showTimedBuffs(ObserveBuff observer)
    {
        foreach (ref active; timedBuffs)
        {
            if (active.expiresAt <= map.simulationTime) continue;
            auto remaining = active.buff;
            remaining.remainingMs = cast(uint)(active.expiresAt - map.simulationTime);
            observer(this, remaining, true);
        }
    }
    private ulong[uint] markedUntil;
    private InnateBuff buff;
    private ulong buffEnds, nextInnatePulse, nextSurgeRecovery, combatUntil;
    bool fighting() const @safe { return combatUntil != 0; }
    InnateBuff innateBuff() const @safe
    {
        InnateBuff result = buff;
        result.remainingMs = !buffEnds ? uint.max :
            cast(uint)(buffEnds > map.simulationTime ? buffEnds - map.simulationTime : 0);
        return result;
    }
    private CreatureSpawn artillery;
    private uint artilleryTarget;
    private ulong nextBotShot;
    private ReportKill botCredit;
    private MonoTime[uint] cooldowns;
    private uint rampageUses, actuatorStacks;
    private MonoTime rampageUntil;
    private ulong nextPowerTick;
    private void delegate(uint, uint, uint) observePower;
    uint resource() const @safe { return power; }
    private uint selectedCreature, selectedAlly, probeCast;
    bool seesPlayer(uint target) const @safe { return target == id || (target in viewers) !is null; }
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
        if (auto kit = kitFor(character.option.classId)) power = kit.initial;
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
                    probeCast = 0;
                    map.removeTimedBuff(this, 41334);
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
            if (focus < practiceFocus)
            {
                currentFocus = practiceFocus;
                nextFocusTick = 0;
                map.publishStat(this, 1, focus);
            }
            actuatorStacks = 0;
            ++grantTicket;
            hasMoved = false;
            lastTime = 0;
            observeLife(this);
            auto kit = kitFor(character.option.classId);
            if (kit !is null && power != kit.initial)
            {
                power = kit.initial;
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
    private uint lastEffect;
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

    private void dropLoot(WorldUnit killer, const ref CreatureSpawn creature, LootTemplate item)
    {
        import std.uuid : randomUUID;
        GroundLoot drop;
        drop.sourceId = allocateUnitId();
        drop.lootId = allocateUnitId();
        drop.characterId = killer.character.id;
        drop.claimKey = randomUUID().data;
        drop.location = creature.location;
        drop.item = item;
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

    WorldUnit enter(Character character, uint health = WorldUnit.maxHealth, GearPower gear = GearPower.init)
    {
        synchronized (this)
        {
            if (character.id in units)
                return null;
            auto unit = new WorldUnit(this, allocateUnitId(), character);
            enforce(health > 0 && health <= WorldUnit.maxHealth, "Invalid arrival health");
            if (!character.dead) unit.currentHealth = health;
            unit.equipmentPower = gear;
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
                if (unit.selectedAlly == other.id) unit.selectedAlly = 0;
                if (other.selectedAlly == unit.id) other.selectedAlly = 0;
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

        foreach (owner; units)
            if (owner.artillery.unitId && owner.location.world == unit.location.world)
                updateCreatureVisibility(unit, owner.artillery, false);
        if (unit.artillery.unitId && (batch.commands.length || revived))
        {
            unit.artillery.location = unit.location;
            unit.artillery.location.position[0] += 1;
            unit.artillery.sampleTime = simulationTime;
            refreshCreatureVisibility(unit.artillery, true);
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
        Award[] awards;
        scope (success) reportAwards(awards);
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
            foreach (unit; units)
            {
                if (unit.health && unit.phase == WorldUnit.Phase.spawned)
                {
                    if (unit.nextFocusTick && simulationTime >= unit.nextFocusTick)
                    {
                        auto ticks = 1 + (simulationTime - unit.nextFocusTick) / 1000;
                        unit.currentFocus = cast(uint)min(practiceFocus, unit.focus + 20 * ticks);
                        unit.nextFocusTick = unit.focus == practiceFocus ? 0 : unit.nextFocusTick + 1000 * ticks;
                        publishStat(unit, 1, unit.focus);
                    }
                    tickInnate(unit);
                    tickTimedBuffs(unit);
                    foreach (spell, ref pool; unit.recharges)
                    {
                        if (pool.remaining == pool.maximum || simulationTime < pool.next) continue;
                        auto count = cast(uint)min(pool.maximum - pool.remaining, 1 + (simulationTime - pool.next) / pool.interval);
                        pool.remaining += count;
                        pool.next += count * pool.interval;
                        if (unit.observeCharges) unit.observeCharges(spell, pool.remaining);
                    }
                    tickArtillery(unit, awards);
                    for (size_t i = unit.ongoing.length; i-- > 0;)
                    {
                        ref effect = unit.ongoing[i];
                        while (effect.ability && effect.due <= milliseconds)
                            resolvePulse(unit, effect, awards);
                        if (!effect.ability)
                        {
                            unit.ongoing[i] = unit.ongoing[$-1];
                            unit.ongoing.length--;
                        }
                    }
                }
                else if (!unit.health) clearCombatEffects(unit);
                if (!unit.casting.ability) continue;
                if (!unit.health || unit.phase != WorldUnit.Phase.spawned) cancelCast(unit);
                else
                {
                    if (unit.casting.ability.charged)
                    {
                        auto held = milliseconds - unit.casting.started;
                        uint stage = chargeStage(unit.casting.hit.spell, held);
                        if (stage > unit.casting.hit.chargeStage)
                        {
                            unit.casting.hit.chargeStage = stage;
                            broadcast(unit, unit.casting.hit);
                        }
                    }
                    while (unit.casting.ability && unit.casting.due <= milliseconds)
                        resolvePulse(unit, unit.casting, awards);
                }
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
                    if (creature.control.id)
                    {
                        if (creature.control.expiresAt > milliseconds) continue;
                        removeControl(creature);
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

    private void setOpponent(ref CreatureSpawn creature, ulong id)
    {
        if (creature.opponentCharacter == id) return;
        creature.opponentCharacter = id;
        creature.opponentUnit = id ? units[id].id : 0;
        publishCreatureEvent(creature, PeerAction.opponentChanged);
    }

    private void addThreat(ref CreatureSpawn creature, WorldUnit player, double amount, uint intimidateMs = 0)
    {
        if (!creature.meleeDamage || creature.returningHome || creature.life != CreatureSpawn.Life.alive) return;
        auto id = player.character.id;
        double score = creature.threat.get(id, 0) + amount;
        if (intimidateMs)
        {
            foreach (other; creature.threat) if (other > score) score = other;
            creature.intimidatedUntil = simulationTime + intimidateMs;
        }
        creature.threat[id] = score;
        if (!creature.opponentCharacter) creature.nextSwing = simulationTime + swingInterval;
        if (intimidateMs || !creature.opponentCharacter ||
            (creature.intimidatedUntil <= simulationTime && score > creature.threat.get(creature.opponentCharacter, 0)))
            setOpponent(creature, id);
    }

    private void selectOpponent(ref CreatureSpawn creature)
    {
        ulong best;
        double highest = -1;
        ulong[] stale;
        foreach (id, score; creature.threat)
        {
            auto player = units.get(id, null);
            if (!player || !player.health || player.phase != WorldUnit.Phase.spawned ||
                player.location.world != creature.home.world || player.location.zone != creature.home.zone ||
                distanceSquared(player.location, creature.home) > leashRadius * leashRadius ||
                abs(player.location.position[1] - creature.home.position[1]) >= meleeReach)
            {
                stale ~= id;
                continue;
            }
            if (score > highest || (score == highest && (id == creature.opponentCharacter ||
                (best != creature.opponentCharacter && id < best))))
            {
                highest = score;
                best = id;
            }
        }
        foreach (id; stale) creature.threat.remove(id);
        if (creature.intimidatedUntil > simulationTime && creature.opponentCharacter in creature.threat) return;
        creature.intimidatedUntil = 0;
        setOpponent(creature, best);
    }

    private bool returnHome(ref CreatureSpawn creature)
    {
        setOpponent(creature, 0);
        creature.intimidatedUntil = 0;
        creature.threat = null;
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
        selectOpponent(creature);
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
            setCombat(player, true);
            auto amount = creature.meleeDamage;
            if (41756 in player.timedBuffs && ++player.incomingSwings % 10 == 0)
                amount -= amount / 2; // local glance mitigation
            // Consume the earliest-expiring absorb first when two shields overlap.
            while (amount)
            {
                TimedBuff* shield;
                foreach (ref active; player.timedBuffs)
                    if (active.absorption && active.expiresAt > simulationTime &&
                        (!shield || active.expiresAt < shield.expiresAt)) shield = &active;
                if (!shield) break;
                auto absorbed = min(amount, shield.absorption);
                amount -= absorbed;
                shield.absorption -= absorbed;
                if (!shield.absorption) removeTimedBuff(player, shield.buff.spell);
            }
            auto damage = min(amount, player.health);
            if (damage == player.health && player.saveDeath !is null && !player.saveDeath())
                return changed; // retry the lethal swing after the next interval
            player.currentHealth -= damage;
            player.observeHealth(player.id, player.health);
            foreach (viewer; units)
                if (player.id in viewer.viewers)
                    viewer.observeHealth(player.id, player.health);
            if (!player.health)
            {
                if (player.casting.ability) cancelCast(player);
                clearCombatEffects(player);
                player.hasControl = false;
                player.onPlatform = false;
                player.motion[] = MovementCommand.init;
                player.selectedCreature = 0;
                releaseOpponents(player);
                player.observeLife(player);
                foreach (viewer; units)
                    if (player.id in viewer.viewers)
                        viewer.observeLife(player);
                return creature.opponentCharacter ? true : returnHome(creature);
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
        {
            player.selectedCreature = target in player.visibleCreatures ? target : 0;
            player.selectedAlly = target == player.id || target in player.viewers ? target : 0;
        }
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
        publishStat(player, kitFor(player.character.option.classId).resourceStat, player.power);
    }

    private void publishStat(WorldUnit player, uint stat, uint value)
    {
        foreach (viewer; units)
            if (viewer.observePower && (viewer is player || player.id in viewer.viewers))
                viewer.observePower(player.id, stat, value);
    }

    private static double forwardTo(CharacterLocation origin, CharacterLocation target)
    {
        return -sin(origin.yaw) * (target.position[0] - origin.position[0]) -
            cos(origin.yaw) * (target.position[2] - origin.position[2]);
    }

    private CastResult checkTarget(WorldUnit caster, const ref CreatureSpawn target, const ref Ability ability, CharacterLocation origin)
    {
        if (target.unitId !in caster.visibleCreatures) return CastResult.noTarget;
        if (target.life != CreatureSpawn.Life.alive) return CastResult.targetDead;
        if (!target.trainingTarget && !target.meleeDamage) return CastResult.friendly;
        if (target.returningHome) return CastResult.evading;
        if (target.meleeDamage && (caster.location.zone != target.home.zone ||
            distanceSquared(caster.location, target.home) > leashRadius * leashRadius))
            return CastResult.tooFar;
        auto range = ability.aim.range;
        if (distanceSquared(origin, target.location) > range * range) return CastResult.tooFar;
        if (ability.aim.arc == 360) return CastResult.ok;
        auto forward = forwardTo(origin, target.location);
        auto dx = target.location.position[0] - origin.position[0];
        auto dz = target.location.position[2] - origin.position[2];
        auto side = abs(cos(origin.yaw)*dx - sin(origin.yaw)*dz);
        auto width = ability.mechanic == Mechanic.gammaBeams ? 2.1 : ability.aim.beamWidth;
        if (forward < 0 || (side > width && (ability.aim.arc == 0 ||
            (ability.aim.arc < 180 && forward < sqrt(dx*dx + dz*dz) * cos(ability.aim.arc * PI / 360)))))
            return CastResult.facing;
        return CastResult.ok;
    }

    private void publishCreatureEvent(ref CreatureSpawn npc, PeerAction action)
    {
        foreach (viewer; units)
            if (npc.unitId in viewer.visibleCreatures) viewer.observeCreature(npc, action);
    }

    private void removeControl(ref CreatureSpawn npc)
    {
        if (!npc.control.id) return;
        publishCreatureEvent(npc, PeerAction.controlRemoved);
        npc.control = ControlEffect.init;
    }

    private CreatureKill defeated(ref CreatureSpawn target)
    {
        import std.uuid : randomUUID;
        bool wasWalking = target.walking;
        removeControl(target);
        setOpponent(target, 0);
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
            if (player.phase != WorldUnit.Phase.spawned || kitFor(player.character.option.classId) is null) return 0x17;
            if (!player.health) return 0x1b;
            if (player.casting.ability || MonoTime.currTime < player.nextCast) return 0x1e;
            foreach (ref c; creaturesByWorld.get(player.location.world, null))
                if (player.character.id in c.threat) return 0x1e;
            return 1;
        }
    }

    private CreatureSpawn*[] targetsFor(WorldUnit caster, const ref Ability ability, uint preferred, out CastResult miss, CharacterLocation origin)
    {
        CreatureSpawn*[] targets;
        miss = CastResult.noTarget;
        foreach (ref npc; creaturesByWorld.get(caster.location.world, null))
        {
            if (ability.mechanic == Mechanic.selectedMelee && npc.unitId != preferred) continue;
            auto result = checkTarget(caster, npc, ability, origin);
            if (result == CastResult.ok) targets ~= &npc;
            else if (npc.unitId == preferred) miss = result;
        }
        import std.algorithm : sort;
        targets.sort!((a,b) => a.unitId != b.unitId && (a.unitId == preferred ||
            (b.unitId != preferred && distanceSquared(origin, a.location) <
                distanceSquared(origin, b.location))));
        if (ability.mechanic != Mechanic.gammaBeams)
            targets = targets[0 .. min(targets.length, ability.aim.limit)];
        return targets;
    }

    private void broadcast(WorldUnit caster, CombatHit hit)
    {
        foreach (viewer; units)
        {
            bool seesCaster = hit.caster == caster.id ? viewer is caster || caster.id in viewer.viewers :
                (hit.caster in viewer.visibleCreatures) !is null;
            auto seen = hit;
            seen.impacts = null;
            foreach (impact; hit.impacts)
                if (impact.target == viewer.id || impact.target in viewer.viewers || impact.target in viewer.visibleCreatures)
                    seen.impacts ~= impact;
            if (!seesCaster && !seen.impacts.length) continue;
            if (seen.primary != caster.id && seen.primary != viewer.id && seen.primary !in viewer.viewers &&
                seen.primary !in viewer.visibleCreatures)
            {
                seen.primary = 0;
                seen.destination = seen.origin;
            }
            viewer.observeHit(seen, seesCaster);
        }
    }

    private void reportAwards(Award[] awards)
    {
        foreach (award; awards)
        {
            // A disconnected visit must not terminate the shared World clock.
            try { applyLevels(award.report(award.kill)); }
            catch (Exception e)
            {
                import std.stdio : stderr;
                stderr.writefln("Kill credit for unit %s failed: %s", award.kill.unitId, e.msg);
            }
        }
    }

    CastResult castAbility(WorldUnit caster, CastRequest request, uint base, ReportKill report = null,
        WorldUnit.ReportLocation saveBlink = null, const(ulong)[] party = null)
    {
        Award[] awards;
        scope (success) reportAwards(awards);
        synchronized (this)
        {
            if (caster.observeHit is null || caster.phase != WorldUnit.Phase.spawned) return CastResult.unknown;
            if (!caster.health) return CastResult.casterDead;
            auto ability = abilityFor(caster.character.option.classId, base, caster.level);
            if (!ability) return CastResult.invalidSlot;
            auto now = MonoTime.currTime;
            bool support = ability.support != Support.none;
            if (support)
            {
                if (!request.target) request.target = caster.selectedAlly;
            }
            else if (!request.target || request.target == caster.id) request.target = caster.selectedCreature;
            CastResult miss;
            bool leap = ability.mechanic == Mechanic.leap;
            if (ability.mechanic == Mechanic.summon && caster.artillery.unitId) ability = &artilleryBarrage;
            if (ability.mechanic == Mechanic.analyze)
            {
                if (caster.buff.spell != 38784) return CastResult.requiresStealth;
                foreach (id; caster.markedUntil.keys)
                    if (caster.markedUntil[id] <= simulationTime) caster.markedUntil.remove(id);
            }
            auto origin = leap ? blinkDestination(caster.location) : caster.location;
            bool injection = ability.mechanic == Mechanic.injection;
            WorldUnit[] allies;
            if (support)
            {
                allies = friendlyTargets(caster, *ability, request.target, party, miss);
                if (!allies.length) return miss;
            }
            auto targets = injection || support ? null : targetsFor(caster, *ability, request.target, miss, origin);
            if (!targets.length && !support && !injection && !leap && ability.mechanic != Mechanic.blink && ability.mechanic != Mechanic.summon &&
                ability.mechanic != Mechanic.fissure && ability.mechanic != Mechanic.whirlwind) return miss;
            bool combo = ability.mechanic == Mechanic.rampage && caster.rampageUses && now < caster.rampageUntil;
            if (caster.casting.ability || now < caster.nextCast ||
                (!combo && now < caster.cooldowns.get(base, MonoTime.init)))
                return CastResult.cooldown;
            uint cost = ability.powerChange < 0 ? -ability.powerChange : 0;
            bool waived = ability.powerWaiverBuff && caster.buff.spell == ability.powerWaiverBuff;
            if (caster.power < cost || (!waived && caster.power < ability.minimumPower))
                return caster.character.option.classId == stalkerClass ? CastResult.lowSuitPower : CastResult.lowClassPower;
            if (ability.requiredBuff)
            {
                auto ready = ability.requiredBuff in caster.timedBuffs;
                if (!ready || ready.expiresAt <= simulationTime) return CastResult.prerequisite;
            }
            if (ability.mechanic == Mechanic.psiFinisher || ability.support == Support.reverie) cost = caster.power;
            if (caster.focus < ability.focusCost) return CastResult.lowFocus;

            if (ability.charges)
            {
                ref pool = caster.recharges.require(ability.spell,
                    WorldUnit.Charges(ability.charges, ability.charges, ability.rechargeMs));
                if (!pool.remaining) return CastResult.cooldown;
                if (pool.remaining == pool.maximum) pool.next = simulationTime + pool.interval;
                --pool.remaining;
                if (caster.observeCharges) caster.observeCharges(ability.spell, pool.remaining);
            }
            if ((leap || ability.mechanic == Mechanic.blink) && saveBlink !is null)
                saveBlink(blinkDestination(caster.location));
            if (ability.requiredBuff) removeTimedBuff(caster, ability.requiredBuff);
            bool fromStealth = caster.buff.spell == 38784;
            if (fromStealth && ability.mechanic != Mechanic.analyze) removeInnate(caster);
            uint cooldown = ability.time.cooldownMs;
            if (cooldown) caster.cooldowns[base] = now + cooldown.msecs;
            if (ability.mechanic == Mechanic.rampage)
            {
                if (now >= caster.rampageUntil) caster.rampageUses = 0;
                caster.rampageUntil = now + 4.seconds;
                if (++caster.rampageUses < 4) cooldown = 0;
                else caster.rampageUses = 0;
            }
            caster.nextCast = now + ability.time.globalMs.msecs;
            if (++lastCast == 0) ++lastCast;
            CombatHit hit;
            hit.id = lastCast;
            hit.caster = caster.id;
            hit.spell = ability.spell;
            if (caster.buff.spell == 47439)
            {
                uint alternate;
                switch (ability.spell)
                {
                    case 43468: alternate = 76002; break;
                    case 34718: alternate = 34719; break;
                    case 39092: alternate = 39327; break;
                    case 39132: alternate = 39133; break;
                    case 38507: alternate = 52707; break;
                    case 34756: alternate = 79171; break;
                    default: break;
                }
                if (alternate && caster.power >= 25)
                {
                    hit.spell = alternate;
                    caster.power -= 25;
                    caster.nextSurgeRecovery = simulationTime + 1000;
                    publishPower(caster);
                    if (caster.power < 25) removeInnate(caster);
                }
            }
            hit.cooldown = cooldown ? cooldown : ability.time.globalMs;
            hit.origin = caster.location;
            hit.request = request;
            hit.primary = targets.length ? targets[0].unitId : caster.id;
            hit.destination = targets.length ? targets[0].location : hit.origin;
            hit.telegraph = ability.aim.telegraph;
            hit.school = ability.school;
            if (support)
            {
                hit.beneficial = true;
                hit.primary = allies[0].id;
                hit.destination = allies[0].location;
            }
            if (ability.mechanic == Mechanic.barrage)
            {
                hit.origin = caster.artillery.location;
                hit.controller = caster.id;
                hit.caster = caster.artillery.unitId;
            }
            hit.begin = true;
            if (injection)
            {
                hit.buffCast = hit.finish = true;
                broadcast(caster, hit);
                applyTimedBuff(caster, caster, 41756, 178513, 10000, 219477, hit.id);
                caster.nextInjectionTick = simulationTime + 1000;
                caster.injectionEnds = simulationTime + 10000;
                foreach (id; party)
                {
                    auto ally = units.get(id, null);
                    if (ally && ally !is caster && ally.phase == WorldUnit.Phase.spawned && ally.health &&
                        ally.location.world == origin.world && ally.location.zone == origin.zone &&
                        distanceSquared(origin, ally.location) <= ability.aim.range * ability.aim.range)
                        applyTimedBuff(caster, ally, 41756, 178513, 10000, 219477);
                }
                return CastResult.ok;
            }
            if (ability.spell == 41275)
                applyTimedBuff(caster, caster, 70333, 178272, 6000);
            if (ability.spell == 39366 && fromStealth)
                grantAbsorption(caster, caster, 63796, 160455, 5000, caster.level * 6);
            if (ability.mechanic == Mechanic.whirlwind)
                applyTimedBuff(caster, caster, 79695, 210042, 2500);
            auto delay = ability.mechanic == Mechanic.chargedShot ? (hit.spell == 34719 ? 7100 : 8200) : ability.time.delayMs;
            if (hit.spell == 39133) delay = 7500;
            if (ability.charged) hit.chargeStage = 1;
            caster.casting = ActiveCast(ability, hit, simulationTime, simulationTime + delay, ability.time.pulses, cost, report);
            if (support)
            {
                caster.casting.party = party;
                if (ability.support == Support.probes)
                    foreach (ally; allies)
                    {
                        caster.casting.victims ~= ally.id;
                        ally.probeCast = hit.id;
                        applyTimedBuff(caster, ally, 41334, 92704, 12000);
                    }
                caster.currentFocus -= ability.focusCost;
                if (!caster.nextFocusTick) caster.nextFocusTick = simulationTime + 1000;
                publishStat(caster, 1, caster.focus);
                if (cost)
                {
                    caster.power -= cost;
                    publishPower(caster);
                }
            }
            if (delay)
            {
                broadcast(caster, hit);
                caster.casting.hit.begin = false;
            }
            else resolvePulse(caster, caster.casting, awards);
            if (leap) relocate(caster, origin);
            if (ability.support == Support.probes || ability.spell == 32351 || ability.mechanic == Mechanic.blade || leap || ability.mechanic == Mechanic.fissure ||
                ability.mechanic == Mechanic.barrage)
            {
                if (leap) caster.casting.hit.origin = origin;
                caster.ongoing ~= caster.casting;
                caster.casting = ActiveCast.init;
            }
            return CastResult.ok;
        }
    }

    private void cancelCast(WorldUnit caster)
    {
        auto hit = caster.casting.hit;
        if (caster.casting.ability.mechanic == Mechanic.whirlwind) removeTimedBuff(caster, 79695);
        hit.begin = hit.resolve = false;
        hit.finish = true;
        hit.cooldown = 0;
        caster.casting = ActiveCast.init;
        broadcast(caster, hit);
    }

    void stopCast(WorldUnit caster, uint id, bool cancelled)
    {
        Award[] awards;
        scope (success) reportAwards(awards);
        synchronized (this)
        {
            if (!caster.casting.ability || caster.casting.hit.id != id) return;
            if (!cancelled && caster.casting.ability.charged && caster.health)
                resolvePulse(caster, caster.casting, awards);
            else cancelCast(caster);
        }
    }

    void releaseCharge(WorldUnit caster, uint base)
    {
        uint id;
        synchronized (this)
        {
            if (!caster.casting.ability || caster.casting.ability.base != base ||
                !caster.casting.ability.charged) return;
            id = caster.casting.hit.id;
        }
        stopCast(caster, id, false);
    }

    private static CharacterLocation blinkDestination(CharacterLocation origin)
    {
        origin.position[0] -= 20 * sin(origin.yaw);
        origin.position[2] -= 20 * cos(origin.yaw);
        return origin;
    }

    private static uint chargeStage(uint spell, ulong held)
    {
        if (spell == 39132 || spell == 39133)
        {
            uint step = spell == 39133 ? 650 : 1300;
            return held >= step * 2 ? 3 : held >= step ? 2 : 1;
        }
        if (spell == 34719) return held >= 1400 ? 3 : held >= 600 ? 2 : 1;
        return held >= 2400 ? 3 : held >= 1000 ? 2 : 1;
    }

    private uint damageFor(WorldUnit caster, const ref CreatureSpawn target, const ref ActiveCast active,
        ref uint[3] beamTargets)
    {
        auto ability = active.ability;
        auto dx = target.location.position[0] - caster.location.position[0];
        auto dz = target.location.position[2] - caster.location.position[2];
        auto lateral = dx*cos(caster.location.yaw) - dz*sin(caster.location.yaw);
        double damage = active.hit.spell == 76002 ? 13.69 : ability.amountPerLevel;
        double assault = active.hit.spell == 76002 ? 0.2566 : ability.assaultRatio;
        double support = ability.supportRatio;
        final switch (ability.mechanic)
        {
            case Mechanic.rearBonus:
                if (forwardTo(target.location, caster.location) < 0)
                {
                    damage = 34.573;
                    assault = 0.7942;
                }
                break;
            case Mechanic.psiFinisher:
                immutable double[5] values = [13.85, 27.69, 41.54, 55.39, 69.23];
                immutable double[5] ratios = [0.2595, 0.5195, 0.7788, 1.038, 1.298];
                damage = values[active.spent - 1];
                assault = ratios[active.spent - 1];
                break;
            case Mechanic.chargedShot:
                auto elapsed = simulationTime - active.started;
                auto stage = chargeStage(active.hit.spell, elapsed);
                assault = stage == 3 ? 1.1206 : stage == 2 ? 0.5604 : 0.2428;
                damage = stage == 3 ? 59.78 : stage == 2 ? 29.90 : 12.95;
                break;
            case Mechanic.generatorBeam:
                assault = abs(lateral) <= 2.5 ? 0.3493 : abs(lateral) <= 4 ? 0.2898 : 0.2342;
                damage = abs(lateral) <= 2.5 ? 11.07 : abs(lateral) <= 4 ? 9.18 : 7.42;
                break;
            case Mechanic.gammaBeams:
                uint beams;
                foreach (i, ref count; beamTargets)
                    if (count < ability.aim.limit && abs(lateral - (cast(int)i-1)*1.2) <= 0.9)
                    {
                        ++count;
                        ++beams;
                    }
                if (!beams) return 0;
                damage *= beams;
                assault *= beams;
                break;
            case Mechanic.ignite:
                if (active.hit.spell == 79171)
                {
                    damage = active.remaining == 1 ? 26.01 : 5.29;
                    assault = active.remaining == 1 ? 0.4878 : 0.0993;
                }
                else if (active.remaining == 1)
                {
                    damage = 12.18;
                    assault = 0.2286;
                }
                break;
            case Mechanic.summon: case Mechanic.analyze: return 0;
            case Mechanic.leap: case Mechanic.blade: case Mechanic.fissure:
            case Mechanic.botShot: case Mechanic.barrage: break;
            case Mechanic.selectedMelee: return cast(uint)ceil(shredDamage + assault * caster.gear.assault);
            case Mechanic.actuatorStacks:
            case Mechanic.spendPerPulse:
            case Mechanic.blink:
            case Mechanic.rampage:
            case Mechanic.whirlwind: case Mechanic.reap: case Mechanic.punish:
            case Mechanic.injection: case Mechanic.flameBurst: case Mechanic.atomize:
            case Mechanic.ordinary: break;
        }
        if (ability.spell == 32351 && active.remaining < ability.time.pulses)
        {
            damage = 0.67;
            support = 0.0213;
        }
        damage = caster.level * damage + assault * caster.gear.assault + support * caster.gear.support;
        if (caster.buff.spell == 42908) damage *= 1.2;
        return cast(uint)ceil(damage);
    }

    private WorldUnit[] friendlyTargets(WorldUnit caster, const ref Ability ability, uint preferred,
        const(ulong)[] party, out CastResult miss)
    {
        import std.algorithm : canFind, sort;
        auto single = ability.support == Support.targetedHeal || ability.support == Support.targetedArmor;
        if (!preferred) preferred = caster.id;
        miss = CastResult.noTarget;
        WorldUnit[] targets;
        foreach (ally; units)
        {
            if (single && ally.id != preferred) continue;
            if (ally.phase != WorldUnit.Phase.spawned || ally.location.zone != caster.location.zone ||
                ally.location.world != caster.location.world || (ally !is caster && ally.id !in caster.viewers)) continue;
            bool grouped = party.canFind(ally.character.id);
            if (ally !is caster && (ability.support == Support.reverie ? !grouped :
                !grouped && ally.character.option.faction != caster.character.option.faction)) continue;
            if (!ally.health)
            {
                if (single) miss = CastResult.targetDead;
                continue;
            }
            if (distanceSquared(caster.location, ally.location) > ability.aim.range * ability.aim.range)
            {
                if (single) miss = CastResult.tooFar;
                continue;
            }
            if (ability.aim.arc == 180 && forwardTo(caster.location, ally.location) < 0) continue;
            targets ~= ally;
        }
        bool includeSelf = ability.support != Support.runic;
        targets.sort!((a,b) => a !is b && ((includeSelf && a is caster) ||
            ((!includeSelf || b !is caster) && (a.health < b.health || (a.health == b.health && a.id < b.id)))));
        return targets[0 .. min(targets.length, ability.aim.limit)];
    }

    private void grantAbsorption(WorldUnit caster, WorldUnit ally, uint spell, uint effect, uint duration, uint amount)
    {
        applyTimedBuff(caster, ally, spell, effect, duration);
        ally.timedBuffs[spell].absorption = amount;
    }

    private void resolveSupport(WorldUnit caster, ref ActiveCast state)
    {
        import std.algorithm : canFind;
        auto ability = state.ability;
        auto hit = state.hit;
        hit.origin = caster.location;
        hit.resolve = true;
        hit.chargeStage = 0;
        CastResult miss;
        WorldUnit[] targets;
        if (ability.support == Support.probes)
        {
            foreach (ally; units)
                if (ally.probeCast == hit.id && state.victims.canFind(ally.id) && ally.health && ally.phase == WorldUnit.Phase.spawned &&
                    ally.location.world == caster.location.world && ally.location.zone == caster.location.zone)
                    targets ~= ally;
        }
        else targets = friendlyTargets(caster, *ability, hit.request.target, state.party, miss);
        double scale = ability.amountPerLevel;
        double support = ability.supportRatio;
        if (ability.support == Support.reverie)
        {
            immutable float[5] levels = [7.94f, 18.52f, 29.10f, 39.68f, 52.91f];
            immutable double[5] ratios = [0.149, 0.347, 0.546, 0.744, 0.992];
            scale = levels[state.spent - 1];
            support = ratios[state.spent - 1];
        }
        if (ability.support == Support.vitality)
        {
            immutable float[3] levels = [14.41f, 25.22f, 36.03f];
            immutable double[3] ratios = [0.27, 0.473, 0.676];
            auto index = chargeStage(hit.spell, simulationTime - state.started) - 1;
            scale = levels[index];
            support = ratios[index];
        }
        if (ability.support == Support.runic)
        {
            if (hit.spell == 52707)
            {
                scale = 15.75;
                support = 0.2953;
            }
            if (hit.origin.position == state.hit.origin.position)
            {
                scale *= 1.15;
                support *= 1.15;
            }
        }
        if (hit.spell == 39327)
        {
            scale = 77.49;
            support = 1.453;
        }
        uint amount = cast(uint)ceil(scale * caster.level + support * caster.gear.support);
        foreach (ally; targets)
        {
            Impact impact = Impact(ally.id, 0, ally.health, ally.location);
            if (ability.support == Support.targetedArmor)
            {
                grantAbsorption(caster, ally, 32823, 62024, 10000, amount);
                applyTimedBuff(caster, ally, 76766, 199192, 5000);
            }
            else if (ability.support == Support.runes)
            {
                removeTimedBuff(ally, hit.spell == 39327 ? 78708 : 78721);
                grantAbsorption(caster, ally, hit.spell == 39327 ? 78721 : 78708,
                    hit.spell == 39327 ? 206334 : 206315, 10000, amount);
            }
            else
            {
                impact.healing = min(amount, ally.maxHealth - ally.health);
                impact.overheal = amount - impact.healing;
                ally.currentHealth += impact.healing;
                impact.health = ally.health;
                if (impact.healing)
                    foreach (ref mob; creaturesByWorld.get(ally.location.world, null))
                        if (ally.character.id in mob.threat)
                        {
                            addThreat(mob, caster, impact.healing * 0.5);
                            setCombat(caster, true);
                        }
            }
            hit.impacts ~= impact;
        }
        if (targets.length && ability.powerChange > 0)
        {
            if (ability.support == Support.emission) caster.actuatorStacks = (caster.actuatorStacks + 1) % 3;
            if (ability.support != Support.emission || !caster.actuatorStacks) restorePower(caster, ability.powerChange);
        }
        hit.finish = state.remaining == 1;
        broadcast(caster, hit);
        if (hit.finish) state = ActiveCast.init;
        else
        {
            state.hit.begin = false;
            state.hit.origin = caster.location;
            --state.remaining;
            state.due += ability.time.intervalMs;
        }
    }

    private void resolvePulse(WorldUnit caster, ref ActiveCast state, ref Award[] awards)
    {
        if (state.ability.support != Support.none)
        {
            resolveSupport(caster, state);
            return;
        }
        auto active = state;
        auto ability = active.ability;
        auto kit = kitFor(caster.character.option.classId);
        auto hit = active.hit;
        if (ability.mechanic != Mechanic.fissure && ability.mechanic != Mechanic.leap &&
            ability.mechanic != Mechanic.botShot && ability.mechanic != Mechanic.barrage)
            hit.origin = caster.location;
        hit.resolve = true;
        hit.time = simulationTime;
        CastResult miss;
        CreatureSpawn*[] targets;
        if (active.attached)
        {
            if (!active.victims.length)
            {
                hit.finish = true;
                broadcast(caster, hit);
                state = ActiveCast.init;
                return;
            }
            import std.algorithm : canFind;
            foreach (ref npc; creaturesByWorld.get(caster.location.world, null))
                if (npc.life == CreatureSpawn.Life.alive && !npc.returningHome &&
                    npc.location.zone == caster.location.zone && active.victims.canFind(npc.unitId))
                    targets ~= &npc;
        }
        else targets = targetsFor(caster, *ability, hit.request.target, miss, hit.origin);
        if (ability.mechanic == Mechanic.botShot && (targets.length == 0 || targets[0].unitId != hit.request.target))
            targets = null;
        if (ability.mechanic == Mechanic.ignite && !active.attached)
        {
            ActiveCast burn = active;
            burn.hit.begin = false;
            burn.attached = true;
            foreach (target; targets) burn.victims ~= target.unitId;
            burn.remaining = 8;
            burn.due += 1000;
            if (burn.victims.length)
            {
                import std.algorithm : canFind;
                foreach (ref effect; caster.ongoing)
                    if (effect.attached && effect.ability is ability)
                    {
                        uint[] retained;
                        foreach (id; effect.victims)
                            if (!burn.victims.canFind(id)) retained ~= id;
                        effect.victims = retained;
                    }
                caster.ongoing ~= burn;
            }
            else { hit.finish = true; broadcast(caster, hit); }
            state = ActiveCast.init;
            return;
        }
        if (ability.mechanic == Mechanic.summon)
        {
            summonArtillery(caster, active.report);
            targets = null;
        }
        if (ability.mechanic == Mechanic.chargedShot)
        {
            auto held = simulationTime - active.started;
            auto stage = chargeStage(hit.spell, held);
            hit.cooldown = stage == 3 ? 10000 : stage == 2 ? 4000 : 0;
            caster.cooldowns[ability.base] = MonoTime.currTime + hit.cooldown.msecs;
            hit.chargeStage = 0;
        }
        bool first = active.remaining == ability.time.pulses;
        bool last = active.remaining == 1;
        // Electrocute consumes volatility on each successful pulse.
        uint cost = first || ability.mechanic == Mechanic.spendPerPulse ? active.spent : 0;
        if (caster.power < cost)
        {
            cancelCast(caster);
            return;
        }
        auto before = caster.power;
        uint[3] beamTargets;
        foreach (target; targets)
        {
            uint raw = damageFor(caster, *target, active, beamTargets);
            if (!raw && ability.mechanic != Mechanic.blink && ability.mechanic != Mechanic.analyze) continue;
            if (ability.mechanic == Mechanic.analyze) caster.markedUntil[target.unitId] = simulationTime + 8000;
            if (ability.mechanic == Mechanic.fissure) target.exposedUntil = simulationTime + 8000;
            if (simulationTime < caster.markedUntil.get(target.unitId, 0))
                raw = cast(uint)ceil(raw * 1.2);
            if (simulationTime < target.exposedUntil) raw = cast(uint)ceil(raw * 1.1);
            // Predictable practice rolls until gear-derived combat ratings are loaded.
            bool critical, multi;
            if (raw && hit.caster == caster.id &&
                ((kit.classId == PlayerClass.medic && abilityFor(kit.classId, 25692, caster.level)) ||
                 (kit.classId == PlayerClass.spellslinger && abilityFor(kit.classId, 30666, caster.level))))
            {
                if (++caster.procHits % 4 == 0)
                {
                    critical = kit.classId == PlayerClass.spellslinger;
                    multi = !critical;
                }
            }
            if (critical) raw += (raw + 1) / 2;
            auto available = target.meleeDamage ? target.health : target.health - 1;
            auto dealt = min(available, raw);
            target.health -= dealt;
            uint extra;
            if (multi && available > dealt)
            {
                auto severity = 41756 in caster.timedBuffs ? 40 : 30;
                extra = min(available - dealt, (raw * severity + 99) / 100);
                target.health -= extra;
            }
            hit.impacts ~= Impact(target.unitId, dealt, target.health, target.location,
                critical: critical, multiDamage: extra);
            if (critical) applyTimedBuff(caster, caster, 69706, 175759, 5000);
            if (extra) applyTimedBuff(caster, caster, 54913, 130891, 5000);
            if (!target.health)
            {
                if (caster.markedUntil.get(target.unitId, 0) > simulationTime)
                {
                    caster.markedUntil.remove(target.unitId);
                    caster.cooldowns.remove(23183);
                    hit.resetCooldown = 38803;
                }
                auto kill = defeated(*target);
                if (active.report !is null) awards ~= Award(active.report, kill);
            }
            else
            {
                if (ability.disableMs && first)
                {
                    if (target.walking)
                    {
                        target.sampleWalk(simulationTime);
                        target.walkEnd = 0;
                        refreshCreatureVisibility(*target, true);
                    }
                    if (simulationTime + ability.disableMs >= target.control.expiresAt)
                    {
                        removeControl(*target);
                        if (++lastEffect == 0) ++lastEffect;
                        target.control = ControlEffect(hit.id, lastEffect, ability.controlEffect,
                            ability.controlState, simulationTime + ability.disableMs);
                        hit.impacts[$-1].control = target.control;
                    }
                }
                if (target.meleeDamage)
                    addThreat(*target, caster, (dealt + extra) * ability.threatMultiplier *
                        (70333 in caster.timedBuffs ? 1.01 : 1), first ? ability.intimidateMs : 0);
                else if (target.trainingTarget) target.recoverAt = MonoTime.currTime + 5.seconds;
            }
        }
        if (hit.impacts.length)
        {
            setCombat(caster, true);
            if (caster.artillery.unitId && ability.mechanic != Mechanic.botShot && ability.mechanic != Mechanic.barrage)
                caster.artilleryTarget = hit.impacts[0].target;
            hit.primary = hit.impacts[0].target;
            hit.destination = hit.impacts[0].destination;
            caster.power -= cost;
            bool gain = ability.powerChange > 0 && (last || ability.powerPerHit);
            if (ability.mechanic == Mechanic.actuatorStacks)
            {
                caster.actuatorStacks = (caster.actuatorStacks + 1) % 3;
                gain = caster.actuatorStacks == 0;
            }
            if (ability.mechanic == Mechanic.punish && caster.power >= 35) gain = false;
            if (gain) caster.power = min(kit.maximum, caster.power + cast(uint)ability.powerChange);
            if (cost && kit.classId == stalkerClass && !caster.nextPowerTick)
                caster.nextPowerTick = simulationTime + 1000;
        }
        hit.finish = last;
        broadcast(caster, hit);
        foreach (target; targets)
            if (first && target.control.castId == hit.id) publishCreatureEvent(*target, PeerAction.controlApplied);
        if (caster.power != before) publishPower(caster);
        foreach (target; targets)
            if (!target.health) foreach (item; target.loot) dropLoot(caster, *target, item);
        if (ability.mechanic == Mechanic.blink) relocate(caster, blinkDestination(hit.origin));
        if (last) state = ActiveCast.init;
        else
        {
            state.hit.begin = false;
            if (ability.spell == 32351 && first)
            {
                state.attached = true;
                foreach (impact; hit.impacts) state.victims ~= impact.target;
            }
            --state.remaining;
            state.due += active.attached ? 1000 : ability.time.intervalMs;
        }
    }

    private void relocate(WorldUnit caster, CharacterLocation destination)
    {
        caster.currentLocation = destination;
        ++caster.grantTicket;
        caster.hasControl = caster.hasMoved = false;
        caster.lastTime = 0;
        caster.motion = typeof(caster.motion).init;
        caster.observe(PeerAction.relocated, caster, MovementBatch.init, true);
        foreach (viewer; units)
            if (caster.id in viewer.viewers) viewer.observe(PeerAction.relocated, caster, MovementBatch.init, true);
        updateVisibility(caster, MovementBatch.init);
    }

    private void summonArtillery(WorldUnit owner, ReportKill report)
    {
        auto pet = &owner.artillery;
        pet.unitId = allocateUnitId();
        pet.ownerUnitId = owner.id;
        pet.creatureId = 42683;
        pet.displayId = 27748;
        pet.health = pet.maxHealth = 100;
        pet.level = owner.level;
        pet.faction = owner.character.option.faction;
        pet.location = owner.location;
        pet.location.position[0] += 1;
        owner.botCredit = report;
        owner.nextBotShot = simulationTime + 2000;
        refreshCreatureVisibility(*pet, false);
    }

    private void tickArtillery(WorldUnit owner, ref Award[] awards)
    {
        if (!owner.artillery.unitId || simulationTime < owner.nextBotShot) return;
        owner.nextBotShot = simulationTime + 2000;
        auto target = owner.selectedCreature ? owner.selectedCreature : owner.artilleryTarget;
        if (!target || target !in owner.visibleCreatures) return;
        CastResult miss;
        auto foes = targetsFor(owner, artilleryShot, target, miss, owner.artillery.location);
        if (!foes.length || foes[0].unitId != target) return;
        CombatHit hit;
        hit.id = ++lastCast;
        hit.caster = owner.artillery.unitId;
        hit.origin = owner.artillery.location;
        hit.spell = artilleryShot.spell;
        hit.school = artilleryShot.school;
        hit.begin = true;
        hit.primary = hit.request.target = target;
        hit.destination = foes[0].location;
        auto shot = ActiveCast(&artilleryShot, hit, simulationTime, simulationTime, 1, 0, owner.botCredit);
        resolvePulse(owner, shot, awards);
    }

    private void clearCombatEffects(WorldUnit owner)
    {
        foreach (spell; owner.timedBuffs.keys) removeTimedBuff(owner, spell);
        owner.procHits = owner.incomingSwings = 0;
        owner.nextInjectionTick = 0;
        owner.probeCast = 0;
        foreach (ref active; owner.ongoing)
            if (active.ability && active.ability.support == Support.probes)
                foreach (ally; units)
                    if (ally.probeCast == active.hit.id)
                    {
                        ally.probeCast = 0;
                        removeTimedBuff(ally, 41334);
                    }
        owner.ongoing = null;
        removeInnate(owner);
        owner.nextSurgeRecovery = 0;
        setCombat(owner, false);
        owner.markedUntil = null;
        if (owner.artillery.unitId)
        {
            owner.artillery.life = CreatureSpawn.Life.absent;
            refreshCreatureVisibility(owner.artillery, false);
            owner.artillery = CreatureSpawn.init;
            owner.artilleryTarget = 0;
            owner.botCredit = null;
        }
    }

    void updateGear(WorldUnit player, GearPower power)
    {
        synchronized (this)
        {
            if (player.equipmentPower == power) return;
            player.equipmentPower = power;
            notifyState(player, PeerAction.gearChanged);
        }
    }

    private void notifyState(WorldUnit player, PeerAction event)
    {
        foreach (viewer; units)
            if (viewer.observe !is null && (viewer is player || player.id in viewer.viewers))
                viewer.observe(event, player, MovementBatch.init, false);
    }

    private void publishBuff(WorldUnit target, InnateBuff buff, bool applied)
    {
        foreach (viewer; units)
            if (viewer.observeBuff && (viewer is target || target.id in viewer.viewers))
                viewer.observeBuff(target, buff, applied);
    }

    private void removeTimedBuff(WorldUnit target, uint spell)
    {
        auto active = spell in target.timedBuffs;
        if (!active) return;
        publishBuff(target, active.buff, false);
        target.timedBuffs.remove(spell);
    }

    private void applyTimedBuff(WorldUnit caster, WorldUnit target, uint spell, uint effect,
        uint duration, uint secondEffect = 0, uint castId = 0)
    {
        removeTimedBuff(target, spell);
        if (!castId) castId = ++lastCast;
        auto buff = InnateBuff(castId, ++lastEffect, spell, effect, duration, caster.id);
        if (secondEffect)
        {
            buff.secondEffectId = ++lastEffect;
            buff.secondEffect = secondEffect;
        }
        target.timedBuffs[spell] = TimedBuff(buff, simulationTime + duration);
        publishBuff(target, buff, true);
    }

    private void tickTimedBuffs(WorldUnit player)
    {
        if (player.nextInjectionTick && simulationTime >= player.nextInjectionTick)
        {
            auto through = min(simulationTime, player.injectionEnds);
            auto ticks = cast(uint)(1 + (through - player.nextInjectionTick) / 1000);
            restorePower(player, ticks * 5);
            player.nextInjectionTick += ticks * 1000;
            if (player.nextInjectionTick > player.injectionEnds) player.nextInjectionTick = 0;
        }
        uint[] expired;
        foreach (spell, ref active; player.timedBuffs)
            if (active.expiresAt <= simulationTime) expired ~= spell;
        foreach (spell; expired) removeTimedBuff(player, spell);
    }

    private void removeInnate(WorldUnit player)
    {
        if (!player.buff.castId) return;
        notifyState(player, PeerAction.innateRemoved);
        player.buff = InnateBuff.init;
        player.buffEnds = player.nextInnatePulse = 0;
    }

    private void setCombat(WorldUnit player, bool fighting)
    {
        auto changed = player.fighting != fighting;
        player.combatUntil = fighting ? simulationTime + 5000 : 0;
        if (changed) notifyState(player, PeerAction.combatChanged);
    }

    private void restorePower(WorldUnit player, uint amount)
    {
        auto value = min(kitFor(player.character.option.classId).maximum, player.power + amount);
        if (player.power == value) return;
        player.power = value;
        publishPower(player);
    }

    private void tickInnate(WorldUnit player)
    {
        if (player.fighting && simulationTime >= player.combatUntil)
            setCombat(player, false);
        if (player.nextInnatePulse && simulationTime >= player.nextInnatePulse)
        {
            auto through = min(simulationTime, player.buffEnds);
            uint ticks = cast(uint)(1 + (through - player.nextInnatePulse) / 1000);
            restorePower(player, ticks * kitFor(player.character.option.classId).innate.powerPerSecond);
            player.nextInnatePulse += ticks * 1000;
        }
        if (player.buffEnds && simulationTime >= player.buffEnds) removeInnate(player);
        if (player.nextSurgeRecovery && simulationTime >= player.nextSurgeRecovery)
        {
            auto ticks = 1 + (simulationTime - player.nextSurgeRecovery) / 1000;
            restorePower(player, cast(uint)min(ticks, 100) * 5);
            player.nextSurgeRecovery = player.power == 100 ? 0 : player.nextSurgeRecovery + ticks * 1000;
        }
    }

    CastResult castInnate(WorldUnit player, CastRequest request)
    {
        synchronized (this)
        {
            auto kit = kitFor(player.character.option.classId);
            if (!kit || !player.observeHit || player.phase != WorldUnit.Phase.spawned) return CastResult.invalidSlot;
            if (!player.health) return CastResult.casterDead;
            auto innate = kit.innate;
            auto now = MonoTime.currTime;
            if (player.casting.ability || now < player.cooldowns.get(innate.base, MonoTime.init))
                return CastResult.cooldown;
            if (kit.classId == PlayerClass.esper && !player.fighting) return CastResult.requiresCombat;
            if (kit.classId == PlayerClass.spellslinger && !player.buff.castId && player.power < 25) return CastResult.lowClassPower;

            player.cooldowns[innate.base] = now + innate.cooldownMs.msecs;
            CombatHit hit;
            if (++lastCast == 0) ++lastCast;
            hit.id = lastCast;
            hit.caster = hit.primary = player.id;
            hit.spell = innate.spell;
            hit.origin = hit.destination = player.location;
            hit.request = request;
            hit.cooldown = innate.cooldownMs;
            hit.begin = hit.resolve = hit.finish = true;
            // Energize is its own buff. Its application supplies the start and go packets.
            hit.buffCast = innate.spell == innate.buffSpell;
            if (hit.buffCast) hit.finish = false;
            broadcast(player, hit);
            if (player.buff.castId)
            {
                removeInnate(player);
                if (!innate.durationMs) return CastResult.ok;
            }
            if (!hit.buffCast && ++lastCast == 0) ++lastCast;
            if (++lastEffect == 0) ++lastEffect;
            player.buff = InnateBuff(lastCast, lastEffect, innate.buffSpell, innate.effect);
            player.buffEnds = innate.durationMs ? simulationTime + innate.durationMs : 0;
            if (innate.powerPerSecond) player.nextInnatePulse = simulationTime + 1000;
            notifyState(player, PeerAction.innateApplied);
            if (hit.buffCast)
            {
                hit.begin = hit.resolve = false;
                hit.finish = true;
                broadcast(player, hit);
            }
            if (kit.classId == PlayerClass.medic) restorePower(player, 4);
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
                auto previous = player.level;
                player.currentLevel = change.level;
                foreach (viewer; units)
                    if (viewer.observeLevel !is null && (viewer is player || player.id in viewer.viewers))
                        viewer.observeLevel(player.id, previous, change.level);
            }
    }

    // The owner's entry-complete packet has already been queued.
    void show(WorldUnit unit, Observe observe, Hear hear, ObserveCreature observeCreature,
        ObserveHit observeHit, ObserveHealth observeHealth, ObserveLife observeLife,
        void delegate(const ref GroundLoot, LootEvent) observeLoot = null, bool delegate() saveDeath = null,
        void delegate(uint, uint, uint) observeLevel = null, void delegate(uint, uint, uint) observePower = null,
        ObserveBuff observeBuff = null, void delegate(uint, uint) observeCharges = null)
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
            unit.observeBuff = observeBuff;
            unit.observeCharges = observeCharges;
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
            {
                creature.threat.remove(unit.character.id);
                if (creature.opponentCharacter != unit.character.id) continue;
                creature.intimidatedUntil = 0;
                selectOpponent(creature);
                creature.returningHome = !creature.opponentCharacter;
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
                if (unit.character.id in creature.threat) return 0;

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
            clearCombatEffects(unit);
            releaseOpponents(unit);
            foreach (other; units)
            {
                if (other.id in unit.viewers)
                {
                    other.viewers.remove(unit.id);
                    if (other.selectedAlly == unit.id) other.selectedAlly = 0;
                    other.observe(PeerAction.disappeared, unit, MovementBatch.init, false);
                }
            }
            if (unit.casting.ability) cancelCast(unit);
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
            unit.observeBuff = null;
            unit.observeCharges = null;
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
    map.dropLoot(player, creature, LootTemplate(8115, 100, 1));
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

unittest
{
    CreatureSpawn dummy;
    dummy.home = dummy.location = CharacterLocation(3460, [0f, 0f, -3f], 0);
    dummy.maxHealth = dummy.health = 500;
    dummy.trainingTarget = true;
    auto map = new LocalMap([dummy]);
    Character c;
    c.id = 1;
    c.option.classId = 3; // Esper
    c.location = CharacterLocation(3460, [0f, 0f, 0f], 0);
    uint damage;
    void ready(WorldUnit player)
    {
        player.update(MapRequest(MapAction.ready), (loc) {});
        map.show(player, (action, other, movement, reset) {}, (speaker, line) {},
            (ref const CreatureSpawn npc, PeerAction action) {}, (hit, showCast) {
                foreach (impact; hit.impacts) damage += impact.damage;
            }, (id, hp) {}, (unit) {});
    }

    auto player = map.enter(c);
    ready(player);
    CastRequest request;
    assert(map.castAbility(player, request, 19019) == CastResult.lowClassPower);
    assert(map.castAbility(player, request, 19102) == CastResult.ok);
    map.tick(1000);
    assert(damage == 0 && !player.power);
    map.stopCast(player, player.casting.hit.id, true);
    map.tick(1250);
    assert(damage == 0 && !player.power);
    player.nextCast = MonoTime.init;
    assert(map.castAbility(player, request, 19102) == CastResult.ok);
    player.currentLocation.position[2] = -50; // left the telegraph before impact
    map.tick(2500);
    assert(damage == 0 && !player.power);
    player.currentLocation = c.location;
    player.nextCast = MonoTime.init;
    player.power = 5;
    assert(map.castAbility(player, request, 19019) == CastResult.ok);
    assert(damage == 70 && !player.power);
    map.leave(player);

    c.option.classId = 7; // Spellslinger
    player = map.enter(c);
    ready(player);
    assert(map.castAbility(player, request, 20684) == CastResult.ok);
    map.tick(4900);
    assert(damage == 70 && player.casting.hit.chargeStage == 3);
    map.releaseCharge(player, 20684);
    assert(damage == 130 && !player.casting.ability);
    player.nextCast = MonoTime.init;
    assert(map.castAbility(player, request, 20684) == CastResult.cooldown);
    assert(map.castAbility(player, request, 27638) == CastResult.ok);
    assert(damage == 136);
    map.leave(player);
    map.tick(7000);
    assert(damage == 136); // no queued channel pulses from an old visit
}

unittest
{
    CreatureSpawn dummy;
    dummy.home = dummy.location = CharacterLocation(3460, [0f, 0f, -3f], 0);
    dummy.maxHealth = dummy.health = 1000;
    dummy.trainingTarget = true;
    auto map = new LocalMap([dummy]);
    Character c;
    c.id = 1;
    c.totalXp = 2860;
    c.option.classId = 7; // Spellslinger
    c.location = CharacterLocation(3460, [0f, 0f, 0f], 0);
    uint[] damage;
    PeerAction[] petEvents;
    void ready(WorldUnit player, bool observer = false)
    {
        player.update(MapRequest(MapAction.ready), (loc) {});
        map.show(player, (action, other, movement, reset) {}, (speaker, line) {},
            (ref const CreatureSpawn npc, PeerAction action) {
                if (observer && npc.ownerUnitId) petEvents ~= action;
            }, (hit, showCast) {
                if (!observer && hit.resolve)
                    foreach (impact; hit.impacts) damage ~= impact.damage;
            }, (id, hp) {}, (unit) {});
    }
    auto caster = map.enter(c);
    ready(caster);
    CastRequest request;
    assert(map.castAbility(caster, request, 20718) == CastResult.ok);
    map.tick(1000);
    assert(!damage.length);
    caster.currentLocation.position[2] = -20; // original target is now behind the caster
    map.tick(9000);
    assert(damage == [10, 10, 10, 10, 10, 10, 10, 49]);
    map.leave(caster);

    c.option.classId = 2; // Engineer
    auto engineer = map.enter(c);
    ready(engineer);
    c.id = 2;
    auto observer = map.enter(c);
    ready(observer, true);
    assert(map.castAbility(engineer, request, 27002) == CastResult.ok);
    assert(petEvents == [PeerAction.appeared]);
    engineer.selectedCreature = map.creaturesByWorld[3460][0].unitId;
    map.tick(11000);
    assert(damage[$-1] == 20);
    engineer.nextCast = MonoTime.init;
    engineer.cooldowns.remove(27002); // advance the real-time summon cooldown
    assert(map.castAbility(engineer, request, 27002) == CastResult.ok);
    map.tick(11500);
    assert(damage[$-1] == 17);
    auto count = damage.length;
    map.leave(engineer);
    assert(petEvents == [PeerAction.appeared, PeerAction.disappeared]);
    map.tick(20000);
    assert(damage.length == count);
}

unittest
{
    // A late viewer receives the remaining time. Expiry applies the last pulse
    // once, and leaving during a second activation removes the buff immediately.
    auto map = new LocalMap(null);
    Character c;
    c.id = 1;
    c.option.classId = PlayerClass.engineer;
    auto engineer = map.enter(c);
    void ready(WorldUnit player, Observe observe)
    {
        player.update(MapRequest(MapAction.ready), (loc) {});
        map.show(player, observe, (speaker, line) {},
            (ref const CreatureSpawn npc, PeerAction action) {}, (hit, showCast) {}, (id, hp) {}, (unit) {});
    }
    ready(engineer, (action, other, movement, reset) {});
    assert(map.castInnate(engineer, CastRequest.init) == CastResult.ok);
    map.tick(2500);
    assert(engineer.power == 20);
    c.id = 2;
    auto observer = map.enter(c);
    uint seenCast, added, removed;
    ready(observer, (action, other, movement, reset) {
        if (other !is engineer) return;
        auto buff = other.innateBuff;
        if (action == PeerAction.appeared)
        {
            assert(buff.spell == 47860 && buff.remainingMs == 7500);
            seenCast = buff.castId;
        }
        else if (action == PeerAction.innateRemoved)
        {
            assert(buff.castId == seenCast);
            ++removed;
        }
        else if (action == PeerAction.innateApplied)
        {
            assert(buff.castId != seenCast);
            seenCast = buff.castId;
            ++added;
        }
    });
    assert(seenCast);
    map.tick(10500);
    assert(removed == 1 && engineer.power == 100 && !engineer.innateBuff.castId);
    engineer.cooldowns.remove(31779);
    engineer.power = 0;
    assert(map.castInnate(engineer, CastRequest.init) == CastResult.ok && added == 1);
    map.leave(engineer);
    map.tick(20500);
    assert(removed == 2 && engineer.power == 0);
}

unittest
{
    CreatureSpawn dummy;
    dummy.location = dummy.home = CharacterLocation(3460, [0f, 0f, -3f], 0);
    dummy.maxHealth = dummy.health = 5000;
    dummy.trainingTarget = true;
    auto map = new LocalMap([dummy]);
    Character c;
    c.totalXp = 6280; // An existing character already above the unlock level.
    c.location = CharacterLocation(3460, [0f, 0f, 0f], 0);
    uint[] charges;
    WorldUnit join(uint cls, float x = 0)
    {
        ++c.id;
        c.option.classId = cls;
        c.location.position[0] = x;
        auto unit = map.enter(c);
        unit.update(MapRequest(MapAction.ready), (loc) {});
        map.show(unit, (action, other, movement, reset) {}, (speaker, line) {},
            (ref const CreatureSpawn npc, PeerAction action) {}, (hit, seen) {}, (id, hp) {}, (player) {},
            null, null, null, null, null, (spell, remaining) {
                assert(spell == 48584);
                charges ~= remaining;
            });
        return unit;
    }

    auto stalker = join(PlayerClass.stalker);
    auto engineer = join(PlayerClass.engineer);
    auto outsider = join(PlayerClass.medic);
    auto distant = join(PlayerClass.warrior, 26);
    assert(map.castAbility(engineer, CastRequest.init, 25951, null, null,
        [stalker.character.id, distant.character.id]) == CastResult.ok);
    assert(41756 in stalker.timedBuffs && 41756 in engineer.timedBuffs);
    assert(41756 !in outsider.timedBuffs && 41756 !in distant.timedBuffs);
    assert(stalker.timedBuffs[41756].buff.caster == engineer.id);
    assert(map.castAbility(outsider, CastRequest.init, 25951) == CastResult.invalidSlot);
    map.tick(12000);
    assert(engineer.power == 50 && 41756 !in stalker.timedBuffs);
    map.tick(13000);
    assert(engineer.power == 50);

    stalker.power = 35;
    assert(map.castAbility(stalker, CastRequest.init, 32336) == CastResult.ok && stalker.power == 35);
    stalker.nextCast = MonoTime.init;
    stalker.power = 34;
    assert(map.castAbility(stalker, CastRequest.init, 32336) == CastResult.ok && stalker.power == 64);
    stalker.nextCast = MonoTime.init;
    assert(map.castAbility(stalker, CastRequest.init, 32336) == CastResult.cooldown);
    assert(charges == [1, 0]);
    map.tick(27999);
    assert(charges == [1, 0]);
    map.tick(28000);
    map.tick(43000);
    assert(charges == [1, 0, 1, 2]);

    // A real multi-hit opens the window. An expired window cannot authorize Atomize.
    assert(map.castAbility(outsider, CastRequest.init, 25692) == CastResult.prerequisite);
    outsider.procHits = 3;
    assert(map.castAbility(outsider, CastRequest.init, 38201) == CastResult.ok);
    map.tick(43410);
    assert(54913 in outsider.timedBuffs);
    map.tick(48410);
    assert(54913 !in outsider.timedBuffs);
    outsider.nextCast = MonoTime.init;
    assert(map.castAbility(outsider, CastRequest.init, 25692) == CastResult.prerequisite);
}

unittest
{
    // Exercise every tier-one grant earned at six independently of bar ordering.
    foreach (ref kit; starterKits)
    foreach (ref ability; kit.abilities)
    {
        if (ability.requiredLevel != 6) continue;
        CreatureSpawn mob;
        mob.location = mob.home = CharacterLocation(3460, [0f,0f,-1f], 0);
        mob.maxHealth = mob.health = 5000;
        mob.meleeDamage = 25;
        auto map = new LocalMap([mob]);
        Character c;
        c.id = 1;
        c.totalXp = 6280;
        c.option.classId = kit.classId;
        c.location = CharacterLocation(3460, [0f,0f,0f], 0);
        auto caster = map.enter(c);
        ++c.id;
        auto ally = map.enter(c);
        foreach (unit; [caster, ally])
        {
            unit.update(MapRequest(MapAction.ready), (loc) {});
            map.show(unit, (action, other, movement, reset) {}, (speaker, line) {},
                (ref const CreatureSpawn npc, PeerAction action) {}, (hit, seen) {}, (id, hp) {}, (player) {});
        }
        ally.currentHealth = 100;
        caster.power = kit.maximum;
        ref enemy = map.creaturesByWorld[3460][0];
        CastRequest request;
        request.target = ability.support == Support.none ? enemy.unitId : ally.id;
        assert(map.castAbility(caster, request, ability.base, null, null, [ally.character.id]) == CastResult.ok);
        if (ability.support == Support.vitality)
        {
            map.tick(2600);
            map.releaseCharge(caster, ability.base);
            assert(ally.health == 317); // fully charged heal, 36.03 per level
        }
        if (ability.support == Support.runes || ability.support == Support.targetedArmor)
        {
            assert(ally.timedBuffs.length && ally.health == 100);
            map.addThreat(enemy, ally, 1);
            map.tick(2000);
            assert(ally.health == 100); // the shield took the swing
            map.tick(12000);
            assert(ally.health == 75); // the shield expired
        }
        else
        {
            map.tick(12500);
            if (ability.support == Support.none)
            {
                assert(enemy.health < enemy.maxHealth);
                assert(caster.character.id in enemy.threat);
            }
            else assert(ally.health > 100);
        }
    }
}

unittest
{
    CreatureSpawn spawn;
    spawn.location = spawn.home = CharacterLocation(3460, [0f,0f,-1f], 0);
    spawn.health = spawn.maxHealth = 5000;
    spawn.meleeDamage = 10;
    auto map = new LocalMap([spawn]);
    Character c;
    c.totalXp = 6280;
    c.location = CharacterLocation(3460, [0f,0f,0f], 0);
    WorldUnit join(uint cls)
    {
        ++c.id;
        c.option.classId = cls;
        auto unit = map.enter(c);
        unit.update(MapRequest(MapAction.ready), (loc) {});
        map.show(unit, (action, other, movement, reset) {}, (speaker, line) {},
            (ref const CreatureSpawn npc, PeerAction action) {}, (hit, seen) {}, (id, hp) {}, (player) {});
        return unit;
    }
    auto tank = join(PlayerClass.warrior);
    auto healer = join(PlayerClass.esper);
    ref mob = map.creaturesByWorld[3460][0];
    map.addThreat(mob, healer, 200);
    map.addThreat(mob, tank, 1, 4000);
    map.addThreat(mob, healer, 100);
    map.tick(3999);
    assert(mob.opponentUnit == tank.id);
    map.tick(4000);
    assert(mob.opponentUnit == healer.id);
    map.leave(healer);
    assert(mob.opponentUnit == tank.id);
    map.leave(tank);
    map.tick(4500);
    assert(!mob.threat.length && !mob.opponentUnit);

    tank = join(PlayerClass.stalker);
    healer = join(PlayerClass.esper);
    CastRequest request;
    request.target = tank.id;
    tank.currentLocation.position[2] = 50;
    assert(map.castAbility(healer, request, 19030) == CastResult.tooFar);
    tank.currentLocation = healer.location;
    tank.currentHealth = 0;
    assert(map.castAbility(healer, request, 19030) == CastResult.targetDead);
    tank.currentHealth = 900;
    healer.currentFocus = 21;
    assert(map.castAbility(healer, request, 19030) == CastResult.lowFocus);
    healer.currentFocus = practiceFocus;
    assert(map.castAbility(healer, request, 19030) == CastResult.ok);
    tank.currentLocation.zone++;
    map.tick(6000);
    assert(tank.health == 900);
}
