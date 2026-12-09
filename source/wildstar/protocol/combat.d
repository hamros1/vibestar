module wildstar.protocol.combat;

import std.exception : enforce;
import wildstar.protocol.bits : BitReader, BitWriter;
import wildstar.protocol.frame : encodeFrame, Packet;
import wildstar.world.combat;

@safe:

enum castAtUnit = 0x009a;
enum castButton = 0x04db;
enum targetSelect = 0x0185;

uint readTarget(Packet packet)
{
    enforce(packet.body.length == 4, "Invalid target selection");
    return BitReader(packet.body).get!32();
}

CastRequest readCast(Packet packet)
{
    CastRequest request;
    request.hasClientId = packet.opcode == castAtUnit;
    enforce(packet.body.length == (request.hasClientId ? 11 : 7), "Invalid spell cast length");
    auto r = BitReader(packet.body);
    if (request.hasClientId) request.clientId = r.get!32();
    request.slot = cast(ushort)r.get!16();
    request.target = r.get!32();
    auto pressed = r.get!1();
    request.released = !request.hasClientId && !pressed;
    return request;
}

void writeStarterItem(ref BitWriter item, ulong guid, uint entryId, uint location, uint slot)
{
    item.put!64(guid);
    item.put!64(0); // maker
    item.put!18(entryId);
    item.put!9(location);
    item.put!32(slot);
    item.put!32(1); // stack
    item.put!32(0); // charges
    item.put!64(0); // circuit
    item.put!32(0); // runes
    item.put!64(0); // imbuements
    item.putFloat(0); // durability
    item.put!32(0); // dye
    item.put!8(0); // flags
    foreach (i; 0 .. 3) item.put!32(0); // time limits
    foreach (i; 0 .. 2) // return prices
    {
        item.put!3(0);
        item.put!32(0);
        item.put!32(0);
    }
    item.put!18(0); // power core
    item.put!3(0); // chips
    item.put!4(0); // glyphs
    item.put!6(0); // trade partners
    item.put!32(0); // requirements
    item.put!6(0x31); // initial inventory
}

/// The ability inventory supplies the spell at bag index zero. The book supplies
/// its tier, and the active action set puts the ability on the first class button.
ubyte[][] starterActionBar(uint player)
{
    BitWriter item;
    writeStarterItem(item, player, shredBase, 4, 0);

    BitWriter book;
    book.put!32(1);
    book.put!18(shredBase);
    book.put!4(1); // learned tier
    book.put!3(0); // action set

    BitWriter bar;
    bar.put!3(0);
    bar.put!2(1); // unlocked
    bar.put!6(1); // Ok
    bar.put!6(1);
    bar.put!4(4); // spellbook-item shortcut; object ID is the Spell4Base row
    bar.put!9(4);
    bar.put!32(0); // slot
    bar.put!32(shredBase);
    return [encodeFrame(0x111, item.bytes), encodeFrame(0x1a0, book.bytes), encodeFrame(0x19d, bar.bytes)];
}

ubyte[] castFailed(uint clientId, CastResult result)
{
    BitWriter b;
    b.put!32(clientId);
    b.put!18(shredSpell);
    b.put!9(result);
    return encodeFrame(0x7fc, b.bytes);
}

ubyte[] castConfirmed(const ref CombatHit hit)
{
    BitWriter b;
    b.put!32(hit.request.clientId);
    b.put!32(hit.id);
    b.put!32(hit.target);
    b.vector(hit.destination.position);
    b.putFloat(hit.origin.yaw);
    b.put!8(0);
    b.put!8(0);
    return encodeFrame(0x7fd, b.bytes);
}

ubyte[] healthChanged(uint unit, uint health)
{
    BitWriter b;
    b.put!32(unit);
    b.put!32(health);
    b.put!1(health == 0);
    return encodeFrame(0x937, b.bytes);
}

ubyte[] unitDeathState(uint unit, uint health = 0)
{
    BitWriter b;
    b.put!32(unit);
    b.put!1(health == 0);
    b.put!5(0);
    b.put!32(health); // health to restore on revival
    return encodeFrame(0x88c, b.bytes);
}

ubyte[] resurrectDialog(uint unit, bool dead)
{
    BitWriter b;
    b.put!32(unit);
    b.put!32(0); // cost
    b.put!32(0); // death penalty in milliseconds
    b.put!1(dead);
    b.put!8(dead ? holocrypt : 0);
    b.put!1(0); // no spellcaster offer
    b.put!32(0); // wake-here cooldown
    b.put!32(0); // no forced release
    return encodeFrame(0x01b3, b.bytes);
}

bool requestsHolocrypt(Packet packet, uint unit)
{
    enforce(packet.body.length == 9, "Malformed resurrection request");
    auto r = BitReader(packet.body);
    auto target = r.get!32();
    auto option = r.get!7();
    auto argument = r.get!32();
    return target == unit && option == holocrypt && argument == 0;
}

ubyte[] playerHealthChanged(uint unit, uint health)
{
    BitWriter b;
    b.put!32(unit);
    b.put!32(health);
    b.put!18(0);
    return encodeFrame(0x92f, b.bytes);
}

ubyte[] shredCooldown()
{
    BitWriter b;
    b.put!3(1); // individual spell
    b.put!18(shredSpell);
    b.put!32(shredSpell);
    b.put!32(shredCooldownMs);
    return encodeFrame(0x804, b.bytes);
}

ubyte[][] shredHit(const ref CombatHit hit)
{
    BitWriter start;
    start.put!32(hit.id);
    start.put!18(shredSpell);
    start.put!18(0); // root and parent spells
    start.put!18(0);
    start.put!32(hit.caster);
    start.put!16(0);
    start.put!32(hit.target);
    start.vector(hit.origin.position);
    start.putFloat(hit.origin.yaw);
    start.put!8(0); // extra positions
    start.put!8(0); // telegraphs
    start.put!1(1); // player initiated
    start.put!1(0);

    BitWriter go;
    go.put!32(hit.id);
    go.put!1(0);
    go.vector(hit.destination.position);
    go.put!8(1); // one hit target
    go.put!32(hit.target);
    go.put!8(0); // target index
    go.put!8(1); // primary
    go.put!16(1); // instances
    go.put!4(2); // hit
    go.put!8(0); // persistent effects
    foreach (i; 0 .. 3) go.put!8(0); // positions, telegraphs, missiles
    go.put!8(0xff); // final phase

    BitWriter damage;
    damage.put!6(3); // direct damage
    damage.put!32(hit.damage);
    damage.put!32(hit.damage); // before mitigation
    foreach (i; 0 .. 4) damage.put!32(0); // shield, absorb, overkill, glance
    damage.put!1(0); // vulnerable
    damage.put!1(hit.health == 0); // killed
    damage.put!1(0); // periodic
    damage.put!3(1); // physical
    damage.put!8(8); // damage effect
    damage.put!32(hit.caster);
    damage.put!32(hit.target);
    damage.put!18(shredSpell);
    damage.put!4(2); // normal hit

    BitWriter finish;
    finish.put!32(hit.id);
    return [encodeFrame(0x7ff, start.bytes), encodeFrame(0x7f4, go.bytes),
        encodeFrame(0x247, damage.bytes), healthChanged(hit.target, hit.health),
        encodeFrame(0x7fe, finish.bytes)];
}
