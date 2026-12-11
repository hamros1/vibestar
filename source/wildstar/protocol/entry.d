module wildstar.protocol.entry;

import std.algorithm : min;
import std.bitmanip : littleEndianToNative;
import std.exception : enforce;
import wildstar.world.character : CharacterLocation;
import wildstar.world.creature : CreatureSpawn;
import wildstar.world.combat : Kit, kitFor, usesFocus, practiceFocus;
import wildstar.protocol.loot : writeItem;
import wildstar.world.loot : GroundLoot, BagItem, GearPower;
import wildstar.world.map : WorldUnit, MapRequest, MapAction, MovementCommand;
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
    writeUnitState(b, player.location, player.health, player.level, c.option.faction, 0,
        player.senderTime, player.activeMotion, player.maxHealth, kitFor(c.option.classId), player.resource, player.focus, player.gear, player.shield);
    return encodeFrame(0x0262, b.bytes);
}

ubyte[] creatureUnitCreate(const ref CreatureSpawn creature)
{
    BitWriter b;
    b.put!32(creature.unitId);
    b.put!6(creature.ownerUnitId ? 24 : 0); // pet or non-player unit
    b.put!18(creature.creatureId);
    if (creature.ownerUnitId)
    {
        b.put!32(creature.ownerUnitId);
        b.put!15(0);
        b.wideString("");
    }
    else b.put!8(0); // quest objective index
    writeUnitState(b, creature.location, creature.health, creature.level, creature.faction,
        creature.displayId, cast(uint)creature.sampleTime, null,
        creature.trainingTarget || creature.meleeDamage || creature.creatureId == 32944 || creature.creatureId == 42685 ? creature.maxHealth : 0);
    return encodeFrame(0x0262, b.bytes);
}

ubyte[] groundLootCreate(const ref GroundLoot drop)
{
    BitWriter b;
    b.put!32(drop.sourceId);
    b.put!6(5); // loot container
    b.put!18(17482); // build 16042 grey junk loot icon
    writeUnitState(b, drop.location, 1, 1, 219, 23902, 0, null);
    return encodeFrame(0x0262, b.bytes);
}

private void writeUnitState(ref BitWriter b, CharacterLocation location, uint health, uint level,
    uint faction, uint displayId, uint senderTime, const(MovementCommand)[] motion, uint maxHealth = 0, immutable(Kit)* kit = null, uint power = 0, uint focus = 0, GearPower gear = GearPower.init, uint shield = 0)
{
    b.put!8(0); // unit flags
    bool hasFocus = kit && usesFocus(kit.classId);
    b.put!5((kit !is null ? 3 : 2) + hasFocus + (gear.shieldCapacity > 0));
    b.put!5(0); // health stat
    b.put!2(0); // integer
    b.put!32(health);
    b.put!5(10); // level stat
    b.put!2(0);
    b.put!32(level);
    if (kit !is null)
    {
        b.put!5(kit.resourceStat);
        b.put!2(1); // float
        b.putFloat(power);
    }
    if (hasFocus)
    {
        b.put!5(1);
        b.put!2(1);
        b.putFloat(focus);
    }
    if (gear.shieldCapacity)
    {
        b.put!5(20);
        b.put!2(0);
        b.put!32(shield);
    }
    b.put!32(senderTime);
    uint commandCount = 2; // position and facing
    foreach (ref cmd; motion)
        if (cmd.length) ++commandCount;
    b.put!5(commandCount);
    b.put!5(2); // set position
    b.vector(location.position);
    b.put!1(0);
    b.put!5(14); // set rotation
    b.vector([location.yaw, 0f, 0f]);
    b.put!1(0);
    foreach (ref cmd; motion)
        if (cmd.length) writeCommand(b, cmd);
    bool hasGear = gear != GearPower.init;
    b.put!8((maxHealth ? 1 : 0) + (kit !is null ? 1 : 0) + hasFocus + (hasGear ? 2 : 0) + (gear.shieldCapacity > 0));
    if (maxHealth)
    {
        b.put!8(7); // maximum health, base and current property value
        b.putFloat(maxHealth);
        b.putFloat(maxHealth);
    }
    if (kit !is null)
    {
        b.put!8(kit.resourceStat + 7); // corresponding ResourceMax property
        b.putFloat(kit.maximum);
        b.putFloat(kit.maximum);
    }
    if (hasFocus)
    {
        b.put!8(5); // BaseFocusPool
        b.putFloat(practiceFocus);
        b.putFloat(practiceFocus);
    }
    if (hasGear) writeGear(b, gear);
    if (gear.shieldCapacity)
    {
        b.put!8(41);
        b.putFloat(gear.shieldCapacity);
        b.putFloat(gear.shieldCapacity);
    }
    b.put!7(0); // item visuals
    b.put!9(0); // active spells
    b.put!32(0); // spell ID
    b.put!14(faction);
    b.put!14(faction);
    b.put!32(0); // tagged by unit
    b.put!64(0); // tagged by group
    // Vendor prerequisite, decor identity, and cluster each use the empty union arm.
    foreach (i; 0 .. 3)
    {
        b.put!2(0);
        b.put!1(0);
    }
    b.put!14(0);
    b.put!17(displayId);
    b.put!15(0); // outfit
}

