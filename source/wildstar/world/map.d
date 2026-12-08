module wildstar.world.map;

import std.exception : enforce;
import wildstar.world.character : Character, CharacterLocation;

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
private alias Observe = void delegate(PeerAction, WorldUnit, MovementBatch, bool);
private alias Hear = void delegate(WorldUnit, ChatLine);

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

    WorldUnit enter(Character character)
    {
        synchronized (this)
        {
            if (character.id in units)
                return null;
            enforce(lastUnit < uint.max, "World unit IDs exhausted");
            auto unit = new WorldUnit(this, ++lastUnit, character);
            units[character.id] = unit;
            return unit;
        }
    }

    private enum enterRadius = 128;
    private enum leaveRadius = 160;
    private enum sayRadius = 155;

    private static double distanceSquared(const WorldUnit a, const WorldUnit b) @safe
    {
        double squared = 0;
        foreach (i; 0 .. 3)
        {
            double delta = cast(double)a.currentLocation.position[i] - b.currentLocation.position[i];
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
            auto squared = distanceSquared(unit, other);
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
                    distanceSquared(speaker, listener) <= sayRadius * sayRadius)
                    listener.hear(speaker, line);
            }
        }
    }

    // The owner's entry-complete packet has already been queued.
    void show(WorldUnit unit, Observe observe, Hear hear)
    {
        synchronized (this)
        {
            unit.observe = observe;
            unit.hear = hear;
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
            unit.viewers = null;
            units.remove(unit.character.id);
        }
    }
}
