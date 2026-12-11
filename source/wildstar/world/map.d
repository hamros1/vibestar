module wildstar.world.map;

import std.exception : enforce;
import core.time : MonoTime, seconds, msecs;
import std.algorithm : min;
import std.math : abs, atan2, ceil, cos, sin, sqrt, PI;
import wildstar.world.combat;
import wildstar.world.loot;
import wildstar.world.character : Character, CharacterLocation;
import wildstar.world.experience;
import wildstar.world.gm : GmAction, GmRequest;
import wildstar.world.quest : CreatureKill;
import wildstar.world.creature : CreatureSpawn, CreatureSpawnStore;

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

enum PeerAction { creatureDied, appeared, moved, disappeared, relocated, controlApplied, controlRemoved, innateApplied, innateRemoved, combatChanged, opponentChanged, gearChanged, shieldGearChanged, deflected, exposeApplied, exposeRemoved }
private struct TimedBuff
{
    InnateBuff buff;
    ulong expiresAt;
    uint absorption, procAmount;
    ulong nextProc;
    ReportKill report;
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
    bool attached, fromStealth;
    ulong[uint] afflictionEnds;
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
    private uint currentShield;
    private ulong nextShieldTick;
    uint shield() const @safe { return currentShield; }
    private ulong nextHealthTick;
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
    private ReportLocation saveRevival;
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
    private CharacterLocation retreatMarker;
    private ulong nextDecimateReset;
    private uint rapidStep;
    private ulong rapidUntil;
    private bool rapidSurged;
    private bool inVoid() const @safe { return (ClassSpell.voidSlip in timedBuffs) !is null; }
    private uint procHits, incomingSwings, healRolls, evasionRoll;
    private uint bolsterCast;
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
    private bool stealthed() const @safe { return buff.spell == 38784; }
    InnateBuff innateBuff() const @safe
    {
        InnateBuff result = buff;
        result.remainingMs = !buffEnds ? uint.max :
            cast(uint)(buffEnds > map.simulationTime ? buffEnds - map.simulationTime : 0);
        return result;
    }
    private CreatureSpawn pet, bruiser;
    private ulong nextBruiserAttack;
    private ReportKill bruiserCredit;
    private struct Mine
    {
        CreatureSpawn unit;
        ulong expires;
        uint target, effect;
    }
    private Mine[] mines;
    private uint petTarget;
    private ulong nextPetAttack, petDeadline;
    private ReportKill petCredit;
    private MonoTime[uint] cooldowns;
    private uint rampageUses, actuatorStacks;
    private MonoTime rampageUntil;
    private ulong nextPowerTick;
    private void delegate(uint, uint, uint) observePower;
    uint resource() const @safe { return power; }
    private uint selectedCreature, selectedAlly, probeCast;
    bool seesCreature(uint target) const @safe { return (target in visibleCreatures) !is null; }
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
        synchronized (this)
        {
            CharacterLocation before, after;
            MapEvent event;
            synchronized (map)
            {
                before = currentLocation;
                event = apply(request);
                after = currentLocation;
            }
            // Keep the unit lock through persistence while other map visits keep moving.
            if (before != after) report(after);
            return event;
        }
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

