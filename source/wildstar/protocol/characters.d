module wildstar.protocol.characters;

import std.datetime.systime : Clock;
import std.exception : enforce;
import wildstar.world.character;
import wildstar.protocol.bits : BitReader, BitWriter;
import wildstar.protocol.frame : encodeFrame;

@safe:

NewCharacter readCreation(const(ubyte)[] body)
{
    auto reader = BitReader(body);
    NewCharacter draft;
    draft.creationId = reader.get!32();
    draft.name = reader.wideString();
    draft.path = reader.get!3();
    auto looks = reader.get!32();
    enforce(looks <= 256 && looks <= reader.remaining / 64, "Invalid appearance choice count");
    draft.lookIds = new uint[looks];
    draft.lookValues = new uint[looks];
    foreach (ref id; draft.lookIds)
        id = reader.get!32();
    foreach (ref value; draft.lookValues)
        value = reader.get!32();
    auto bones = reader.get!32();
    enforce(bones <= 256 && bones <= reader.remaining / 32, "Invalid bone count");
    draft.boneBits = new uint[bones];
    foreach (ref bits; draft.boneBits)
        bits = reader.get!32();
    enforce(reader.remaining < 8, "Trailing character creation data");
    return draft;
}

ubyte[] creationResult(CreateResult result)
{
    BitWriter body;
    body.put!64(result.characterId);
    body.put!32(0);
    body.put!6(result.status);
    return encodeFrame(0x00dc, body.bytes);
}

ubyte[] slotEntitlement()
{
    BitWriter body;
    body.put!32(1);
    body.put!32(12); // BaseCharacterSlots
    body.put!32(characterSlots);
    return encodeFrame(0x0968, body.bytes);
}

private void writeCharacter(ref BitWriter body, ushort realm, const ref Character c)
{
    body.put!64(c.id);
    body.wideString(c.choices.name);
    body.put!2(c.option.sex);
    body.put!5(c.option.race);
    body.put!5(c.option.classId);
    body.put!32(c.option.faction);
    body.put!32(1); // level
    body.put!32(0); // item visuals
    body.put!32(0); // equipped items
    body.put!15(c.location.world);
    body.put!15(c.location.zone);
    body.put!14(realm);
    body.vector(c.location.position);
    body.putFloat(c.location.yaw);
    body.putFloat(0); // pitch
    body.put!3(c.choices.path);
    body.put!1(0); // locked
    body.put!1(0); // rename required
    body.put!32(0); // costume mask
    body.put!4(0);  // costume entries
    body.put!32(c.choices.boneBits.length);
    foreach (bits; c.choices.boneBits)
        body.put!32(bits);
    body.put!32(0); // last logged out
}

ubyte[] characterList(ushort realm, const(Character)[] roster, const(uint)[] offered)
{
    BitWriter body;
    enum long windowsEpoch = 504_911_232_000_000_000L;
    body.put!64(Clock.currTime.stdTime - windowsEpoch);
    body.put!32(roster.length);
    foreach (ref c; roster)
        writeCharacter(body, realm, c);
    body.put!32(offered.length);
    foreach (id; offered)
        body.put!32(id);
    body.put!32(0); // disabled creation IDs
    body.put!14(realm);
    body.put!14(0); // removal identity (realm, character)
    body.put!64(0);
    body.put!32(0); // removal time
    body.put!32(0); // reservations
    body.put!32(characterSlots - roster.length);
    body.put!32(roster.length);
    body.put!14(0); // faction restriction
    body.put!1(0);  // level boost
    return encodeFrame(0x0117, body.bytes);
}

/// General selection failure keeps the client at the character roster.
ubyte[] selectionUnavailable()
{
    return encodeFrame(0x0162, [cast(ubyte)2]);
}

unittest
{
    import std.exception : assertThrown;
    BitWriter b;
    b.put!32(1);
    b.wideString("Pilot Nine");
    b.put!3(1);
    b.put!32(uint.max);
    assertThrown(readCreation(b.bytes));

    BitWriter truncated;
    truncated.put!32(1);
    truncated.wideString("Pilot Nine");
    truncated.put!3(1);
    truncated.put!32(0);
    truncated.put!32(1); // missing bone value
    assertThrown(readCreation(truncated.bytes));
}