private void writeGear(ref BitWriter b, GearPower gear)
{
    foreach (i, rating; [gear.assault, gear.support])
    {
        b.put!8(35 + i); // UnitProperty2 AssaultRating and SupportRating
        b.putFloat(rating);
        b.putFloat(rating);
    }
}

ubyte[] propertyChanged(uint unit, uint property, float baseValue, float currentValue)
{
    BitWriter b;
    b.put!32(unit);
    b.put!8(1);
    b.put!8(property);
    b.putFloat(baseValue);
    b.putFloat(currentValue);
    return encodeFrame(0x93a, b.bytes);
}

ubyte[] gearProperties(uint unit, GearPower gear)
{
    BitWriter b;
    b.put!32(unit);
    b.put!8(2);
    writeGear(b, gear);
    return encodeFrame(0x93a, b.bytes);
}

private ubyte[] initialPlayerState(const WorldUnit player, const(BagItem)[] bag)
{
    BitWriter b;
    auto kit = kitFor(player.character.option.classId);
    b.put!32(bag.length + (kit !is null)); // equipped items and bag contents
    if (kit !is null)
    {
        // CharacterCreation equipment for build 16042. The stock HUD waits for slot 16.
        uint weapon = player.character.option.faction == 167 ? kit.exileWeapon : kit.dominionWeapon;
        writeItem(b, (1UL << 32) | player.id, weapon, 0, 16);
    }
    foreach (item; bag) writeItem(b, item.guid, item.itemId, item.location, item.slot, item.count);
    foreach (i; 0 .. 15)
        b.put!64(0); // currencies
    b.put!64(0); // money trade limit
    b.put!32(player.character.totalXp); // cumulative XP at arrival
    b.put!32(0); // rest XP
    b.put!32(kit !is null ? kit.proficiency : 0); // Class.StartingItemProficiencies
    b.put!64(0); // elder points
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

ubyte[] movementGrant(const WorldUnit player)
{
    BitWriter control;
    control.put!32(player.controlTicket);
    control.put!1(1); // rebuild movement
    control.put!32(player.id);
    return encodeFrame(0x0636, control.bytes);
}

ubyte[] endMovementControl() { return encodeFrame(0x0639, null); }

/// Each inner frame gets its own world envelope under the active session key.
ubyte[][] arrivalPackets(const WorldUnit player, ushort realm, const(BagItem)[] bag = null)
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

    BitWriter path;
    path.put!3(player.character.choices.path);
    foreach (i; 0 .. 4)
        path.put!32(0); // path XP
    path.put!4(1u << player.character.choices.path);
    path.putFloat(0);

    return [encodeFrame(0x00ad, enter.bytes), playerUnitCreate(player, realm),
        encodeFrame(0x019b, owner.bytes), unitPathType(player),
        encodeFrame(0x00f1, settings.bytes), movementGrant(player),
        initialPlayerState(player, bag), encodeFrame(0x06bc, path.bytes)];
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
