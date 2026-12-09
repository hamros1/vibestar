module wildstar.protocol.movement;

import std.exception : enforce;
import std.math : isFinite;
import wildstar.world.map : MovementBatch, MovementCommand, MovementKind, WorldUnit;
import wildstar.world.creature : CreatureSpawn;
import wildstar.protocol.bits : BitReader, BitWriter;
import wildstar.protocol.frame : encodeFrame;

@safe:

/// Send the remaining portion of a walk, including to a viewer arriving mid-leg.
ubyte[] creatureMovement(const ref CreatureSpawn creature)
{
    BitWriter b;
    auto now = cast(uint)creature.sampleTime;
    b.put!32(creature.unitId);
    b.put!32(now);
    b.put!1(0); // keep the clock established by UnitCreate
    b.put!1(1); // server movement
    b.put!5(4);
    b.put!5(MovementKind.time);
    b.put!32(now);
    b.put!5(MovementKind.rotation);
    b.vector([creature.location.yaw, 0f, 0f]);
    b.put!1(0);
    b.put!5(MovementKind.state);
    b.put!32(creature.walking ? 2 : 0); // Move or idle
    if (creature.walking)
    {
        b.put!5(3); // SetPositionKeys
        b.put!10(2);
        b.put!32(now);
        b.put!32(cast(uint)creature.walkEnd);
        b.vector(creature.location.position);
        b.vector(creature.destination);
        b.put!2(0); // linear interpolation
        b.put!32(0); // elapsed offset
    }
    else
    {
        b.put!5(MovementKind.position);
        b.vector(creature.location.position);
    }
    b.put!1(0); // snap to the start of this command
    return encodeFrame(0x0638, b.bytes);
}

/// Snap a stopped player to the authoritative pose on death or revival.
ubyte[] playerPose(const WorldUnit player)
{
    BitWriter b;
    b.put!32(player.id);
    b.put!32(player.senderTime);
    b.put!1(1); // restart the movement clock
    b.put!1(1); // server movement
    b.put!5(6);
    b.put!5(MovementKind.time);
    b.put!32(player.senderTime);
    b.put!5(MovementKind.clearVelocity);
    b.put!1(0);
    b.put!5(MovementKind.clearMove);
    b.put!1(0);
    b.put!5(MovementKind.state);
    b.put!32(0);
    b.put!5(MovementKind.position);
    b.vector(player.location.position);
    b.put!1(0);
    b.put!5(MovementKind.rotation);
    b.vector([player.location.yaw, 0f, 0f]);
    b.put!1(0);
    return encodeFrame(0x0638, b.bytes);
}

/// Read the entire batch before making any change to a live unit.
MovementBatch readMovement(const(ubyte)[] body)
{
    enforce(body.length <= 2048, "Movement frame too large");
    auto reader = BitReader(body);
    MovementBatch batch;
    batch.time = reader.get!32();
    auto count = reader.get!32();
    enforce(count <= reader.remaining / 6, "Invalid movement command count");
    foreach (i; 0 .. count)
    {
        MovementCommand cmd;
        cmd.offset = reader.position;
        auto kind = reader.get!5();
        switch (kind)
        {
            case MovementKind.platform:
                cmd.platform = reader.get!32();
                break;
            case MovementKind.position:
            case MovementKind.rotation:
            case MovementKind.spin:
                foreach (ref component; cmd.vector)
                    component = reader.getFloat();
                if (kind == MovementKind.spin)
                    reader.skip(32 + 16 + 32); // duration, packed rate, offset
                reader.skip(1); // blend
                if (!isFinite(cmd.vector[0]) || !isFinite(cmd.vector[1]) || !isFinite(cmd.vector[2]))
                    continue;
                break;
            case MovementKind.time:
            case MovementKind.state:
            case MovementKind.mode:
                reader.skip(32);
                break;
            case MovementKind.velocity:
            case MovementKind.move:
                reader.skip(3 * 16 + 1);
                break;
            case MovementKind.clearVelocity:
            case MovementKind.clearMove:
                reader.skip(1);
                break;
            case MovementKind.faceUnit:
                reader.skip(32 + 1);
                break;
            case 3: // forced position keys
                auto positions = reader.get!10();
                reader.skip(positions * (32 + 3 * 32) + 2 + 32 + 1);
                continue;
            case 25: // forced state keys
                auto states = reader.get!8();
                reader.skip(states * (32 + 32) + 32);
                continue;
            default:
                return MovementBatch.init;
        }
        cmd.kind = cast(MovementKind)kind;
        cmd.wire = body;
        cmd.length = reader.position - cmd.offset;
        batch.commands ~= cmd;
    }
    enforce(reader.remaining < 8, "Trailing movement data");
    return batch;
}

void writeCommand(ref BitWriter writer, const ref MovementCommand cmd)
{
    auto reader = BitReader(cmd.wire, cmd.offset);
    foreach (i; 0 .. cmd.length)
        writer.put!1(reader.get!1());
}

/// The server count is five bits wide; keep longer client batches in order.
ubyte[][] unitMovement(uint unit, const MovementBatch batch, bool reset)
{
    import std.algorithm : min;
    ubyte[][] frames;
    const(MovementCommand)[] commands = batch.commands;
    // A continuation needs the most recent SetTime for its movement keys.
    // The usual client batch starts with one; otherwise the packet time applies.
    MovementCommand lastClock;
    while (commands.length)
    {
        bool repeatClock = lastClock.length != 0 && commands[0].kind != MovementKind.time;
        auto count = min(commands.length, repeatClock ? 30 : 31);
        BitWriter b;
        b.put!32(unit);
        b.put!32(batch.time);
        b.put!1(reset);
        b.put!1(0); // ServerMoved
        b.put!5(count + repeatClock);
        if (repeatClock) writeCommand(b, lastClock);
        foreach (ref cmd; commands[0 .. count])
        {
            writeCommand(b, cmd);
            if (cmd.kind == MovementKind.time) lastClock = cmd;
        }
        frames ~= encodeFrame(0x0638, b.bytes);
        commands = commands[count .. $];
        reset = false;
    }
    return frames;
}
