module wildstar.world.map;

import std.exception : enforce;
import core.time : MonoTime, seconds, msecs;
import std.algorithm : min;
import std.math : cos, sin;
import wildstar.world.combat;
import wildstar.world.character : Character, CharacterLocation;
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

enum MapEvent { none, entered, logoutStarted, left }

enum PeerAction { appeared, moved, disappeared }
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
    private CharacterLocation currentLocation;
    CharacterLocation location() const @safe { return currentLocation; }
    const uint health = 1000;

    private enum Phase { loading, spawned, loggingOut }
    private Phase phase;
    private bool hasControl;
    private bool onPlatform;

    private LocalMap map;
    private Observe observe;
    private ObserveCreature observeCreature;
    private ObserveHit observeHit;
    private ObserveHealth observeHealth;
    private MonoTime nextCast;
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
        currentLocation = character.location;
    }

    private alias ReportLocation = void delegate(CharacterLocation);

    private void changeZone(ushort zone, ReportLocation report)
    {
        if (zone && zone != currentLocation.zone)
        {
            auto next = currentLocation;
            next.zone = zone;
            report(next);
            synchronized (map)
                currentLocation = next;
        }
    }

    private void move(MovementBatch batch, ReportLocation report)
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
        if (next != currentLocation)
            report(next);

        // A joining viewer gets either the earlier create followed by this batch,
        // or a create that already includes this position, facing and motion.
        synchronized (map)
        {
            currentLocation = next;
            lastTime = batch.time;
            hasMoved = true;
            motion = nextMotion;
            map.updateVisibility(this, batch);
        }
    }

    MapEvent update(MapRequest request, ReportLocation report)
    {
        final switch (request.action)
        {
            case MapAction.ready:
                if (phase == Phase.loading)
                {
                    changeZone(request.zone, report);
                    phase = Phase.spawned;
                    return MapEvent.entered;
                }
                break;
            case MapAction.controlReceipt:
                enforce(request.controlTicket == id, "Movement receipt does not match this arrival");
                hasControl = true;
                break;
            case MapAction.movement:
                if (hasControl && phase != Phase.loading)
                    move(request.movement, report);
                break;
            case MapAction.zoneChange:
                if (hasControl && phase != Phase.loading)
                    changeZone(request.zone, report);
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
}

final class LocalMap
{
    private WorldUnit[ulong] units;
    private uint lastUnit;
    private uint lastCast;
    private CreatureSpawn[][ushort] creaturesByWorld;

    this(CreatureSpawn[] spawns)
    {
        foreach (spawn; spawns)
        {
            spawn.unitId = allocateUnitId();
            creaturesByWorld[spawn.location.world] ~= spawn;
        }
    }

    private uint allocateUnitId()
    {
        enforce(lastUnit < uint.max, "World unit IDs exhausted");
        return ++lastUnit;
    }

    WorldUnit enter(Character character)
    {
        synchronized (this)
        {
            if (character.id in units)
                return null;
            auto unit = new WorldUnit(this, allocateUnitId(), character);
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
    private void updateVisibility(WorldUnit unit, MovementBatch batch)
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
            else if (batch.commands.length)
            {
                other.observe(PeerAction.moved, unit, batch, *first);
                *first = false;
            }
        }

        auto creatures = unit.location.world in creaturesByWorld;
        if (creatures is null) return;
        foreach (ref creature; *creatures)
            updateCreatureVisibility(unit, creature, false);
    }

    private void updateCreatureVisibility(WorldUnit unit, const ref CreatureSpawn creature, bool movementChanged)
    {
        bool visible = (creature.unitId in unit.visibleCreatures) !is null;
        auto radius = visible ? leaveRadius : enterRadius;
        bool nearby = distanceSquared(unit.location, creature.location) <= radius * radius;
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
            foreach (world, creatures; creaturesByWorld)
                foreach (ref creature; creatures)
                {
                    if (creature.trainingTarget && creature.health < creature.maxHealth &&
                        MonoTime.currTime >= creature.recoverAt)
                    {
                        creature.health = creature.maxHealth;
                        foreach (viewer; units)
                            if (creature.unitId in viewer.visibleCreatures)
                                viewer.observeHealth(creature.unitId, creature.health);
                    }
                    if (!creature.wanderRadius) continue;
                    auto changed = creature.advance(milliseconds);
                    foreach (unit; units)
                        if (unit.location.world == world && unit.observeCreature !is null)
                            updateCreatureVisibility(unit, creature, changed);
                }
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
            player.selectedCreature = (target in player.visibleCreatures) !is null ? target : 0;
    }

    CastResult castShred(WorldUnit caster, CastRequest request)
    {
        synchronized (this)
        {
            if (caster.observeHit is null || caster.phase != WorldUnit.Phase.spawned ||
                caster.character.option.classId != stalkerClass) return CastResult.unknown;
            if (request.slot) return CastResult.invalidSlot;
            // Shred can name its caster in the cast packet. The client sends
            // the selected unit separately before the button press.
            if (!request.target || request.target == caster.id)
                request.target = caster.selectedCreature;
            if (request.target !in caster.visibleCreatures) return CastResult.noTarget;
            foreach (ref target; creaturesByWorld[caster.location.world])
            {
                if (target.unitId != request.target) continue;
                if (!target.trainingTarget) return CastResult.friendly;
                if (distanceSquared(caster.location, target.location) > shredRange * shredRange)
                    return CastResult.tooFar;
                auto dx = target.location.position[0] - caster.location.position[0];
                auto dz = target.location.position[2] - caster.location.position[2];
                if (-sin(caster.location.yaw)*dx - cos(caster.location.yaw)*dz < 0)
                    return CastResult.facing;
                auto now = MonoTime.currTime;
                if (now < caster.nextCast) return CastResult.cooldown;
                caster.nextCast = now + shredCooldownMs.msecs;
                // Training dummies survive at one health and recover after practice.
                auto damage = min(target.health - 1, shredDamage);
                target.health -= damage;
                target.recoverAt = now + 5.seconds;
                if (++lastCast == 0) ++lastCast;
                auto hit = CombatHit(lastCast, caster.id, target.unitId, damage, target.health,
                    caster.location, target.location, request);
                foreach (viewer; units)
                    if (target.unitId in viewer.visibleCreatures)
                        viewer.observeHit(hit, viewer is caster || (caster.id in viewer.viewers) !is null);
                return CastResult.ok;
            }
            return CastResult.noTarget;
        }
    }

    // The owner's entry-complete packet has already been queued.
    void show(WorldUnit unit, Observe observe, Hear hear, ObserveCreature observeCreature,
        ObserveHit observeHit, ObserveHealth observeHealth)
    {
        synchronized (this)
        {
            unit.observe = observe;
            unit.hear = hear;
            unit.observeCreature = observeCreature;
            unit.observeHit = observeHit;
            unit.observeHealth = observeHealth;
            updateVisibility(unit, MovementBatch.init);
        }
    }

    void leave(WorldUnit unit)
    {
        synchronized (this)
        {
            auto current = unit.character.id in units;
            if (!current || *current !is unit)
                return;
            foreach (other; units)
            {
                if (other.id in unit.viewers)
                {
                    other.viewers.remove(unit.id);
                    other.observe(PeerAction.disappeared, unit, MovementBatch.init, false);
                }
            }
            unit.observe = null;
            unit.hear = null;
            unit.observeCreature = null;
            unit.observeHit = null;
            unit.observeHealth = null;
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
        (hit, showCast) {}, (id, health) {});
    assert(events.length == 0);
    map.tick((1_000 + leg.walkEnd) / 2);
    map.tick(leg.walkEnd);
    assert(events == [PeerAction.appeared, PeerAction.moved]);
    map.leave(unit);
    map.tick(leg.walkEnd + 2_000);
    assert(events.length == 2);
}