    bool revive(ReportLocation save)
    {
        // Order the revival after any outstanding movement save on the target visit.
        synchronized (this) synchronized (map)
        {
            if (health || phase != Phase.spawned || map.units.get(character.id, null) !is this) return false;
            enum localHolocrypt = CharacterLocation(3460, [121.1861f, -880.52594f, -448.56503f],
                -1.6206311f, 5966);
            auto destination = location.world == localHolocrypt.world ? localHolocrypt : location;
            save(destination);
            currentLocation = destination;
            currentHealth = maxHealth;
            if (gear.shieldCapacity)
            {
                currentShield = gear.shieldCapacity;
                nextShieldTick = 0;
                map.publishStat(this, 20, shield);
            }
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
            return true;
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

    private CreatureSpawnStore spawnStore;

    this(CreatureSpawn[] spawns, bool privateInstance = false, CreatureSpawnStore spawnStore = null)
    {
        this.spawnStore = spawnStore;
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
        bool nearby = !unit.inVoid && unit.location.world == drop.location.world && unit.location.zone == drop.location.zone &&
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
            unit.currentShield = character.dead ? 0 : gear.shieldCapacity;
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
                if (unit.inVoid == other.inVoid && squared <= enterRadius * enterRadius)
                {
                    unit.viewers[other.id] = true;
                    other.viewers[unit.id] = true;
                    other.observe(PeerAction.appeared, unit, MovementBatch.init, false);
                    unit.observe(PeerAction.appeared, other, MovementBatch.init, false);
                }
            }
            else if (unit.inVoid != other.inVoid || squared > leaveRadius * leaveRadius)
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
        {
            if (owner.bruiser.unitId && owner.location.world == unit.location.world)
                updateCreatureVisibility(unit, owner.bruiser, false);
            foreach (ref mine; owner.mines)
                if (mine.unit.location.world == unit.location.world) updateCreatureVisibility(unit, mine.unit, false);
            if (owner.pet.unitId && owner.location.world == unit.location.world)
                updateCreatureVisibility(unit, owner.pet, false);
        }
        if (unit.bruiser.unitId && (batch.commands.length || revived))
        {
            unit.bruiser.location = unit.location;
            unit.bruiser.location.position[0] -= 1;
            unit.bruiser.sampleTime = simulationTime;
            refreshCreatureVisibility(unit.bruiser, true);
        }
        if (unit.pet.unitId && !unit.petDeadline && (batch.commands.length || revived))
        {
            unit.pet.location = unit.location;
            unit.pet.location.position[0] += 1;
            unit.pet.sampleTime = simulationTime;
            refreshCreatureVisibility(unit.pet, true);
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
        bool nearby = !unit.inVoid && creature.life != CreatureSpawn.Life.absent &&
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
                    if (unit.nextShieldTick && simulationTime >= unit.nextShieldTick)
                    {
                        auto ticks = 1 + (simulationTime - unit.nextShieldTick) / 1000;
                        restoreShield(unit, cast(uint)min(10UL, ticks) * ((unit.gear.shieldCapacity + 9) / 10));
                        unit.nextShieldTick = unit.shield < unit.gear.shieldCapacity ? unit.nextShieldTick + 1000 * ticks : 0;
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
                    tickPet(unit, awards);
                    tickBruiser(unit, awards);
                    tickMines(unit);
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
                    if (creature.trainingTarget && creature.recoverAt != MonoTime.init && MonoTime.currTime >= creature.recoverAt)
                    {
                        creature.recoverAt = MonoTime.init;
                        if (creature.location.position != creature.home.position || creature.walking)
                        {
                            creature.location = creature.home;
                            creature.stopWalk(milliseconds);
                            refreshCreatureVisibility(creature, true);
                        }
                        creature.health = creature.maxHealth;
                        foreach (viewer; units)
                            if (creature.unitId in viewer.visibleCreatures)
                                viewer.observeHealth(creature.unitId, creature.health);
                    }
                    if (creature.tether.id && creature.tether.expiresAt <= milliseconds)
                        removeTether(creature);
                    if (creature.diskExpose.effectId && creature.diskExposeUntil <= milliseconds)
                    {
                        publishCreatureEvent(creature, PeerAction.exposeRemoved);
                        creature.diskExpose = InnateBuff.init;
                    }
                    foreach (id; creature.pacifiedUntil.keys)
                        if (creature.pacifiedUntil[id] <= milliseconds) creature.pacifiedUntil.remove(id);
                    if (creature.snare.id && creature.snare.expiresAt <= milliseconds)
                        removeControl(creature, true);
                    if (creature.control.id)
                    {
                        if (creature.control.expiresAt <= milliseconds) removeControl(creature);
                        else if (creature.control.state != 2 && creature.control.state != 15 &&
                            creature.control.state != 24 && creature.control.state != 14 && creature.control.state != 20) continue;
                    }
                    if (!creature.opponentCharacter && !creature.returningHome && creature.meleeDamage &&
                        creature.detectionRadius.length && milliseconds >= creature.nextDetection)
                        detectPlayer(creature);
                    bool changed;
                    if (creature.opponentCharacter || creature.returningHome)
                        changed = advanceMelee(creature, awards);
                    else if (creature.wanderRadius && creature.control.state != 2)
                        changed = creature.advance(milliseconds);
                    else continue;
                    refreshCreatureVisibility(creature, changed);
                }
            foreach (unit; units)
                if (unit.health && unit.phase == WorldUnit.Phase.spawned && unit.observeHealth)
                    updateCombatRecovery(unit);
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
        uint target;
        if (id)
        {
            auto owner = units[id];
            bool botTaunt = owner.bruiser.unitId && creature.tauntingBot == owner.bruiser.unitId &&
                creature.intimidatedUntil > simulationTime;
            bool guardian = botTaunt || ((owner.petDeadline || owner.bruiser.unitId) &&
                creature.intimidatedUntil <= simulationTime && creature.guardianThreat.get(id, 0) > creature.threat.get(id, 0));
            target = guardian ? (owner.bruiser.unitId ? owner.bruiser.unitId : owner.pet.unitId) : owner.id;
        }
        if (creature.opponentCharacter == id && creature.opponentUnit == target) return;
        creature.opponentCharacter = id;
        creature.opponentUnit = target;
        publishCreatureEvent(creature, PeerAction.opponentChanged);
    }

    private void addThreat(ref CreatureSpawn creature, WorldUnit player, double amount, uint intimidateMs = 0, bool guardian = false)
    {
        if (!creature.meleeDamage || creature.returningHome || creature.life != CreatureSpawn.Life.alive || ClassSpell.voidSlip in player.timedBuffs) return;
        auto id = player.character.id;
        if (guardian) creature.guardianThreat[id] = creature.guardianThreat.get(id, 0) + amount;
        double score = creature.threat.get(id, 0) + (guardian ? 0 : amount);
        if (intimidateMs)
        {
            creature.tauntingBot = guardian ? player.bruiser.unitId : 0;
            foreach (other; creature.threat) if (other > score) score = other;
            foreach (other; creature.guardianThreat) if (other > score) score = other;
            creature.intimidatedUntil = simulationTime + intimidateMs;
        }
        if (guardian && intimidateMs) creature.guardianThreat[id] = score;
        else creature.threat[id] = score;
        if (id !in creature.threat) creature.threat[id] = 0;
        setCombat(player, true);
        if (!creature.opponentCharacter) creature.nextSwing = simulationTime + swingInterval;
        if (intimidateMs) setOpponent(creature, id);
        else selectOpponent(creature);
    }

    private static bool inEncounter(WorldUnit player, const ref CreatureSpawn creature)
    {
        return player && ClassSpell.voidSlip !in player.timedBuffs && player.health && player.phase == WorldUnit.Phase.spawned &&
            player.location.world == creature.home.world && player.location.zone == creature.home.zone &&
            distanceSquared(player.location, creature.home) <= leashRadius * leashRadius &&
            abs(player.location.position[1] - creature.home.position[1]) < meleeReach;
    }

    private void detectPlayer(ref CreatureSpawn creature)
    {
        creature.nextDetection = simulationTime + 500;
        WorldUnit nearest;
        double best;
        foreach (candidate; units)
        {
            auto radius = creature.detectionRadius.get(candidate.character.option.faction, 0f);
            if (!radius || !candidate.observeHealth || candidate.stealthed || !inEncounter(candidate, creature))
                continue;
            auto distance = distanceSquared(candidate.location, creature.location);
            if (distance <= radius * radius && (!nearest || distance < best ||
                (distance == best && candidate.character.id < nearest.character.id)))
            {
                nearest = candidate;
                best = distance;
            }
        }
        if (nearest) addThreat(creature, nearest, 1);
    }

    private void selectOpponent(ref CreatureSpawn creature)
    {
        ulong best;
        double highest = -1;
        ulong[] stale;
        foreach (id, score; creature.threat)
        {
            auto player = units.get(id, null);
            if (!inEncounter(player, creature))
            {
                stale ~= id;
                continue;
            }
            import std.algorithm : max;
            score = max(score, creature.guardianThreat.get(id, 0));
            if (score > highest || (score == highest && (id == creature.opponentCharacter ||
                (best != creature.opponentCharacter && id < best))))
            {
                highest = score;
                best = id;
            }
        }
        foreach (id; stale)
        {
            creature.threat.remove(id);
            creature.guardianThreat.remove(id);
        }
        if (creature.intimidatedUntil > simulationTime && creature.opponentCharacter in creature.threat) return;
        creature.intimidatedUntil = 0;
        setOpponent(creature, best);
    }

    private void clearThreat(ref CreatureSpawn creature)
    {
        setOpponent(creature, 0);
        creature.intimidatedUntil = 0;
        creature.threat = null;
        creature.guardianThreat = null;
    }

    private bool returnHome(ref CreatureSpawn creature)
    {
        clearThreat(creature);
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

    private enum fieldRadius = 6.5f;

    private bool insideMiasma(WorldUnit caster, const ref CreatureSpawn foe)
    {
        foreach (ref field; caster.ongoing)
        {
            if (!field.ability || field.ability.mechanic != Mechanic.miasma) continue;
            auto center = field.hit.destination;
            if (foe.location.world == center.world && foe.location.zone == center.zone &&
                distanceSquared(foe.location, center) <= fieldRadius * fieldRadius &&
                simulationTime < field.started + field.ability.time.pulses * field.ability.time.intervalMs)
                return true;
        }
        return false;
    }

    private bool advanceMelee(ref CreatureSpawn creature, ref Award[] awards)
    {
        bool changed = creature.sampleWalk(simulationTime);
        selectOpponent(creature);
        auto opponent = creature.opponentCharacter in units;
        if (!opponent || creature.returningHome) return returnHome(creature);
        auto player = *opponent;
        auto guardian = creature.opponentUnit && creature.opponentUnit == player.bruiser.unitId ? &player.bruiser :
            creature.opponentUnit == player.pet.unitId && player.petDeadline ? &player.pet : null;
        auto target = guardian ? guardian.location : player.location;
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
            if (creature.control.state == 2) return changed; // roots allow attacks within reach
            auto point = target.position;
            point[1] = creature.home.position[1];
            auto previous = creature.destination;
            if (creature.walking && abs(point[0]-previous[0]) < 0.25 &&
                abs(point[2]-previous[2]) < 0.25) return false;
            float speed = 4;
            if (creature.snare.id)
                speed *= creature.snare.tableId == 106884 ? 1f - 0.30f * creature.snare.stacks :
                    creature.snare.tableId == 200476 ? 0.55f : creature.snare.tableId == 100011 ? 0.65f : creature.snare.tableId == 100017 ? 0.45f : 0.75f;
            creature.walkTo(point, speed);
            return true;
        }
        auto facing = dx || dz ? atan2(-dx, -dz) : creature.location.yaw;
        changed = changed || creature.walking || abs(facing - creature.location.yaw) > 0.01;
        creature.walkEnd = 0;
        creature.location.yaw = facing;
        if (creature.control.id && creature.control.state == 24) return changed;
        if (simulationTime >= creature.nextSwing)
        {
            creature.nextSwing = simulationTime + swingInterval;
            setCombat(player, true);
            auto amount = creature.meleeDamage;
            if (guardian)
            {
                guardian.health -= min(amount, guardian.health);
                foreach (viewer; units)
                    if (guardian.unitId in viewer.visibleCreatures) viewer.observeHealth(guardian.unitId, guardian.health);
                if (!guardian.health)
                {
                    if (guardian is &player.bruiser) dismissBruiser(player);
                    else dismissPet(player);
                }
                return changed;
            }
            if (creature.control.state == 15 && ++creature.blindSwings % 5 == 0)
            {
                publishCreatureEvent(creature, PeerAction.deflected);
                return changed;
            }
            if (simulationTime < creature.pacifiedUntil.get(player.id, 0)) amount = cast(uint)ceil(amount * 0.75);
            if (insideMiasma(player, creature)) amount = cast(uint)ceil(amount * 0.80);
            if (70277 in player.timedBuffs) amount = cast(uint)ceil(amount * 0.85);
            if (auto evasion = 87860 in player.timedBuffs)
            {
                player.evasionRoll += evasion.buff.stacks * 10;
                if (player.evasionRoll >= 100)
                {
                    player.evasionRoll -= 100;
                    publishCreatureEvent(creature, PeerAction.deflected);
                    if (evasion.buff.stacks == 1) removeTimedBuff(player, 87860);
                    else
                    {
                        uint remaining = cast(uint)(evasion.expiresAt - simulationTime);
                        applyTimedBuff(player, player, 87860, 229930, remaining, 229938, 0, evasion.buff.stacks - 1);
                    }
                    amount = 0;
                    if (simulationTime >= player.nextDecimateReset && player.cooldowns.remove(31937))
                    {
                        player.nextDecimateReset = simulationTime + 3000;
                        CombatHit reset;
                        reset.caster = player.id;
                        reset.resetCooldown = ClassSpell.decimate;
                        player.observeHit(reset, true);
                    }
                }
            }
            if (ClassSpell.defenseGrid in player.timedBuffs) amount = cast(uint)ceil(amount * 0.79);
            if (44521 in player.timedBuffs) amount = cast(uint)ceil(amount * 0.74);
            if (48113 in player.timedBuffs) amount = cast(uint)ceil(amount * 0.9);
            ++player.incomingSwings;
            if (amount && ((41756 in player.timedBuffs && player.incomingSwings % 10 == 0) ||
                (ClassSpell.plasmaWall in player.timedBuffs && player.incomingSwings % 5 < 2) ||
                ((abilityFor(player.character.option.classId, 26059, player.level) || abilityFor(player.character.option.classId, 18360, player.level)) && player.incomingSwings % 10 == 0)))
            {
                amount -= amount / 2;
                if (abilityFor(player.character.option.classId, 18360, player.level))
                    applyTimedBuff(player, player, 50150, 119199, 5000);
                if (abilityFor(player.character.option.classId, 26059, player.level))
                    applyTimedBuff(player, player, 70459, 178861, 5000);
                if (auto wall = ClassSpell.plasmaWall in player.timedBuffs)
                {
                    CombatHit counter;
                    counter.id = ++lastCast;
                    counter.caster = player.id;
                    counter.primary = creature.unitId;
                    counter.spell = plasmaCounter.spell;
                    counter.origin = player.location;
                    counter.destination = creature.location;
                    counter.school = plasmaCounter.school;
                    counter.begin = true;
                    ActiveCast retaliation = ActiveCast(&plasmaCounter, counter, simulationTime, simulationTime, 1, 0, wall.report);
                    retaliation.attached = true;
                    retaliation.victims = [creature.unitId];
                    resolvePulse(player, retaliation, awards);
                }
            }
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
            if (amount && player.gear.shieldCapacity)
            {
                auto redirected = min(player.shield, (amount + 1) / 2);
                amount -= redirected;
                player.currentShield -= redirected;
                player.nextShieldTick = simulationTime + 6000;
                if (redirected) publishStat(player, 20, player.shield);
            }
            auto damage = min(amount, player.health);
            if (damagePlayer(player, damage) && !player.health)
                return creature.opponentCharacter ? true : returnHome(creature);
            if (damage && player.health)
            {
                foreach (spell; [39386u, 45100u])
                    if (auto salve = spell in player.timedBuffs)
                        if (simulationTime >= salve.nextProc)
                        {
                            CombatHit proc;
                            proc.id = ++lastCast;
                            proc.caster = salve.buff.caster;
                            proc.primary = player.id;
                            proc.spell = spell == 45100 ? 45103 : 39127;
                            proc.origin = proc.destination = player.location;
                            proc.resolve = proc.finish = proc.beneficial = true;
                            WorldUnit healer = player;
                            foreach (candidate; units)
                                if (candidate.id == proc.caster) { healer = candidate; break; }
                            proc.impacts = [healTarget(healer, player, salve.procAmount)];
                            broadcast(healer, proc);
                            salve.nextProc = simulationTime + 2000;
                            return changed;
                        }
            }
        }
        return changed;
    }

    private bool damagePlayer(WorldUnit player, uint damage)
    {
        if (damage == player.health && player.saveDeath !is null && !player.saveDeath()) return false;
        player.currentHealth -= damage;
        publishHealth(player);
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
                if (player.id in viewer.viewers) viewer.observeLife(player);
        }
        return true;
    }

    string gmCommand(WorldUnit actor, GmRequest request, ulong instance)
    {
        import std.format : format;
        WorldUnit player;
        WorldUnit.ReportLocation revival;
        synchronized (this)
        {
            if (actor.phase != WorldUnit.Phase.spawned) return "Enter the world first.";
            CreatureSpawn* npc;
            if (request.self) player = actor;
            else if (actor.selectedCreature && actor.seesCreature(actor.selectedCreature))
            {
                foreach (ref creature; creaturesByWorld.get(actor.location.world, null))
                    if (creature.unitId == actor.selectedCreature) { npc = &creature; break; }
            }
            else if (actor.selectedAlly && actor.seesPlayer(actor.selectedAlly))
            {
                foreach (other; units)
                    if (other.id == actor.selectedAlly) { player = other; break; }
            }
            switch (request.action)
            {
                case GmAction.gps:
                    if (!player && !npc && actor.selectedCreature) return "Select a player or a creature spawn.";
                    if (!player) player = actor;
                    auto location = npc ? npc.location : player.location;
                    return format("Unit %s, instance %s, world %s, zone %s, XYZ (%.3f, %.3f, %.3f), facing %.3f",
                        npc ? npc.unitId : player.id, instance, location.world, location.zone,
                        location.position[0], location.position[1], location.position[2], location.yaw);
                case GmAction.npcInfo:
                    if (!npc) return "Select a visible creature spawn.";
                    return format("Unit %s, spawn %s, creature %s, level %s, health %s/%s, %s" ~
                        ", template %s, home (%.3f, %.3f, %.3f), wander %.2f",
                        npc.unitId, npc.spawnId, npc.creatureId, npc.level, npc.health, npc.maxHealth, npc.life,
                        npc.templateId, npc.home.position[0], npc.home.position[1], npc.home.position[2], npc.wanderRadius);
                case GmAction.npcSpawn: case GmAction.npcMove: case GmAction.npcWander:
                    if (instance || spawnStore is null) return "Spawn editing requires the public realm.";
                    return editSpawn(actor, npc, request);
                case GmAction.kill:
                    if (npc)
                    {
                        if (npc.life != CreatureSpawn.Life.alive) return "Creature is already dead.";
                        npc.health = 0;
                        defeated(*npc);
                        publishCreatureEvent(*npc, PeerAction.creatureDied);
                        return "Creature killed.";
                    }
                    if (!player) return "Select a visible unit or use .kill self.";
                    if (!player.health) return "Player is already dead.";
                    return damagePlayer(player, player.health) ? "Player killed." : "Could not save player death.";
                case GmAction.revive:
                    if (npc || (!request.self && actor.selectedCreature)) return "Select a player or use .revive self.";
                    if (!player) player = actor;
                    if (player.health) return "Player is already alive.";
                    if (player.phase != WorldUnit.Phase.spawned) return "Player is leaving the world.";
                    revival = player.saveRevival;
                    break;
                default: throw new Exception("Invalid World GM command");
            }
        }
        return player.revive(revival) ? "Player revived." : "Player is no longer awaiting revival.";
    }

    // Called under the map lock. Publish only after the saved edit succeeds.
    private string editSpawn(WorldUnit actor, CreatureSpawn* npc, GmRequest request)
    {
        import std.format : format;
        import std.stdio : stderr;
        import wildstar.mysql : DbError;
        try
        {
            if (request.action == GmAction.npcSpawn)
            {
                if (lastUnit == unitLimit) return "World unit IDs exhausted.";
                auto spawn = spawnStore.create(request.templateId, actor.location);
                if (!spawn.spawnId) return format("Unknown creature template %s.", request.templateId);
                spawn.unitId = allocateUnitId();
                spawn.stopWalk(simulationTime);
                creaturesByWorld[spawn.home.world] ~= spawn;
                refreshCreatureVisibility(spawn, false);
                return format("Created spawn %s, unit %s, from template %s.", spawn.spawnId, spawn.unitId, spawn.templateId);
            }
            if (!npc) return "Select a visible creature spawn.";
            if (request.action == GmAction.npcMove)
            {
                if (!spawnStore.move(npc.spawnId, actor.location)) return "The saved spawn no longer exists.";
                clearThreat(*npc);
                npc.returningHome = false;
                npc.home = npc.location = actor.location;
                npc.stopWalk(simulationTime);
                refreshCreatureVisibility(*npc, true);
                return format("Moved spawn %s to your position.", npc.spawnId);
            }

            if (!spawnStore.setWander(npc.spawnId, request.radius)) return "The saved spawn no longer exists.";
            npc.wanderRadius = cast(float)request.radius;
            if (npc.life == CreatureSpawn.Life.alive && !npc.opponentCharacter && !npc.returningHome)
            {
                bool wasWalking = npc.walking;
                npc.sampleWalk(simulationTime);
                npc.stopWalk(simulationTime);
                if (wasWalking) refreshCreatureVisibility(*npc, true);
            }
            return format("Spawn %s wander radius is %.2f.", npc.spawnId, request.radius);
        }
        catch (DbError e)
        {
            stderr.writefln("Creature spawn edit failed: %s", e.msg);
            return "Could not save the spawn edit.";
        }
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

    private void publishControl(ref CreatureSpawn npc, ControlEffect effect, PeerAction event)
    {
        // Observers serialize the individual effect that changed.
        auto snapshot = npc;
        snapshot.control = effect;
        publishCreatureEvent(snapshot, event);
    }

    private void removeControl(ref CreatureSpawn npc, bool snare = false)
    {
        auto slot = snare ? &npc.snare : &npc.control;
        if (!slot.id) return;
        publishControl(npc, *slot, PeerAction.controlRemoved);
        if (snare && npc.walking)
        {
            npc.sampleWalk(simulationTime);
            npc.walkEnd = 0;
            refreshCreatureVisibility(npc, true);
        }
        *slot = ControlEffect.init;
    }

    private CreatureKill defeated(ref CreatureSpawn target)
    {
        import std.uuid : randomUUID;
        bool wasWalking = target.walking;
        removeControl(target);
        removeControl(target, true);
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
            if (onThreatList(player)) return 0x1e;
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
        WorldUnit.ReportLocation savePosition = null, const(ulong)[] party = null)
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
            bool inVoid = (ClassSpell.voidSlip in caster.timedBuffs) !is null;
            if (inVoid && ability.spell != ClassSpell.voidSlip) return CastResult.prerequisite;
            bool support = ability.support != Support.none;
            if (support)
            {
                if (!request.target) request.target = caster.selectedAlly;
            }
            else if (!request.target || request.target == caster.id) request.target = caster.selectedCreature;
            CastResult miss;
            bool leap = ability.mechanic == Mechanic.leap;
            if (ability.mechanic == Mechanic.summon && caster.pet.unitId) ability = &artilleryBarrage;
            bool rapidFollowup = ability.spell == ClassSpell.rapidFire && caster.rapidStep && simulationTime < caster.rapidUntil;
            if (ability.spell == ClassSpell.bruiserbot && caster.bruiser.unitId) ability = &bruiserBlitz;
            if (ability.mechanic == Mechanic.analyze)
            {
                if (!caster.stealthed) return CastResult.requiresStealth;
                foreach (id; caster.markedUntil.keys)
                    if (caster.markedUntil[id] <= simulationTime) caster.markedUntil.remove(id);
            }
            auto origin = leap ? forwardDestination(caster.location) : caster.location;
            bool injection = ability.mechanic == Mechanic.injection;
            WorldUnit[] allies;
            if (support)
            {
                allies = friendlyTargets(caster, *ability, request.target, party, miss);
                if (!allies.length) return miss;
            }
            auto mechanic = ability.mechanic;
            bool retreat = ability.spell == ClassSpell.falseRetreat;
            auto marker = ClassSpell.falseRetreat in caster.timedBuffs;
            bool returning = retreat && marker && marker.expiresAt > simulationTime;
            bool selfCast = retreat || mechanic == Mechanic.urgency || mechanic == Mechanic.steadfast;
            bool nearest = mechanic == Mechanic.pounce || mechanic == Mechanic.miasma;
            auto targets = injection || support || selfCast ? null :
                targetsFor(caster, *ability, nearest ? 0 : request.target, miss, origin);
            auto destination = origin;
            if (retreat) destination = returning ? caster.retreatMarker : forwardDestination(origin, -15);
            else if (ability.support == Support.projectedSpirit) destination = forwardDestination(origin, 25);
            else if (ability.spell == ClassSpell.fadeOut) destination = forwardDestination(origin, -8);
            else if (ability.spell == ClassSpell.restrictor) destination = forwardDestination(origin, -12);
            else if (ability.spell == ClassSpell.nullifier) destination = forwardDestination(origin, 8);
            else if (ability.fieldRadius)
                destination = targets.length ? targets[0].location : forwardDestination(origin, ability.aim.range);
            else if (mechanic == Mechanic.pounce && targets.length)
                destination = nearTarget(caster.location, targets[0].location);
            else if (mechanic == Mechanic.withdrawal) destination = forwardDestination(origin, -8);
            else if (mechanic == Mechanic.urgency || mechanic == Mechanic.blink)
                destination = forwardDestination(origin);
            else if (mechanic == Mechanic.miasma)
                destination = targets.length ? targets[0].location : forwardDestination(origin, ability.aim.range);
            if (!targets.length && ability.needsFoe) return miss;
            bool combo = ability.mechanic == Mechanic.rampage && caster.rampageUses && now < caster.rampageUntil;
            if (caster.casting.ability || now < caster.nextCast ||
                (!combo && !returning && !inVoid && !rapidFollowup && now < caster.cooldowns.get(base, MonoTime.init)))
                return CastResult.cooldown;
            uint cost = ability.powerChange < 0 ? -ability.powerChange : 0;
            if (ability.spell == ClassSpell.neutralize)
                if (auto stacks = 58664 in caster.timedBuffs) cost += stacks.buff.stacks * 5;
            bool waived = ability.powerWaiverBuff && caster.buff.spell == ability.powerWaiverBuff;
            if (caster.power < cost || (!waived && caster.power < ability.minimumPower))
                return caster.character.option.classId == stalkerClass ? CastResult.lowSuitPower : CastResult.lowClassPower;
            bool procWaived = (ability.spell == ClassSpell.breachingStrikes || ability.spell == ClassSpell.atomicSpear) && caster.buff.spell == 42908;
            if (ability.requiredBuff && !procWaived)
            {
                auto ready = ability.requiredBuff in caster.timedBuffs;
                if (!ready || ready.expiresAt <= simulationTime) return CastResult.prerequisite;
            }
            if (ability.spell == ClassSpell.telekineticStorm || ability.mechanic == Mechanic.psiFinisher || ability.support == Support.reverie) cost = caster.power;
            if (caster.focus < ability.focusCost) return CastResult.lowFocus;

            bool moves = ability.spell == ClassSpell.fadeOut || ability.spell == ClassSpell.restrictor || retreat || ability.support == Support.projectedSpirit || leap || mechanic == Mechanic.blink || mechanic == Mechanic.withdrawal ||
                mechanic == Mechanic.urgency || mechanic == Mechanic.pounce;
            WorldUnit.Charges* pool;
            if (ability.charges)
            {
                pool = &caster.recharges.require(ability.spell,
                    WorldUnit.Charges(ability.charges, ability.charges, ability.rechargeMs));
                if (!pool.remaining) return CastResult.cooldown;
            }
            if (moves && savePosition !is null) savePosition(destination);
            if (pool)
            {
                if (pool.remaining == pool.maximum) pool.next = simulationTime + pool.interval;
                --pool.remaining;
                if (caster.observeCharges) caster.observeCharges(ability.spell, pool.remaining);
            }
            if (ability.requiredBuff) removeTimedBuff(caster, ability.requiredBuff);
            bool fromStealth = caster.stealthed;
            if (fromStealth && ability.mechanic != Mechanic.analyze) removeInnate(caster);
            uint cooldown = ability.time.cooldownMs;
            bool surgeRapid = ability.spell == ClassSpell.rapidFire && caster.buff.spell == 47439 && caster.power >= 25;
            if (rapidFollowup) surgeRapid = caster.rapidSurged;
            if (surgeRapid || inVoid) cooldown = 0;
            if (cooldown && !returning) caster.cooldowns[base] = now + cooldown.msecs;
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
                    case ClassSpell.rapidFire: alternate = rapidFollowup ? 0 : 76834; break;
                    case ClassSpell.wildBarrage: alternate = 34773; break;
                    case ClassSpell.astralInfusion: alternate = 54717; break;
                    case ClassSpell.chill: alternate = 43613; break;
                    case ClassSpell.healingSalve: alternate = 47601; break;
                    case 43468: alternate = 76002; break;
                    case 34718: alternate = 34719; break;
                    case 39068: alternate = 53286; break;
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
            if (ability.spell == ClassSpell.rapidFire)
            {
                if (!rapidFollowup)
                {
                    caster.rapidStep = 0;
                    caster.rapidUntil = simulationTime + 7000;
                    caster.rapidSurged = surgeRapid;
                }
                else if (caster.rapidStep == 1) hit.spell = surgeRapid ? 76835 : 35357;
                else hit.spell = surgeRapid ? 76837 : 35359;
                if (++caster.rapidStep == 3)
                {
                    caster.rapidStep = 0;
                    hit.cooldownSpell = ClassSpell.rapidFire;
                }
                else cooldown = 0;
            }
            hit.cooldown = cooldown ? cooldown : ability.time.globalMs;
            hit.origin = caster.location;
            hit.request = request;
            hit.primary = targets.length ? targets[0].unitId : caster.id;
            hit.destination = targets.length ? targets[0].location : hit.origin;
            hit.telegraph = ability.aim.telegraph;
            hit.school = ability.school;
            if (mechanic == Mechanic.miasma || ability.fieldRadius || retreat) hit.destination = destination;
            if (ability.spell == ClassSpell.restrictor) hit.destination = origin;
            if (support)
            {
                hit.beneficial = true;
                hit.primary = allies[0].id;
                hit.destination = allies[0].location;
            }
            if (ability.mechanic == Mechanic.barrage)
            {
                auto bot = ability is &bruiserBlitz ? &caster.bruiser : &caster.pet;
                if (ability is &bruiserBlitz)
                {
                    bot.location = nearTarget(bot.location, hit.destination);
                    bot.sampleTime = simulationTime;
                    refreshCreatureVisibility(*bot, true);
                    hit.cooldownSpell = ClassSpell.bruiserbot;
                }
                hit.origin = bot.location;
                hit.controller = caster.id;
                hit.caster = bot.unitId;
            }
            hit.begin = true;
            if (ability.spell == ClassSpell.tetherMine)
            {
                hit.destination = targets.length && targets[0].unitId == request.target ? targets[0].location : origin;
                deployMine(caster, hit.destination);
                hit.finish = hit.resolve = true;
                broadcast(caster, hit);
                return CastResult.ok;
            }
            if (retreat)
            {
                if (!returning)
                {
                    caster.retreatMarker = origin;
                    hit.buffCast = hit.finish = true;
                    // The marker enables a return cast before the normal cooldown.
                    hit.cooldown = ability.time.globalMs;
                    broadcast(caster, hit);
                    applyTimedBuff(caster, caster, ClassSpell.falseRetreat, 85571, 5000, 85635, hit.id);
                    relocate(caster, destination);
                    return CastResult.ok;
                }
                removeTimedBuff(caster, ClassSpell.falseRetreat);
                hit.spell = 39255;
                hit.cooldownSpell = ability.spell;
                hit.cooldown = cast(uint)(caster.cooldowns[base] - now).total!"msecs";
                hit.origin = destination;
            }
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
            if (hit.spell == 43613 || (hit.spell == ClassSpell.pyrokineticFlame && caster.power > 2)) delay = 0;
            if (hit.spell == 35359 || hit.spell == 76837) delay = 233;
            if (hit.spell == 39133) delay = 7500;
            if (ability.charged) hit.chargeStage = 1;
            caster.casting = ActiveCast(ability, hit, simulationTime, simulationTime + delay, ability.time.pulses, cost, report);
            caster.casting.fromStealth = fromStealth;
            if (ability.affliction)
            {
                caster.casting.attached = true;
                foreach (npc; targets) caster.casting.victims ~= npc.unitId;
            }
            if (support || ability.mixed || ability.focusCost)
            {
                caster.casting.party = party;
                if (ability.support == Support.probes)
                    foreach (ally; allies)
                    {
                        caster.casting.victims ~= ally.id;
                        ally.probeCast = hit.id;
                        applyTimedBuff(caster, ally, 41334, 92704, 12000);
                    }
                if (ability.support == Support.bolster)
                {
                    allies[0].bolsterCast = hit.id;
                    caster.casting.hit.request.target = allies[0].id;
                    applyTimedBuff(caster, allies[0], 32821, 80077, 8000);
                    if (caster.gear.support > caster.gear.assault) restorePower(caster, 1);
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
            if (ability.background && cost && !support)
            {
                caster.power -= cost;
                if (caster.character.option.classId == stalkerClass && !caster.nextPowerTick)
                    caster.nextPowerTick = simulationTime + 1000;
                publishPower(caster);
            }
            if (mechanic == Mechanic.miasma)
            {
                caster.power -= cost;
                caster.casting.spent = 0;
                publishPower(caster);
            }
            if (delay)
            {
                broadcast(caster, hit);
                caster.casting.hit.begin = false;
            }
            else resolvePulse(caster, caster.casting, awards);
            if (moves && mechanic != Mechanic.blink) relocate(caster, destination);
            bool castingWindup = delay && (ability.spell == ClassSpell.ruin || ability.spell == ClassSpell.pyrokineticFlame);
            if ((ability.background && caster.casting.ability && !castingWindup) ||
                ability.support == Support.probes || ability.support == Support.bolster ||
                mechanic == Mechanic.miasma || ability.spell == 32351 || ability.mechanic == Mechanic.blade || leap || ability.mechanic == Mechanic.fissure ||
                (ability.mechanic == Mechanic.barrage && caster.casting.ability))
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

    private static CharacterLocation forwardDestination(CharacterLocation origin, float distance = 20)
    {
        origin.position[0] -= distance * sin(origin.yaw);
        origin.position[2] -= distance * cos(origin.yaw);
        return origin;
    }

    // Land within melee reach without crossing through the target.
    private static CharacterLocation nearTarget(CharacterLocation from, CharacterLocation to)
    {
        auto distance = sqrt(distanceSquared(from, to));
        if (distance <= 1.5) return from;
        foreach (i, ref coord; from.position)
            coord += cast(float)((to.position[i] - coord) * (1 - 1.5 / distance));
        return from;
    }

    private static uint chargeStage(uint spell, ulong held)
    {
        if (spell == ClassSpell.soothe) return held >= 2500 ? 3 : held >= 1250 ? 2 : 1;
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
            case Mechanic.grapple: case Mechanic.withdrawal: case Mechanic.miasma: case Mechanic.dualShock: break;
            case Mechanic.dualFire:
                if (active.hit.spell == 53286) { damage = 47.57; support = 0.8916; }
                break;
            case Mechanic.steadfast: case Mechanic.pounce: case Mechanic.geist: case Mechanic.urgency: return 0;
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
        switch (active.hit.spell)
        {
            case ClassSpell.mortarStrike:
                if (distanceSquared(active.hit.destination, target.location) > 9) { damage = 19.89; assault = 0.6284; }
                break;
            case ClassSpell.telekineticStorm:
                immutable double[5] levels = [2.6, 5.21, 7.81, 10.42, 13.02];
                immutable double[5] ratios = [0.0489, 0.0977, 0.1466, 0.1954, 0.2443];
                damage = levels[active.spent - 1];
                assault = ratios[active.spent - 1];
                break;
            case ClassSpell.neutralize: if (active.fromStealth) assault = 0.8149; break;
            case ClassSpell.ruin: if (active.fromStealth) { damage *= 1.5; assault *= 1.5; } break;
            case ClassSpell.nanoVirus:
                if (active.remaining < ability.time.pulses) { damage = 2.26; support = 0.052; }
                break;
            case 34773: damage = 7.75; assault = 0.1455; break;
            default: break;
        }
        damage = caster.level * damage + assault * caster.gear.assault + support * caster.gear.support;
        if (caster.buff.spell == 42908) damage *= 1.2;
        return cast(uint)ceil(damage);
    }

    private WorldUnit[] friendlyTargets(WorldUnit caster, const ref Ability ability, uint preferred,
        const(ulong)[] party, out CastResult miss, const(CharacterLocation)* center = null)
    {
        import std.algorithm : canFind, sort;
        auto origin = center ? *center : caster.location;
        auto single = ability.support == Support.targetedHeal || ability.support == Support.targetedArmor || ability.support == Support.bolster;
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
            if (distanceSquared(origin, ally.location) > ability.aim.range * ability.aim.range)
            {
                if (single) miss = CastResult.tooFar;
                continue;
            }
            if ((ability.support == Support.projectedSpirit || ability.support == Support.soothe) && ally !is caster)
            {
                auto dx = ally.location.position[0] - origin.position[0];
                auto dz = ally.location.position[2] - origin.position[2];
                if (forwardTo(origin, ally.location) < 0 ||
                    abs(cos(origin.yaw) * dx - sin(origin.yaw) * dz) > ability.aim.beamWidth) continue;
            }
            else if (ability.aim.arc < 360 && ally !is caster)
            {
                auto dx = ally.location.position[0] - caster.location.position[0];
                auto dz = ally.location.position[2] - caster.location.position[2];
                auto forward = forwardTo(caster.location, ally.location);
                if (forward < 0 || (ability.aim.arc < 180 &&
                    forward < sqrt(dx*dx + dz*dz) * cos(ability.aim.arc * PI / 360))) continue;
            }
            targets ~= ally;
        }
        bool includeSelf = ability.support != Support.runic && ability.support != Support.triage;
        targets.sort!((a,b) => a !is b && ((includeSelf && a is caster) ||
            ((!includeSelf || b !is caster) && (a.health < b.health || (a.health == b.health && a.id < b.id)))));
        return targets[0 .. min(targets.length, ability.aim.limit)];
    }

    private void restoreShield(WorldUnit player, uint amount)
    {
        auto restored = min(amount, player.gear.shieldCapacity - player.shield);
        if (!restored) return;
        player.currentShield += restored;
        publishStat(player, 20, player.shield);
    }

    private void grantAbsorption(WorldUnit caster, WorldUnit ally, uint spell, uint effect, uint duration, uint amount)
    {
        applyTimedBuff(caster, ally, spell, effect, duration);
        ally.timedBuffs[spell].absorption = amount;
    }

    private Impact healTarget(WorldUnit caster, WorldUnit ally, uint amount)
    {
        Impact impact = Impact(ally.id, 0, ally.health, ally.location);
        // Same deterministic practice roll as Medic multi-hits, on effective heals.
        uint extra;
        if (ally.health < ally.maxHealth && caster.character.option.classId == PlayerClass.medic &&
            abilityFor(PlayerClass.medic, 47807, caster.level) && ++caster.healRolls % 4 == 0)
        {
            extra = (amount * (41756 in caster.timedBuffs ? 40 : 30) + 99) / 100;
            applyTimedBuff(caster, caster, 59037, 141666, 5000);
        }
        impact.healing = min(amount, ally.maxHealth - ally.health);
        impact.overheal = amount - impact.healing;
        impact.multiHealing = min(extra, ally.maxHealth - ally.health - impact.healing);
        impact.multiOverheal = extra - impact.multiHealing;
        ally.currentHealth += impact.healing + impact.multiHealing;
        impact.health = ally.health;
        impact.friendly = true;
        if (impact.healing)
            foreach (ref mob; creaturesByWorld.get(ally.location.world, null))
                if (ally.character.id in mob.threat)
                    addThreat(mob, caster, (impact.healing + impact.multiHealing) * 0.5);
        return impact;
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
        else if (ability.support == Support.bolster)
        {
            foreach (ally; units)
                if (ally.id == hit.request.target && ally.bolsterCast == hit.id && ally.health &&
                    ally.phase == WorldUnit.Phase.spawned && ally.location.world == caster.location.world &&
                    ally.location.zone == caster.location.zone) targets ~= ally;
            if (!targets.length) state.remaining = 1;
        }
        else if (ability.support == Support.infusion && state.remaining != ability.time.pulses)
        {
            foreach (ally; units)
                if (state.victims.canFind(ally.id) && ally.health && ally.phase == WorldUnit.Phase.spawned &&
                    ally.location.world == caster.location.world && ally.location.zone == caster.location.zone)
                    targets ~= ally;
        }
        else targets = friendlyTargets(caster, *ability, hit.request.target, state.party, miss,
            ability.support == Support.grid ? &state.hit.origin : null);
        double scale = ability.amountPerLevel;
        double support = ability.supportRatio;
        if (ability.support == Support.reverie)
        {
            immutable float[5] levels = [7.94f, 18.52f, 29.10f, 39.68f, 52.91f];
            immutable double[5] ratios = [0.149, 0.347, 0.546, 0.744, 0.992];
            scale = levels[state.spent - 1];
            support = ratios[state.spent - 1];
        }
        if (ability.support == Support.soothe)
        {
            immutable double[3] levels = [8.41, 11.77, 16.82];
            immutable double[3] ratios = [0.1576, 0.2206, 0.3152];
            auto index = chargeStage(hit.spell, simulationTime - state.started) - 1;
            scale = levels[index];
            support = ratios[index];
            if (index) restorePower(caster, index);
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
        if (hit.spell == 54717) { scale = 7.28; support = 0.1363; }
        if (hit.spell == 47601) { scale = 12.86; support = 0.2412; }
        uint amount = cast(uint)ceil(scale * caster.level + support * caster.gear.support + ability.assaultRatio * caster.gear.assault);
        foreach (ally; targets)
        {
            Impact impact = Impact(ally.id, 0, ally.health, ally.location);
            impact.friendly = true;
            if (ability.support == Support.emergencyReserves)
            {
                restoreShield(ally, amount);
                applyTimedBuff(caster, ally, 76766, 199192, 5000);
            }
            else if (ability.support == Support.voidSlip)
            {
                if (ClassSpell.voidSlip in caster.timedBuffs)
                {
                    removeTimedBuff(caster, ClassSpell.voidSlip);
                    hit.cooldown = cast(uint)(caster.cooldowns[ability.base] - MonoTime.currTime).total!"msecs";
                }
                else
                {
                    applyTimedBuff(caster, caster, ClassSpell.voidSlip, 139814, 3500);
                    releaseOpponents(caster);
                    setCombat(caster, false);
                    hit.cooldown = ability.time.globalMs;
                }
                updateVisibility(caster, MovementBatch.init);
            }
            else if (ability.support == Support.grid)
                applyTimedBuff(caster, ally, ClassSpell.defenseGrid, 129039, 1000);
            else if (ability.support == Support.defenseUnit)
                applyTimedBuff(caster, ally, 44521, 102711, 5000);
            else if (ability.support == Support.plasmaWall)
            {
                applyTimedBuff(caster, ally, ClassSpell.plasmaWall, 228472, 5000);
                ally.timedBuffs[ClassSpell.plasmaWall].nextProc = simulationTime + 500;
                ally.timedBuffs[ClassSpell.plasmaWall].report = state.report;
            }
            else if (ability.support == Support.salve)
            {
                auto buff = hit.spell == 47601 ? 45100u : 39386u;
                removeTimedBuff(ally, buff == 45100 ? 39386 : 45100);
                applyTimedBuff(caster, ally, buff, buff == 45100 ? 104567 : 86457, 12000);
                ally.timedBuffs[buff].procAmount = amount;
            }
            else if (ability.support == Support.infusion && state.remaining == ability.time.pulses)
            {
                bool surged = hit.spell == 54717;
                grantAbsorption(caster, ally, surged ? 78190 : 78181, surged ? 204935 : 204916, 5000,
                    cast(uint)ceil((surged ? 92.3 : 61.43) * caster.level + (surged ? 1.73 : 1.152) * caster.gear.support));
                state.victims ~= ally.id;
            }
            else if (ability.support == Support.targetedArmor)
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
                impact = healTarget(caster, ally, amount);
                if (ability.support == Support.triage) restoreShield(ally, amount);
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
            if (ability.support != Support.grid) state.hit.origin = caster.location;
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
        if (!ability.fieldRadius && ability.spell != ClassSpell.falseRetreat && ability.mechanic != Mechanic.miasma && ability.mechanic != Mechanic.fissure && ability.mechanic != Mechanic.leap &&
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
        else if (ability is &bruiserBlitz)
        {
            Ability area = *ability;
            area.aim = Aim(5, 360, 5, 0);
            targets = targetsFor(caster, area, hit.request.target, miss, hit.destination);
        }
        else if (ability.spell == ClassSpell.nullifier)
        {
            // The six-second ground field refreshes a two-second affliction.
            // Victims keep ticking after exiting, including after the field ends.
            if (state.remaining > 2)
            {
                Ability area = *ability;
                area.aim = Aim(ability.fieldRadius, 360, 10, 0);
                foreach (npc; targetsFor(caster, area, 0, miss, hit.destination))
                {
                    auto center = state.hit.destination;
                    auto dx = npc.location.position[0] - center.position[0];
                    auto dz = npc.location.position[2] - center.position[2];
                    if (abs(forwardTo(center, npc.location)) <= 7 &&
                        abs(cos(center.yaw) * dx - sin(center.yaw) * dz) <= 7)
                        state.afflictionEnds[npc.unitId] = state.due + 2000;
                }
            }
            foreach (ref npc; creaturesByWorld.get(caster.location.world, null))
                if (auto ends = npc.unitId in state.afflictionEnds)
                {
                    if (*ends < state.due || !npc.health || npc.returningHome || npc.location.zone != caster.location.zone)
                        state.afflictionEnds.remove(npc.unitId);
                    else targets ~= &npc;
                }
        }
        else if (ability.fieldRadius)
        {
            if (ability.followsPrimary && hit.primary != caster.id)
                foreach (ref npc; creaturesByWorld.get(caster.location.world, null))
                    if (npc.unitId == hit.primary && npc.life == CreatureSpawn.Life.alive)
                        hit.destination = state.hit.destination = npc.location;
            Ability area = *ability;
            area.aim = Aim(ability.fieldRadius, 360, ability.spell == ClassSpell.restrictor ? uint.max : ability.spell == ClassSpell.pyrokineticFlame ? 10 : 5, 0);
            targets = targetsFor(caster, area, 0, miss, hit.destination);
            if (ability.spell == ClassSpell.restrictor)
            {
                // TelegraphDamage 1659 is a 15 by 6 rectangle offset one metre forward.
                size_t used;
                foreach (npc; targets)
                {
                    auto center = hit.destination;
                    auto dx = npc.location.position[0] - center.position[0];
                    auto dz = npc.location.position[2] - center.position[2];
                    if (abs(forwardTo(center, npc.location) - 1) <= 3 &&
                        abs(cos(center.yaw) * dx - sin(center.yaw) * dz) <= 7.5)
                        targets[used++] = npc;
                }
                targets = targets[0 .. min(used, 10)];
            }
        }
        else if (ability.mechanic == Mechanic.pounce || ability.mechanic == Mechanic.miasma)
        {
            Ability area = *ability;
            area.aim = Aim(ability.mechanic == Mechanic.pounce ? 5 : fieldRadius, 360, 5, 0);
            targets = targetsFor(caster, area, 0, miss, hit.destination);
        }
        else targets = targetsFor(caster, *ability, hit.request.target, miss, hit.origin);
        if (ability is &bruiserStrike && (!caster.bruiser.unitId || hit.caster != caster.bruiser.unitId))
        {
            state = ActiveCast.init;
            return;
        }
        if (ability.mechanic == Mechanic.botShot && ability !is &bruiserStrike && (targets.length == 0 || targets[0].unitId != hit.request.target))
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
        if (ability.mechanic == Mechanic.pounce || ability.mechanic == Mechanic.urgency)
        {
            bool pounce = ability.mechanic == Mechanic.pounce;
            applyTimedBuff(caster, caster, pounce ? 75208 : 41551, pounce ? 193847 : 179796, pounce ? 4000 : 5000);
            if (!pounce) targets = null;
        }
        if (ability.mechanic == Mechanic.steadfast)
        {
            auto current = 87860 in caster.timedBuffs;
            uint stacks = current ? min(14u, current.buff.stacks + 3) : 3;
            applyTimedBuff(caster, caster, 87860, 229930, 8000, 229938, 0, stacks);
            targets = null;
        }
        if (ability.spell == ClassSpell.bruiserbot)
        {
            caster.bruiser = summonUnit(caster, 42685, 27574, caster.location);
            caster.nextBruiserAttack = simulationTime + 2000;
            caster.bruiserCredit = active.report;
            targets = null;
        }
        if (ability.mechanic == Mechanic.summon || ability.mechanic == Mechanic.geist)
        {
            summonPet(caster, active.report, ability.mechanic == Mechanic.geist,
                targets.length ? targets[0] : null);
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
        if (first && ability.affliction)
        {
            // Reapplying one caster's affliction replaces it only on shared victims.
            import std.algorithm : canFind;
            foreach (ref prior; caster.ongoing)
                if (prior.ability is ability && prior.hit.id != hit.id)
                {
                    uint[] retained;
                    foreach (id; prior.victims)
                        if (!active.victims.canFind(id)) retained ~= id;
                    prior.victims = retained;
                }
        }
        if (ability.mechanic == Mechanic.dualShock && !first) targets = null;
        // Electrocute consumes volatility on each successful pulse.
        uint cost = !ability.background && (first || ability.mechanic == Mechanic.spendPerPulse) ? active.spent : 0;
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
            if (!raw && ability.mechanic != Mechanic.blink && ability.mechanic != Mechanic.analyze &&
                ability.mechanic != Mechanic.pounce && !ability.controlEffect) continue;
            if (ability.mechanic == Mechanic.analyze) caster.markedUntil[target.unitId] = simulationTime + 8000;
            if (ability.mechanic == Mechanic.fissure) target.exposedUntil = simulationTime + 8000;
            if (simulationTime < caster.markedUntil.get(target.unitId, 0))
                raw = cast(uint)ceil(raw * 1.2);
            if (simulationTime < target.exposedUntil) raw = cast(uint)ceil(raw * 1.1);
            // Predictable practice rolls until gear-derived combat ratings are loaded.
            bool critical, multi;
            if (raw && ability.spell != plasmaCounter.spell && hit.caster == caster.id &&
                ((kit.classId == PlayerClass.warrior && abilityFor(kit.classId, 18580, caster.level)) ||
                 (kit.classId == PlayerClass.engineer && abilityFor(kit.classId, 25673, caster.level)) ||
                 (kit.classId == PlayerClass.medic && abilityFor(kit.classId, 25692, caster.level)) ||
                 (kit.classId == PlayerClass.spellslinger && abilityFor(kit.classId, 30666, caster.level))))
            {
                if (++caster.procHits % 4 == 0)
                {
                    critical = kit.classId == PlayerClass.spellslinger || kit.classId == PlayerClass.warrior;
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
            if (critical && kit.classId == PlayerClass.warrior) applyTimedBuff(caster, caster, 54378, 128639, 6000);
            else if (critical) applyTimedBuff(caster, caster, 69706, 175759, 5000);
            if (extra && kit.classId == PlayerClass.engineer) applyTimedBuff(caster, caster, 58451, 139876, 5000);
            else if (extra) applyTimedBuff(caster, caster, 54913, 130891, 5000);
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
                if (ability.mechanic == Mechanic.grapple)
                {
                    target.sampleWalk(simulationTime);
                    target.walkEnd = 0;
                    target.location = nearTarget(target.location, caster.location);
                    refreshCreatureVisibility(*target, true);
                }
                if (ability.spell == ClassSpell.fadeOut) target.pacifiedUntil[caster.id] = simulationTime + 4000;
                if (ability.spell == ClassSpell.razorDisk) applyExpose(caster, *target);
                if (ability.disableMs && (first || ability.spell == ClassSpell.restrictor))
                {
                    if (target.walking && ability.controlState != 14)
                    {
                        target.sampleWalk(simulationTime);
                        target.walkEnd = 0;
                        refreshCreatureVisibility(*target, true);
                    }
                    bool snare = ability.controlState == 21;
                    auto slot = snare ? &target.snare : &target.control;
                    if (simulationTime + ability.disableMs >= slot.expiresAt)
                    {
                        uint stacks = ability.controlEffect == 106884 && slot.tableId == 106884 ? 2 : 1;
                        removeControl(*target, snare);
                        if (++lastEffect == 0) ++lastEffect;
                        *slot = ControlEffect(hit.id, lastEffect, hit.spell == 43613 ? 100017 : ability.controlEffect,
                            ability.controlState, simulationTime + ability.disableMs, stacks);
                        hit.impacts[$-1].control = *slot;
                    }
                }
                if (target.meleeDamage)
                    addThreat(*target, caster, (dealt + extra) * ability.threatMultiplier *
                        (70333 in caster.timedBuffs ? 1.01 : 1), first ? ability.intimidateMs : 0, hit.spell == geistStrike.spell || ability is &bruiserStrike || ability is &bruiserBlitz);
                else if (target.trainingTarget) target.recoverAt = MonoTime.currTime + 5.seconds;
            }
        }
        if (hit.impacts.length)
        {
            setCombat(caster, true);
            if ((caster.pet.unitId || caster.bruiser.unitId) && ability.mechanic != Mechanic.botShot && ability.mechanic != Mechanic.barrage)
                caster.petTarget = hit.impacts[0].target;
            hit.primary = hit.impacts[0].target;
            hit.destination = hit.impacts[0].destination;
            caster.power -= cost;
            bool gain = ability.spell != ClassSpell.pyrokineticFlame && ability.powerChange > 0 && (last || ability.powerPerHit);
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
        if (ability.spell == ClassSpell.ruin && first) restorePower(caster, cast(uint)hit.impacts.length * 5);
        if (ability.spell == ClassSpell.nanoVirus && hit.impacts.length)
        {
            uint total;
            foreach (impact; hit.impacts) total += impact.damage + impact.multiDamage;
            hit.impacts ~= healTarget(caster, caster, total);
        }
        if (ability.spell == ClassSpell.decimate && hit.impacts.length)
            applyTimedBuff(caster, caster, 48113, 113225, 10000);
        if (ability.spell == ClassSpell.neutralize && hit.impacts.length)
        {
            auto buff = 58664 in caster.timedBuffs;
            applyTimedBuff(caster, caster, 58664, 140721, 8000, 0, 0, buff ? min(4u, buff.buff.stacks + 1) : 1);
            if (auto pool = 48584 in caster.recharges)
                if (pool.remaining < pool.maximum) pool.next -= min(pool.next, 2000UL);
        }
        if (ability.spell == ClassSpell.pyrokineticFlame)
        {
            if (first) restorePower(caster, 1);
            Ability area = *ability;
            area.aim = Aim(ability.fieldRadius, 360, 10, 0);
            auto amount = cast(uint)ceil(6.5 * caster.level + 0.1211 * caster.gear.support);
            auto center = state.hit.destination;
            foreach (ally; friendlyTargets(caster, area, 0, state.party, miss, &center))
                hit.impacts ~= healTarget(caster, ally, amount);
        }
        if (ability.mixed && last)
        {
            bool shock = ability.mechanic == Mechanic.dualShock;
            Ability healing = *ability;
            if (shock) healing.aim = Aim(15, 180, 5, 3358);
            auto perLevel = shock ? 13.1 : hit.spell == 53286 ? 34.62 : 19.25;
            auto ratio = shock ? 0.3009 : hit.spell == 53286 ? 0.6489 : 0.3611;
            auto amount = cast(uint)ceil(perLevel * caster.level + ratio * caster.gear.support);
            foreach (ally; friendlyTargets(caster, healing, 0, state.party, miss))
                hit.impacts ~= healTarget(caster, ally, amount);
            if (shock) restorePower(caster, 1);
        }
        hit.finish = last;
        broadcast(caster, hit);
        foreach (target; targets)
        {
            auto applied = ability.controlState == 21 ? target.snare : target.control;
            if ((first || ability.spell == ClassSpell.restrictor) && applied.castId == hit.id) publishControl(*target, applied, PeerAction.controlApplied);
        }
        if (caster.power != before) publishPower(caster);
        foreach (target; targets)
            if (!target.health) foreach (item; target.loot) dropLoot(caster, *target, item);
        if (ability.mechanic == Mechanic.blink) relocate(caster, forwardDestination(hit.origin));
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
            auto interval = hit.spell == 35359 || hit.spell == 76837 ? 67 : ability.time.intervalMs;
            state.due += ability.mechanic == Mechanic.ignite ? 1000 : interval;
            if (first && ability.background && &state == &caster.casting &&
                (ability.spell == ClassSpell.ruin || ability.spell == ClassSpell.pyrokineticFlame) && active.due > active.started)
            {
                caster.ongoing ~= state;
                state = ActiveCast.init;
            }
        }
    }

    private void relocate(WorldUnit caster, CharacterLocation destination)
    {
        caster.currentLocation = destination;
        ++caster.grantTicket;
        caster.hasControl = caster.hasMoved = caster.onPlatform = false;
        caster.lastTime = 0;
        caster.motion = typeof(caster.motion).init;
        caster.observe(PeerAction.relocated, caster, MovementBatch.init, true);
        foreach (viewer; units)
            if (caster.id in viewer.viewers) viewer.observe(PeerAction.relocated, caster, MovementBatch.init, true);
        updateVisibility(caster, MovementBatch.init);
    }

    private CreatureSpawn summonUnit(WorldUnit owner, uint creatureId, uint displayId, CharacterLocation location)
    {
        CreatureSpawn unit;
        unit.unitId = allocateUnitId();
        unit.creatureId = creatureId;
        unit.displayId = displayId;
        unit.ownerUnitId = owner.id;
        unit.health = unit.maxHealth = 100;
        unit.level = owner.level;
        unit.faction = owner.character.option.faction;
        unit.home = unit.location = location;
        refreshCreatureVisibility(unit, false);
        return unit;
    }

    private void despawnSummon(ref CreatureSpawn unit)
    {
        unit.life = CreatureSpawn.Life.absent;
        refreshCreatureVisibility(unit, false);
        unit = CreatureSpawn.init;
    }

    private void dismissBruiser(WorldUnit owner)
    {
        if (!owner.bruiser.unitId) return;
        despawnSummon(owner.bruiser);
        owner.bruiserCredit = null;
        foreach (ref mob; creaturesByWorld.get(owner.location.world, null))
            if (mob.guardianThreat.remove(owner.character.id))
            {
                if (!mob.threat.get(owner.character.id, 0)) mob.threat.remove(owner.character.id);
                selectOpponent(mob);
            }
    }

    private void tickBruiser(WorldUnit owner, ref Award[] awards)
    {
        if (!owner.bruiser.unitId || owner.nextBruiserAttack > simulationTime) return;
        owner.nextBruiserAttack = simulationTime + 2000;
        uint target = owner.selectedCreature ? owner.selectedCreature : owner.petTarget;
        if (!target) return;
        CastResult miss;
        auto nearby = targetsFor(owner, bruiserBlitz, target, miss, owner.location);
        if (!nearby.length || nearby[0].unitId != target) return;
        auto bot = &owner.bruiser;
        auto landing = nearTarget(bot.location, nearby[0].location);
        if (landing.position != bot.location.position)
        {
            bot.location = landing;
            bot.sampleTime = simulationTime;
            refreshCreatureVisibility(*bot, true);
        }
        CombatHit hit;
        hit.id = ++lastCast;
        hit.caster = bot.unitId;
        hit.origin = bot.location;
        hit.spell = bruiserStrike.spell;
        hit.school = bruiserStrike.school;
        hit.begin = true;
        hit.primary = hit.request.target = target;
        hit.destination = nearby[0].location;
        ActiveCast attack = ActiveCast(&bruiserStrike, hit, simulationTime, simulationTime, 2, 0, owner.bruiserCredit);
        resolvePulse(owner, attack, awards);
        if (attack.ability) owner.ongoing ~= attack;
    }

    private void removeTether(ref CreatureSpawn creature)
    {
        if (!creature.tether.id) return;
        publishControl(creature, creature.tether, PeerAction.controlRemoved);
        creature.tether = ControlEffect.init;
    }

    private void removeMine(ref WorldUnit.Mine mine)
    {
        if (mine.target)
            foreach (ref mob; creaturesByWorld.get(mine.unit.location.world, null))
                if (mob.unitId == mine.target && mob.tether.id == mine.effect) removeTether(mob);
        despawnSummon(mine.unit);
    }

    private void deployMine(WorldUnit owner, CharacterLocation position)
    {
        auto unit = summonUnit(owner, 26850, 30150, position);
        owner.mines ~= WorldUnit.Mine(unit, simulationTime + 30000);
    }

    private void tickMines(WorldUnit owner)
    {
        for (size_t i = owner.mines.length; i-- > 0;)
        {
            ref mine = owner.mines[i];
            if (simulationTime >= mine.expires || owner.location.zone != mine.unit.location.zone)
            {
                removeMine(mine);
                owner.mines[i] = owner.mines[$-1];
                --owner.mines.length;
                continue;
            }
            if (mine.target) continue;
            CastResult miss;
            auto foes = targetsFor(owner, tetherTrigger, 0, miss, mine.unit.location);
            if (!foes.length) continue;
            auto foe = foes[0];
            foe.sampleWalk(simulationTime);
            foe.walkEnd = 0;
            removeTether(*foe);
            foe.tetherAnchor = mine.unit.location.position;
            mine.target = foe.unitId;
            mine.expires = simulationTime + 7500;
            foe.tether = ControlEffect(++lastCast, ++lastEffect, 84111, 20, mine.expires);
            mine.effect = foe.tether.id;
            CombatHit hit;
            hit.id = foe.tether.castId;
            hit.spell = tetherTrigger.spell;
            hit.caster = mine.unit.unitId;
            hit.primary = foe.unitId;
            hit.origin = mine.unit.location;
            hit.destination = foe.location;
            hit.time = simulationTime;
            hit.begin = hit.resolve = hit.finish = true;
            hit.impacts = [Impact(foe.unitId, 0, foe.health, foe.location, foe.tether)];
            broadcast(owner, hit);
            publishControl(*foe, foe.tether, PeerAction.controlApplied);
            refreshCreatureVisibility(*foe, true);
            addThreat(*foe, owner, 1);
        }
    }

    private void applyExpose(WorldUnit caster, ref CreatureSpawn foe)
    {
        if (foe.diskExpose.effectId) publishCreatureEvent(foe, PeerAction.exposeRemoved);
        foe.diskExpose = InnateBuff(++lastCast, ++lastEffect, 83312, 220056, 10000, caster.id);
        foe.diskExposeUntil = simulationTime + 10000;
        publishCreatureEvent(foe, PeerAction.exposeApplied);
    }

    private void summonPet(WorldUnit owner, ReportKill report, bool geist, CreatureSpawn* target)
    {
        auto pet = &owner.pet;
        pet.unitId = allocateUnitId();
        pet.ownerUnitId = owner.id;
        pet.creatureId = geist ? 32944 : 42683;
        pet.displayId = geist ? 21737 : 27748;
        pet.health = pet.maxHealth = 100;
        pet.level = owner.level;
        pet.faction = owner.character.option.faction;
        pet.location = owner.location;
        pet.location.position[0] += 1;
        owner.petCredit = report;
        owner.petDeadline = geist ? simulationTime + 15000 : 0;
        owner.nextPetAttack = simulationTime + (geist ? 2250 : 2000);
        if (geist)
        {
            applyTimedBuff(owner, owner, 70277, 178023, 15000);
            if (target)
            {
                owner.petTarget = target.unitId;
                pet.location = nearTarget(owner.location, target.location);
            }
        }
        refreshCreatureVisibility(*pet, false);
    }

    private void tickPet(WorldUnit owner, ref Award[] awards)
    {
        if (!owner.pet.unitId) return;
        bool geist = owner.petDeadline != 0;
        if (geist && simulationTime >= owner.petDeadline)
        {
            dismissPet(owner);
            return;
        }
        if (simulationTime < owner.nextPetAttack) return;
        uint interval = geist ? 2250 : 2000;
        owner.nextPetAttack += (1 + (simulationTime - owner.nextPetAttack) / interval) * interval;
        auto target = owner.selectedCreature ? owner.selectedCreature : owner.petTarget;
        if (!target || target !in owner.visibleCreatures) return;
        CastResult miss;
        auto strike = geist ? &geistStrike : &artilleryShot;
        if (geist)
        {
            Ability pursuit = geistStrike;
            pursuit.aim.range = 25;
            auto nearby = targetsFor(owner, pursuit, target, miss, owner.location);
            if (!nearby.length || nearby[0].unitId != target) return;
            auto position = nearTarget(owner.pet.location, nearby[0].location);
            if (position.position != owner.pet.location.position)
            {
                owner.pet.location = position;
                owner.pet.sampleTime = simulationTime;
                refreshCreatureVisibility(owner.pet, true);
            }
        }
        auto foes = targetsFor(owner, *strike, target, miss, owner.pet.location);
        if (!foes.length || foes[0].unitId != target) return;
        CombatHit hit;
        hit.id = ++lastCast;
        hit.caster = owner.pet.unitId;
        hit.origin = owner.pet.location;
        hit.spell = strike.spell;
        hit.school = strike.school;
        hit.begin = true;
        hit.primary = hit.request.target = target;
        hit.destination = foes[0].location;
        auto shot = ActiveCast(strike, hit, simulationTime, simulationTime, 1, 0, owner.petCredit);
        resolvePulse(owner, shot, awards);
    }

    private void clearCombatEffects(WorldUnit owner, bool leaving = false)
    {
        bool wasInVoid = owner.inVoid;
        foreach (spell; owner.timedBuffs.keys) removeTimedBuff(owner, spell);
        if (wasInVoid && !leaving) updateVisibility(owner, MovementBatch.init);
        owner.procHits = owner.incomingSwings = owner.healRolls = owner.evasionRoll = 0;
        owner.nextDecimateReset = 0;
        owner.rapidStep = 0;
        owner.bolsterCast = 0;
        owner.nextInjectionTick = 0;
        owner.probeCast = 0;
        foreach (ref active; owner.ongoing)
        {
            if (active.ability && active.ability.support == Support.bolster)
                foreach (ally; units)
                    if (ally.bolsterCast == active.hit.id)
                    {
                        ally.bolsterCast = 0;
                        removeTimedBuff(ally, 32821);
                    }
            if (active.ability && active.ability.support == Support.probes)
                foreach (ally; units)
                    if (ally.probeCast == active.hit.id)
                    {
                        ally.probeCast = 0;
                        removeTimedBuff(ally, 41334);
                    }
        }
        owner.ongoing = null;
        removeInnate(owner);
        owner.nextSurgeRecovery = 0;
        setCombat(owner, false);
        owner.markedUntil = null;
        dismissPet(owner);
        dismissBruiser(owner);
        foreach (ref mine; owner.mines) removeMine(mine);
        owner.mines = null;
    }

    private void dismissPet(WorldUnit owner)
    {
        if (!owner.pet.unitId) return;
        if (owner.petDeadline)
        {
            removeTimedBuff(owner, 70277);
            foreach (ref creature; creaturesByWorld.get(owner.location.world, null))
                if (creature.guardianThreat.remove(owner.character.id))
                {
                    if (creature.threat.get(owner.character.id, 0) <= 0) creature.threat.remove(owner.character.id);
                    selectOpponent(creature);
                }
        }
        owner.pet.life = CreatureSpawn.Life.absent;
        refreshCreatureVisibility(owner.pet, false);
        owner.pet = CreatureSpawn.init;
        owner.petTarget = 0;
        owner.petDeadline = 0;
        owner.petCredit = null;
    }

    void updateGear(WorldUnit player, GearPower power)
    {
        synchronized (this)
        {
            if (player.equipmentPower == power) return;
            bool shieldChanged = player.gear.shieldCapacity != power.shieldCapacity;
            player.equipmentPower = power;
            if (shieldChanged)
            {
                player.currentShield = min(player.shield, power.shieldCapacity);
                player.nextShieldTick = power.shieldCapacity ? simulationTime + 1000 : 0;
                notifyState(player, PeerAction.shieldGearChanged);
                publishStat(player, 20, player.shield);
            }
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
        if (spell == 76766) publishStat(target, 21, 0);
    }

    private void applyTimedBuff(WorldUnit caster, WorldUnit target, uint spell, uint effect,
        uint duration, uint secondEffect = 0, uint castId = 0, uint stacks = 1)
    {
        removeTimedBuff(target, spell);
        if (!castId) castId = ++lastCast;
        auto buff = InnateBuff(castId, ++lastEffect, spell, effect, duration, caster.id);
        buff.stacks = stacks;
        if (secondEffect)
        {
            buff.secondEffectId = ++lastEffect;
            buff.secondEffect = secondEffect;
        }
        target.timedBuffs[spell] = TimedBuff(buff, simulationTime + duration);
        publishBuff(target, buff, true);
        if (spell == 76766) publishStat(target, 21, 1);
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
        if (auto wall = ClassSpell.plasmaWall in player.timedBuffs)
        {
            while (wall.nextProc <= simulationTime && wall.nextProc <= wall.expiresAt)
            {
                player.power -= min(50u, player.power);
                wall.nextProc += 500;
                publishPower(player);
                if (player.power < 250) { removeTimedBuff(player, ClassSpell.plasmaWall); break; }
            }
        }
        uint[] expired;
        foreach (spell, ref active; player.timedBuffs)
            if (active.expiresAt <= simulationTime) expired ~= spell;
        foreach (spell; expired)
        {
            auto ends = player.timedBuffs[spell].expiresAt;
            removeTimedBuff(player, spell);
            if (spell == ClassSpell.voidSlip) updateVisibility(player, MovementBatch.init);
            if (spell == ClassSpell.falseRetreat || spell == ClassSpell.voidSlip)
            {
                auto remaining = player.cooldowns.get(spell == ClassSpell.falseRetreat ? 23587 : 37920, MonoTime.init) - MonoTime.currTime;
                if (remaining.total!"msecs" > 0)
                {
                    CombatHit cooldown;
                    cooldown.caster = player.id;
                    cooldown.buffCast = cooldown.finish = true;
                    cooldown.cooldown = cast(uint)remaining.total!"msecs";
                    cooldown.spell = spell;
                    player.observeHit(cooldown, true);
                }
            }
            if (spell == 44521 && ends + 5000 > simulationTime)
                grantAbsorption(player, player, 49506, 117263, cast(uint)(ends + 5000 - simulationTime),
                    cast(uint)ceil(57.5 * player.level + 0.907 * (player.gear.assault + player.gear.support)));
        }
    }

    private void removeInnate(WorldUnit player)
    {
        if (!player.buff.castId) return;
        notifyState(player, PeerAction.innateRemoved);
        player.buff = InnateBuff.init;
        player.buffEnds = player.nextInnatePulse = 0;
    }

    private void publishHealth(WorldUnit player)
    {
        player.observeHealth(player.id, player.health);
        foreach (viewer; units)
            if (player.id in viewer.viewers) viewer.observeHealth(player.id, player.health);
    }

    private bool onThreatList(WorldUnit player)
    {
        foreach (ref mob; creaturesByWorld.get(player.location.world, null))
            if (player.character.id in mob.threat) return true;
        return false;
    }

    private void updateCombatRecovery(WorldUnit player)
    {
        if (player.fighting)
        {
            if (simulationTime < player.combatUntil) return;
            if (onThreatList(player))
            {
                player.combatUntil = simulationTime + 500;
                return;
            }
            setCombat(player, false);
        }
        if (player.health >= player.maxHealth)
        {
            player.nextHealthTick = 0;
            return;
        }
        if (!player.nextHealthTick) player.nextHealthTick = simulationTime + 1000;
        if (simulationTime < player.nextHealthTick) return;
        auto ticks = 1 + (simulationTime - player.nextHealthTick) / 1000;
        auto restored = min(player.maxHealth - player.health, ticks * (player.maxHealth / 100));
        player.currentHealth += cast(uint)restored;
        player.nextHealthTick = player.health == player.maxHealth ? 0 : player.nextHealthTick + ticks * 1000;
        publishHealth(player);
    }

    private void setCombat(WorldUnit player, bool fighting)
    {
        auto changed = player.fighting != fighting;
        player.nextHealthTick = 0;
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
            if (ClassSpell.voidSlip in player.timedBuffs) return CastResult.prerequisite;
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
                if (!player || player.id != change.unit || player.level >= change.level) continue;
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
        ObserveBuff observeBuff = null, void delegate(uint, uint) observeCharges = null, WorldUnit.ReportLocation saveRevival = null)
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
            unit.saveRevival = saveRevival;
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
                creature.guardianThreat.remove(unit.character.id);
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
            clearCombatEffects(unit, true);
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
            unit.saveRevival = null;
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
    CreatureSpawn bot;
    bot.location = bot.home = CharacterLocation(3460, [0f,0f,0f], 0, 5966);
    bot.meleeDamage = 25;
    bot.health = bot.maxHealth = 150;
    bot.detectionRadius[167] = 8;
    auto map = new LocalMap([bot]);
    ref sentry = map.creaturesByWorld[3460][0];
    WorldUnit join(ulong id, uint faction, float distance, bool ready = true)
    {
        Character c;
        c.id = id;
        c.option.faction = faction;
        c.option.classId = stalkerClass;
        c.location = bot.home;
        c.location.position[0] = distance;
        auto unit = map.enter(c);
        if (ready)
        {
            unit.update(MapRequest(MapAction.ready), (loc) {});
            map.show(unit, (action, other, movement, reset) {}, (speaker, line) {},
                (ref const CreatureSpawn npc, PeerAction action) {}, (hit, seen) {}, (id, hp) {}, (player) {});
        }
        return unit;
    }
    join(1, 167, 1, false);
    join(2, 166, 1);
    auto hidden = join(3, 167, 2);
    hidden.buff.spell = 38784;
    auto dead = join(4, 167, 1);
    dead.currentHealth = 0;
    auto upstairs = join(5, 167, 0);
    upstairs.currentLocation.position[1] = 3;
    auto otherZone = join(6, 167, 0);
    otherZone.currentLocation.zone++;
    auto first = join(7, 167, 8.01f);
    auto second = join(8, 167, 9);
    map.tick(100);
    assert(!sentry.opponentCharacter);
    first.currentLocation.position[0] = second.currentLocation.position[0] = 8;
    map.tick(600);
    assert(sentry.opponentUnit == first.id && first.fighting);
    // Holding the creature at range prevents swings, but the encounter is active.
    sentry.stopWalk(600);
    sentry.control.state = 2;
    sentry.control.id = 1;
    sentry.control.expiresAt = 30_000;
    first.currentHealth = 975;
    map.tick(7000);
    assert(first.fighting && first.health == 975 && !dead.health);
    first.currentLocation.position[0] = second.currentLocation.position[0] = 21;
    map.tick(7500);
    map.tick(8000);
    assert(!first.fighting && !sentry.opponentCharacter);
    map.tick(9000);
    assert(first.health == 985);
    map.tick(12000);
    assert(first.health == first.maxHealth && !dead.health);
    // The configuration belongs to the spawn across corpse removal and a fresh unit ID.
    auto oldId = sentry.unitId;
    map.defeated(sentry);
    first.currentLocation.position[0] = 4;
    map.tick(16000);
    assert(sentry.life == CreatureSpawn.Life.absent && !sentry.opponentCharacter);
    map.tick(22000);
    map.tick(22100);
    assert(sentry.unitId != oldId && sentry.opponentUnit == first.id);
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

unittest
{
    // Test effects against actual World units at the level-seven boundary.
    foreach (ref kit; starterKits)
    foreach (ref ability; kit.abilities)
    {
        if (ability.requiredLevel != 7) continue;
        CreatureSpawn bot;
        bot.home = bot.location = CharacterLocation(3460, [0f,0f,-12f], 0);
        bot.meleeDamage = 10;
        bot.health = bot.maxHealth = 2000;
        auto map = new LocalMap([bot]);
        ref enemy = map.creaturesByWorld[3460][0];
        Character c;
        c.id = 1;
        c.totalXp = 8920;
        c.option.classId = kit.classId;
        c.location = CharacterLocation(3460, [0f,0f,0f], 0);
        auto caster = map.enter(c);
        ++c.id;
        c.location.position[2] = -2;
        auto ally = map.enter(c);
        uint peerMoves, mobMoves;
        foreach (unit; [caster, ally])
        {
            unit.update(MapRequest(MapAction.ready), (loc) {});
            map.show(unit, (action, other, movement, reset) {
                if (action == PeerAction.relocated) ++peerMoves;
            }, (speaker, line) {}, (ref const CreatureSpawn npc, PeerAction action) {
                if (action == PeerAction.moved) ++mobMoves;
            }, (hit, seen) {}, (id, hp) {}, (player) {});
        }
        auto start = caster.location;
        CharacterLocation saved;
        auto request = CastRequest(1, ability.support == Support.bolster ? ally.id : enemy.unitId);
        auto useAbility = () => map.castAbility(caster, request, ability.base, null, (loc) { saved = loc; });
        ally.currentHealth = 100;
        caster.currentHealth = 500;
        if (ability.mechanic == Mechanic.dualShock)
        {
            assert(useAbility() == CastResult.prerequisite);
            foreach (i; 0 .. 4) map.healTarget(caster, ally, 1);
            assert(59037 in caster.timedBuffs);
            ally.currentHealth = 100;
        }
        if (ability.mechanic == Mechanic.miasma) caster.power = 35;
        assert(useAbility() == CastResult.ok);
        switch (ability.spell)
        {
            case 32132: // Grapple and follow-up melee
                map.tick(500);
                assert(enemy.control.state == 2 && enemy.health == 1959 && mobMoves >= 2);
                assert(enemy.location.position[2] == -1.5f && caster.location == start);
                assert(map.checkTarget(caster, enemy, *abilityFor(1, 18309, 7), caster.location) == CastResult.ok);
                map.tick(1700);
                assert(!enemy.control.id);
                break;
            case 54342:
                map.tick(500);
                assert(enemy.health == 1897 && caster.power == 250 && enemy.threat[caster.character.id] == 154.5);
                break;
            case 34522:
                assert(saved == caster.location && saved.position[2] == 8 && peerMoves == 2);
                assert(enemy.health == 1975 && enemy.snare.state == 21 && caster.recharges[34522].remaining == 1);
                break;
            case 41484:
                assert(!caster.power && caster.ongoing.length == 1);
                map.tick(1000);
                assert(enemy.health == 1957 && map.insideMiasma(caster, enemy));
                enemy.location.position[0] = 15;
                enemy.walkEnd = 0;
                map.tick(2000);
                assert(enemy.health == 1957 && !map.insideMiasma(caster, enemy));
                break;
            case 32821:
                assert(caster.focus == 930);
                map.tick(1000);
                assert(ally.health == 174 && caster.health == 500);
                map.tick(8000);
                assert(ally.health == 692 + 70 && caster.ongoing.length == 0); // seven seconds of passive recovery
                break;
            case 36155:
                auto pet = caster.pet.unitId;
                assert(caster.pet.creatureId == 32944 && pet in ally.visibleCreatures);
                map.tick(2250);
                assert(enemy.health == 1914 && enemy.opponentUnit == pet && enemy.guardianThreat[caster.character.id] == 344);
                map.tick(4250);
                assert(caster.pet.health == 90 && caster.health == 500);
                map.tick(15000);
                assert(!caster.pet.unitId && pet !in ally.visibleCreatures && 70277 !in caster.timedBuffs);
                break;
            case 41551:
                assert(saved == caster.location && saved.position[2] == -20 && peerMoves == 2);
                assert(41551 in caster.timedBuffs && enemy.health == 2000);
                map.tick(5000);
                assert(41551 !in caster.timedBuffs);
                break;
            case 70975:
                assert(59037 !in caster.timedBuffs && caster.focus == 966);
                caster.power = 1;
                map.tick(200);
                assert(enemy.health == 1908 && ally.health == 100);
                map.tick(533);
                assert(ally.health == 192 && caster.health == 592 && caster.power == 2);
                break;
            case 42676:
                assert(saved == caster.location && saved.position[2] == -10.5f && peerMoves == 2);
                assert(enemy.snare.state == 21 && 75208 in caster.timedBuffs && enemy.health == 2000);
                assert(map.checkTarget(caster, enemy, *abilityFor(5, shredBase, 7), caster.location) == CastResult.ok);
                break;
            case 48117:
                assert(caster.timedBuffs[87860].buff.stacks == 3 && caster.recharges[48117].remaining == 1);
                caster.nextCast = MonoTime.init;
                caster.cooldowns.remove(ability.base);
                assert(useAbility() == CastResult.ok && caster.timedBuffs[87860].buff.stacks == 6);
                enemy.location = start;
                map.addThreat(enemy, caster, 1);
                map.tick(2000);
                assert(caster.health == 490);
                map.tick(4000);
                assert(caster.health == 490 && caster.timedBuffs[87860].buff.stacks == 5);
                map.tick(8000);
                assert(87860 !in caster.timedBuffs && caster.recharges[48117].remaining == 0);
                break;
            case 34353:
                assert(enemy.health == 1883 && enemy.control.state == 2);
                map.tick(3999);
                assert(enemy.location == enemy.home && enemy.control.id);
                map.tick(4000);
                assert(!enemy.control.id);
                break;
            case 39068:
                map.tick(1600);
                assert(enemy.health == 1817 && ally.health == 235 && caster.health == 635 && caster.focus == 931);
                break;
            default: assert(false, "Untested level-seven grant");
        }
    }
}

unittest
{
    // Use the ordinary cast path for every grant against the same three units.
    foreach (ref kit; starterKits)
    foreach (ref ability; kit.abilities)
    {
        if (ability.requiredLevel < 8 || ability.requiredLevel > 10) continue;
        CreatureSpawn dummy;
        dummy.home = dummy.location = CharacterLocation(3460, [0f, 0f, -3f], 0);
        dummy.trainingTarget = true;
        dummy.health = dummy.maxHealth = 20_000;
        auto map = new LocalMap([dummy]);
        ref enemy = map.creaturesByWorld[3460][0];
        Character c;
        c.id = 1;
        c.option.classId = kit.classId;
        c.totalXp = levelThresholds[ability.requiredLevel - 1];
        c.location = CharacterLocation(3460, [0f, 0f, 0f], 0);
        auto caster = map.enter(c);
        c.id++;
        c.location.position[2] = -2;
        auto ally = map.enter(c);
        uint damage, healed, pulses;
        void observe(const ref CombatHit hit, bool visible)
        {
            if (hit.caster != caster.id || !hit.resolve) return;
            ++pulses;
            foreach (impact; hit.impacts)
            {
                damage += impact.damage + impact.multiDamage;
                healed += impact.healing + impact.multiHealing;
            }
        }
        foreach (unit; [caster, ally])
        {
            unit.update(MapRequest(MapAction.ready), (loc) {});
            ObserveHit listener = (hit, seen) {};
            if (unit is caster) listener = &observe;
            map.show(unit, (action, other, movement, reset) {}, (speaker, line) {},
                (ref const CreatureSpawn npc, PeerAction action) {},
                listener, (id, hp) {}, (player) {});
        }
        caster.currentHealth = 700;
        ally.currentHealth = 100;
        caster.power = kit.maximum;
        CharacterLocation landing;
        auto castSpell = () => map.castAbility(caster, CastRequest(1, enemy.unitId), ability.base,
            null, (loc) { landing = loc; });
        assert(!abilityFor(kit.classId, ability.base, ability.requiredLevel - 1));
        if (ability.requiredBuff)
        {
            assert(castSpell() == CastResult.prerequisite);
            map.applyTimedBuff(caster, caster, ability.requiredBuff, 1, 5000);
        }
        if (ability.spell == 32814 || ability.spell == 34836)
        {
            caster.power = 0;
            assert(castSpell() == CastResult.lowClassPower);
            caster.power = kit.maximum;
        }
        assert(castSpell() == CastResult.ok);
        if (ability.affliction) enemy.location.position[0] = 18;
        if (ability.spell == 39246)
        {
            assert(landing.position[2] == 15 && !damage);
            caster.nextCast = MonoTime.init;
            assert(castSpell() == CastResult.ok);
            assert(landing.position[2] == 0 && enemy.control.state == 8);
            caster.nextCast = MonoTime.init;
            assert(castSpell() == CastResult.cooldown);
        }
        if (ability.support == Support.grid)
        {
            assert(54475 in caster.timedBuffs && 54475 in ally.timedBuffs);
            caster.currentLocation.position[2] = 30;
        }
        if (ability.support == Support.infusion)
            assert(ally.timedBuffs[78181].absorption > 0 && caster.timedBuffs[78181].absorption > 0);
        if (ability.support == Support.defenseUnit) assert(44521 in caster.timedBuffs);
        if (ability.support == Support.projectedSpirit) assert(landing.position[2] == -25);
        if (ability.spell == 36821) assert(!caster.casting.ability && caster.power == kit.maximum);
        foreach (i; 1 .. 61)
        {
            map.tick(i * 250);
            if (i == 4 && ability.support == Support.grid)
                assert(54475 !in caster.timedBuffs && 54475 in ally.timedBuffs);
            if (i == 4 && ability.support == Support.salve)
                assert(ally.timedBuffs[39386].procAmount > 0);
            if (i == 20 && ability.support == Support.defenseUnit)
                assert(44521 !in caster.timedBuffs && caster.timedBuffs[49506].absorption > 0);
        }
        assert(!caster.casting.ability && !caster.ongoing.length);
        if (ability.support == Support.none)
        {
            import std.conv : text;
            assert(damage > 0 && pulses == ability.time.pulses, text(ability.spell, " pulses ", pulses));
        }
        else if (ability.amountPerLevel && ability.support != Support.salve) assert(healed);
        if (ability.spell == 32814) assert(!caster.power && damage >= 7 * 5 * 2.6 * caster.level);
        if (ability.spell == 34836) assert(caster.power == 75);
        if (ability.spell == 29888) assert(caster.recharges[29888].remaining == 1 && ally.health > 100);
        if (ability.spell == 39361 || ability.spell == 36821) assert(healed > 0);
        if (ability.spell == 38787) assert(caster.power == 500 && 38787 !in caster.timedBuffs);
    }
}

unittest
{
    // Trigger reactive effects with creature swings, including consumption and expiry.
    foreach (cls; [PlayerClass.warrior, PlayerClass.engineer, PlayerClass.spellslinger])
    {
        CreatureSpawn bot;
        bot.home = bot.location = CharacterLocation(3460, [0f,0f,-1f], 0);
        bot.meleeDamage = 100;
        bot.health = bot.maxHealth = 2000;
        auto map = new LocalMap([bot]);
        ref enemy = map.creaturesByWorld[3460][0];
        Character c;
        c.id = 1;
        c.option.classId = cls;
        c.location = CharacterLocation(3460, [0f,0f,0f], 0);
        c.totalXp = levelThresholds[9];
        auto caster = map.enter(c);
        caster.update(MapRequest(MapAction.ready), (loc) {});
        map.show(caster, (a, u, m, r) {}, (u, l) {}, (ref const CreatureSpawn n, PeerAction a) {},
            (hit, seen) {}, (id, hp) {}, (u) {});
        caster.power = kitFor(cls).maximum;
        caster.currentHealth = 800;
        auto castSpell = (uint base) => map.castAbility(caster, CastRequest(1, enemy.unitId), base);
        map.addThreat(enemy, caster, 1);
        switch (cls)
        {
            case PlayerClass.warrior:
                assert(castSpell(23169) == CastResult.ok);
                map.tick(2000);
                assert(caster.health == 750 && caster.power == 800 && enemy.health == 1930);
                break;
            case PlayerClass.engineer:
                assert(castSpell(26059) == CastResult.prerequisite);
                caster.incomingSwings = 9;
                map.tick(2000);
                assert(caster.health == 750 && castSpell(26059) == CastResult.ok);
                assert(enemy.health == 1636 && 70459 !in caster.timedBuffs);
                break;
            case PlayerClass.spellslinger:
                assert(castSpell(23468) == CastResult.ok);
                map.tick(1000);
                assert(caster.health == 800);
                map.tick(2000);
                assert(caster.health == 768);
                enemy.nextSwing = 2500;
                map.tick(2500);
                assert(caster.health == 668); // inside the two-second proc cooldown
                break;
            default: assert(false);
        }
    }
}

unittest
{
    // Exercise both grants through ordinary casts on a fresh map for each class.
    foreach (ref kit; starterKits)
    {
        CreatureSpawn dummy;
        dummy.home = dummy.location = CharacterLocation(3460, [0f,0f,-2f], 0);
        dummy.health = dummy.maxHealth = 10000;
        dummy.trainingTarget = true;
        auto map = new LocalMap([dummy]);
        ref enemy = map.creaturesByWorld[3460][0];
        Character c;
        c.id = 1;
        c.option.classId = kit.classId;
        c.location = CharacterLocation(3460, [0f,0f,0f], 0);
        c.totalXp = levelThresholds[11];
        auto caster = map.enter(c);
        c.id++;
        c.location.position[2] = -1;
        auto ally = map.enter(c);
        foreach (unit; [caster, ally])
        {
            unit.update(MapRequest(MapAction.ready), (loc) {});
            map.show(unit, (action, other, movement, reset) {}, (speaker, line) {},
                (ref const CreatureSpawn npc, PeerAction action) {}, (hit, seen) {}, (id, hp) {}, (player) {});
        }
        CharacterLocation saved;
        auto castSpell = (uint base) => map.castAbility(caster, CastRequest(1, enemy.unitId), base,
            null, (loc) { saved = loc; });
        auto first = kit.abilities[$-2].base, second = kit.abilities[$-1].base;
        assert(!abilityFor(kit.classId, first, 11) && !abilityFor(kit.classId, second, 11));
        switch (kit.classId)
        {
            case PlayerClass.warrior:
                enemy.meleeDamage = 100;
                map.updateGear(caster, equipmentFor(9635).power);
                caster.currentShield = 160;
                assert(castSpell(first) == CastResult.prerequisite);
                caster.incomingSwings = 9;
                map.addThreat(enemy, caster, 1);
                map.tick(2000);
                assert(caster.health == 975 && caster.shield < caster.gear.shieldCapacity && 50150 in caster.timedBuffs);
                assert(castSpell(first) == CastResult.ok);
                map.tick(2366);
                assert(enemy.health == 9825 && caster.power == 250 && 50150 !in caster.timedBuffs);
                caster.nextCast = MonoTime.init;
                assert(castSpell(second) == CastResult.ok);
                assert(caster.shield == 250 && 76766 in caster.timedBuffs && caster.health == 975);
                map.tick(7366);
                assert(76766 !in caster.timedBuffs);
                break;
            case PlayerClass.engineer:
                assert(castSpell(first) == CastResult.lowClassPower);
                caster.power = 25;
                assert(castSpell(first) == CastResult.ok);
                map.tick(250);
                assert(!caster.power && enemy.health == 9697);
                caster.nextCast = MonoTime.init;
                assert(castSpell(27002) == CastResult.ok);
                caster.nextCast = MonoTime.init;
                assert(castSpell(second) == CastResult.ok);
                auto artillery = caster.pet.unitId, bruiser = caster.bruiser.unitId;
                assert(artillery && bruiser && artillery != bruiser && ally.seesCreature(bruiser));
                caster.selectedCreature = enemy.unitId;
                map.tick(2250);
                map.tick(2500);
                assert(enemy.health <= 9697 - 2*33);
                enemy.meleeDamage = 10;
                caster.nextCast = MonoTime.init;
                caster.cooldowns.remove(second);
                map.addThreat(enemy, caster, 1000);
                assert(castSpell(second) == CastResult.ok && enemy.opponentUnit == bruiser);
                map.tick(4500);
                assert(caster.bruiser.health == 90 && caster.health == 1000);
                map.leave(caster);
                assert(!ally.seesCreature(artillery) && !ally.seesCreature(bruiser));
                break;
            case PlayerClass.esper:
                assert(castSpell(first) == CastResult.ok);
                assert(enemy.pacifiedUntil[caster.id] == 4000 && enemy.control.state == 14);
                assert(saved.position[2] == 8 && saved == caster.location);
                // Face the ally and hold Soothe to the second threshold.
                caster.nextCast = MonoTime.init;
                caster.power = 0;
                caster.currentHealth = ally.currentHealth = 100;
                assert(castSpell(second) == CastResult.ok);
                map.tick(1250);
                assert(caster.casting.hit.chargeStage == 2);
                map.releaseCharge(caster, second);
                assert(caster.power == 1 && caster.health == 242 && ally.health == 242 && caster.focus == 986);
                break;
            case PlayerClass.medic:
                assert(castSpell(first) == CastResult.ok);
                assert(enemy.snare.tableId == 200476 && saved.position[2] == 12);
                map.tick(3500);
                assert(enemy.snare.expiresAt == 5500);
                caster.currentLocation.position[2] = 0;
                caster.nextCast = MonoTime.init;
                assert(castSpell(second) == CastResult.ok);
                assert(!caster.casting.ability && caster.power == 3);
                caster.nextCast = MonoTime.init;
                assert(castSpell(38201) == CastResult.ok); // Discharge during the Cascade
                map.tick(5000);
                assert(enemy.health <= 10000 - 3 * 126);
                map.tick(5500);
                assert(!enemy.snare.id);
                break;
            case PlayerClass.stalker:
                assert(castSpell(first) == CastResult.ok);
                auto mine = caster.mines[0].unit.unitId;
                assert(ally.seesCreature(mine) && caster.recharges[38860].remaining == 1);
                map.tick(100);
                assert(enemy.tether.id && enemy.tether.expiresAt == 7600);
                enemy.walkTo([0f, 0f, -20f], 4);
                assert(enemy.destination[2] == -5);
                caster.nextCast = MonoTime.init;
                assert(castSpell(second) == CastResult.ok);
                assert(enemy.diskExpose.effect == 220056 && enemy.health == 9773 && caster.power == 80);
                map.tick(7600);
                assert(!enemy.tether.id && !ally.seesCreature(mine));
                map.tick(10100);
                assert(!enemy.diskExpose.effectId);
                break;
            case PlayerClass.spellslinger:
                caster.buff.spell = 47439;
                assert(castSpell(first) == CastResult.ok);
                map.tick(400);
                assert(enemy.health == 9829 && caster.power == 75);
                caster.nextCast = MonoTime.init;
                assert(castSpell(first) == CastResult.ok);
                map.tick(800);
                assert(caster.rapidStep == 2 && caster.power == 75);
                caster.nextCast = MonoTime.init;
                assert(castSpell(first) == CastResult.ok);
                map.tick(1200);
                assert(!caster.rapidStep && first !in caster.cooldowns);
                enemy.meleeDamage = 10;
                map.addThreat(enemy, caster, 10);
                caster.nextCast = MonoTime.init;
                assert(castSpell(second) == CastResult.ok);
                assert(caster.inVoid && caster.character.id !in enemy.threat && !ally.seesPlayer(caster.id));
                assert(castSpell(first) == CastResult.prerequisite);
                caster.nextCast = MonoTime.init;
                assert(castSpell(second) == CastResult.ok && !caster.inVoid && ally.seesPlayer(caster.id));
                assert(second in caster.cooldowns);
                break;
            default: assert(false);
        }
    }
}
