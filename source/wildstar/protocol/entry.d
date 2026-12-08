module wildstar.protocol.entry;

import std.algorithm : min;
import std.bitmanip : littleEndianToNative;
import std.exception : enforce;
import wildstar.world.map : WorldUnit, MapRequest, MapAction;
import wildstar.protocol.bits : BitReader, BitWriter;
import wildstar.protocol.movement : readMovement, writeCommand;
import wildstar.protocol.frame : encodeFrame, Packet;

@safe:

ubyte[] playerUnitCreate(const WorldUnit player, ushort realm)
{
    const c = player.character;
    BitWriter b;
    b.put!32(player.id);
    b.put!6(20); // player unit
    b.put!64(c.id);
    b.put!14(realm);
    b.wideString(c.choices.name);
    b.put!5(c.option.race);
    b.put!5(c.option.classId);
    b.put!2(c.option.sex);
    b.put!64(0); // group
    b.put!8(0); // affiliations
    b.wideString(""); // guild
    b.put!4(0); // guild type
    b.put!5(0); // guild IDs
    // The creation/roster count is wider than the unit model's six-bit count.
    auto count = min(c.choices.boneBits.length, 63);
    b.put!6(count);
    foreach (value; c.choices.boneBits[0 .. count])
        b.put!32(value);
    b.put!3(0); // PvP flags
    b.put!8(0); // premium tier
    b.put!14(0); // title

    b.put!8(0); // unit flags
    b.put!5(2); // two integer stats
    b.put!5(0); // health stat
    b.put!2(0); // integer
    b.put!32(player.health);
    b.put!5(10); // level stat
    b.put!2(0);
    b.put!32(1);
    b.put!32(player.senderTime);
    uint commandCount = 2; // position and facing
    foreach (ref cmd; player.activeMotion)
        if (cmd.length) ++commandCount;
    b.put!5(commandCount);
    b.put!5(2); // set position
    b.vector(player.location.position);
    b.put!1(0);
    b.put!5(14); // set rotation
    b.vector([player.location.yaw, 0f, 0f]);
    b.put!1(0);
    foreach (ref cmd; player.activeMotion)
        if (cmd.length) writeCommand(b, cmd);
    b.put!8(0); // properties
    b.put!7(0); // item visuals
    b.put!9(0); // active spells
    b.put!32(0); // spell ID
    b.put!14(c.option.faction);
    b.put!14(c.option.faction);
    b.put!32(0); // tagged by unit
    b.put!64(0); // tagged by group
    // Vendor prerequisite, decor identity, and cluster each use the empty union arm.
    foreach (i; 0 .. 3)
    {
        b.put!2(0);
        b.put!1(0);
    }
    b.put!14(0);
    b.put!17(0); // display override
    b.put!15(0); // outfit
    return encodeFrame(0x0262, b.bytes);
}

private ubyte[] initialPlayerState()
{
    BitWriter b;
    b.put!32(0); // inventory count
    foreach (i; 0 .. 15)
        b.put!64(0); // currencies
    b.put!64(0); // money trade limit
    foreach (i; 0 .. 5)
        b.put!32(0); // XP, rest XP, proficiencies and elder points
    b.put!3(0); // action set
    b.put!16(0); // augmentation bonus
    b.put!32(0);
    b.put!14(0);
    b.put!16(0); // reputations
    b.put!32(0); // pets
    b.put!32(3); // input key set
    b.put!16(0); // bind point
    b.put!32(uint.max); // no costume
    b.put!32(0); // attribute points
    b.put!32(0); // PvP flag cooldown
    b.put!6(0); // cached augments
    foreach (i; 0 .. 512)
        b.put!16(0); // supply satchel
    b.putFloat(0); // gear score
    b.put!1(0); // PvE realm
    b.put!32(0); // matching privileges
    b.put!32(0); // character entitlements
    return encodeFrame(0x025e, b.bytes);
}

ubyte[] unitDestroyed(uint unit)
{
    BitWriter b;
    b.put!32(unit);
    b.put!1(0);
    return encodeFrame(0x0355, b.bytes);
}

ubyte[] unitPathType(const WorldUnit player)
{
    BitWriter b;
    b.put!32(player.id);
    b.put!3(player.character.choices.path);
    return encodeFrame(0x08b8, b.bytes);
}

/// Each inner frame gets its own world envelope under the active session key.
ubyte[][] arrivalPackets(const WorldUnit player, ushort realm)
{
    BitWriter enter;
    enter.put!15(player.location.world);
    enter.vector(player.location.position);
    enter.putFloat(0);
    enter.putFloat(0);

    BitWriter owner;
    owner.put!32(player.id);
    owner.put!32(0);

    BitWriter settings;
    settings.put!2(0); // difficulty
    settings.put!32(0); // prime level
    settings.put!8(0); // flags
    settings.put!32(100); // movement interval in milliseconds

    BitWriter control;
    control.put!32(player.id); // one movement grant per arrival, ticket equals unit ID
    control.put!1(1); // rebuild movement
    control.put!32(player.id);

    BitWriter path;
    path.put!3(player.character.choices.path);
    foreach (i; 0 .. 4)
        path.put!32(0); // path XP
    path.put!4(1u << player.character.choices.path);
    path.putFloat(0);

    return [encodeFrame(0x00ad, enter.bytes), playerUnitCreate(player, realm),
        encodeFrame(0x019b, owner.bytes), unitPathType(player),
        encodeFrame(0x00f1, settings.bytes), encodeFrame(0x0636, control.bytes),
        initialPlayerState(), encodeFrame(0x06bc, path.bytes)];
}

MapRequest readMapRequest(Packet inner)
{
    auto body = inner.body;
    switch (inner.opcode)
    {
        case 0x0635:
            enforce(body.length == 4, "Malformed movement control receipt");
            return MapRequest(MapAction.controlReceipt, littleEndianToNative!uint(body[0 .. 4]));
        case 0x00f2:
            enforce(body.length == 2, "Malformed world-ready message");
            return MapRequest(MapAction.ready, 0, cast(ushort)BitReader(body).get!15());
        case 0x0637:
            return MapRequest(MapAction.movement, 0, 0, readMovement(body));
        case 0x063a:
            enforce(body.length == 4, "Malformed zone change");
            auto reader = BitReader(body);
            reader.skip(15); // previous zone
            return MapRequest(MapAction.zoneChange, 0, cast(ushort)reader.get!15());
        case 0x00bf:
            enforce(body.length == 1, "Malformed logout request");
            return MapRequest(body[0] & 1 ? MapAction.logoutStart : MapAction.logoutCancel);
        case 0x00c0:
            enforce(!body.length, "Malformed logout confirmation");
            return MapRequest(MapAction.logoutConfirm);
        default:
            return MapRequest.init; // other gameplay systems are not yet simulated
    }
}

ubyte[] entryComplete() { return encodeFrame(0x0061, null); }

ubyte[] logoutCountdown()
{
    // Zero duration and empty signature bonuses: 32 duration bits, one flag,
    // two 32-bit counters, then 15 character and 19 account currency amounts.
    return encodeFrame(0x0092, new ubyte[(32 + 1 + 64 + 34 * 64 + 7) / 8]);
}

ubyte[] returnToRoster() { return encodeFrame(0x0594, [cast(ubyte)1]); }
