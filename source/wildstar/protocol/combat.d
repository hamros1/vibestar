module wildstar.protocol.combat;

import std.exception : enforce;
import wildstar.protocol.loot : writeItem;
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

enum actionSetRequest = 0xb1;

ubyte[] actionBar(ActionSet set, uint result = 1)
{
    BitWriter b;
    b.put!3(0);
    b.put!2(1);
    b.put!6(result);
    b.put!6(set.slots.length);
    foreach (slot, base; set.slots)
    {
        b.put!4(base ? 4 : 0);
        b.put!9(base ? 4 : 300);
        b.put!32(slot);
        b.put!32(base);
    }
    return encodeFrame(0x19d, b.bytes);
}

// Build 16042 submits twelve slots. Slots 0–7 hold class abilities.
uint readActionSet(Packet packet, uint level, out ActionSet set)
{
    auto r = BitReader(packet.body);
    auto count = r.get!4();
    uint result = count == 12 ? 1 : 0x16;
    set.slots[] = 0;
    foreach (i; 0 .. count)
    {
        auto base = r.get!32();
        if (!base) continue;
        if (base != shredBase && base != impaleBase) result = 3;
        else if (i >= set.slots.length || level < slotLevels[i]) result = 0x18;
        else
        {
            foreach (bound; set.slots) if (bound == base) result = 0x0d;
            set.slots[i] = base;
        }
    }
    if (r.get!3() != 0) result = 0x28;
    foreach (i; 0 .. r.get!5()) // tier changes
    {
        uint base = r.get!18(), tier = r.get!8();
        if ((base != shredBase && base != impaleBase) || tier != 1) result = 0x29;
    }
    auto amps = r.get!7();
    r.skip(amps * 16);
    if (amps) result = 0x20;
    enforce(r.remaining < 8, "Unexpected action-set fields");
    return result;
}

private ulong abilityGuid(uint player, uint base) @safe
{
    return base == shredBase ? player : (1UL << 48) | player;
}

// The cast request addresses the ability inventory by bag index. Keep it aligned
// with LAS slots even when the player swaps or removes shortcuts.
ubyte[][] abilityItems(uint player, ActionSet before, ActionSet after)
{
    ubyte[][] frames;
    foreach (slot, base; before.slots)
        if (base && after.slots[slot] != base)
        {
            BitWriter item;
            item.put!64(abilityGuid(player, base));
            item.put!6(0x31);
            frames ~= encodeFrame(0x148, item.bytes);
        }
    foreach (slot, base; after.slots)
        if (base && before.slots[slot] != base)
        {
            BitWriter item;
            writeItem(item, abilityGuid(player, base), base, 4, cast(uint)slot);
            frames ~= encodeFrame(0x111, item.bytes);
        }
    return frames;
}

ubyte[][] starterActionBar(uint player, ActionSet set)
{
    ActionSet empty;
    empty.slots[] = 0;
    BitWriter book;
    book.put!32(2);
    foreach (base; [shredBase, impaleBase])
    {
        book.put!18(base);
        book.put!4(1);
        book.put!3(0);
    }
    return abilityItems(player, empty, set) ~ [encodeFrame(0x1a0, book.bytes), actionBar(set)];
}

ubyte[] castFailed(uint clientId, CastResult result, uint spell)
{
    BitWriter b;
    b.put!32(clientId);
    b.put!18(spell);
    b.put!9(result);
    return encodeFrame(0x7fc, b.bytes);
}

ubyte[] suitPowerChanged(uint unit, uint power)
{
    BitWriter b;
    b.put!32(unit);
    b.put!5(5); // Resource3
    b.putFloat(power);
    return encodeFrame(0x935, b.bytes);
}

ubyte[] castConfirmed(const ref CombatHit hit)
{
    BitWriter b;
    b.put!32(hit.request.clientId);
    b.put!32(hit.id);
    b.put!32(hit.impacts[0].target);
    b.vector(hit.impacts[0].destination.position);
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

ubyte[] abilityCooldown(uint spell, uint milliseconds)
{
    BitWriter b;
    b.put!3(1); // individual spell
    b.put!18(spell);
    b.put!32(spell);
    b.put!32(milliseconds);
    return encodeFrame(0x804, b.bytes);
}

private void writeTelegraphs(ref BitWriter b, const ref CombatHit hit)
{
    b.put!8(hit.spell == impaleSpell ? 1 : 0);
    if (hit.spell == impaleSpell)
    {
        b.put!16(2102); // TelegraphDamage for tier-one Impale
        b.put!32(hit.caster);
        b.put!8(3);
        b.vector(hit.origin.position);
        b.putFloat(hit.origin.yaw);
        b.putFloat(0);
    }
}

ubyte[][] abilityHit(const ref CombatHit hit)
{
    BitWriter start;
    start.put!32(hit.id);
    start.put!18(hit.spell);
    start.put!18(0); // root and parent spells
    start.put!18(0);
    start.put!32(hit.caster);
    start.put!16(0);
    start.put!32(hit.impacts[0].target);
    start.vector(hit.origin.position);
    start.putFloat(hit.origin.yaw);
    start.put!8(0); // extra positions
    writeTelegraphs(start, hit);
    start.put!1(1); // player initiated
    start.put!1(0);

    BitWriter go;
    go.put!32(hit.id);
    go.put!1(0);
    go.vector(hit.impacts[0].destination.position);
    go.put!8(hit.impacts.length);
    foreach (i, impact; hit.impacts)
    {
        go.put!32(impact.target);
        go.put!8(i);
        go.put!8(i == 0 ? 1 : 0);
        go.put!16(1);
        go.put!4(2);
        go.put!8(0);
    }
    go.put!8(0); // extra positions
    writeTelegraphs(go, hit);
    go.put!8(0); // missiles
    go.put!8(0xff); // final phase

    auto frames = [encodeFrame(0x7ff, start.bytes), encodeFrame(0x7f4, go.bytes)];
    foreach (impact; hit.impacts)
    {
        BitWriter damage;
        damage.put!6(3); // direct damage
        damage.put!32(impact.damage);
        damage.put!32(impact.damage); // before mitigation
        foreach (i; 0 .. 4) damage.put!32(0); // shield, absorb, overkill, glance
        damage.put!1(0); // vulnerable
        damage.put!1(impact.health == 0); // killed
        damage.put!1(0); // periodic
        damage.put!3(1); // physical
        damage.put!8(8); // damage effect
        damage.put!32(hit.caster);
        damage.put!32(impact.target);
        damage.put!18(hit.spell);
        damage.put!4(2); // normal hit
        frames ~= encodeFrame(0x247, damage.bytes);
        frames ~= healthChanged(impact.target, impact.health);
    }
    BitWriter finish;
    finish.put!32(hit.id);
    return frames ~ [encodeFrame(0x7fe, finish.bytes)];
}
