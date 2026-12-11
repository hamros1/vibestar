module wildstar.protocol.combat;

import std.exception : enforce;
import wildstar.protocol.loot : writeItem;
import wildstar.protocol.bits : BitReader, BitWriter;
import wildstar.protocol.frame : encodeFrame, Packet;
import wildstar.world.combat;
import wildstar.world.character : CharacterLocation;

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
uint readActionSet(Packet packet, uint classId, uint level, out ActionSet set)
{
    auto r = BitReader(packet.body);
    auto count = r.get!4();
    uint result = count == 12 ? 1 : 0x16;
    set.slots[] = 0;
    foreach (i; 0 .. count)
    {
        auto base = r.get!32();
        if (!base) continue;
        if (abilityFor(classId, base, level) is null) result = 3;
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
        if ((abilityFor(classId, base, level) is null) || tier != 1) result = 0x29;
    }
    auto amps = r.get!7();
    r.skip(amps * 16);
    if (amps) result = 0x20;
    enforce(r.remaining < 8, "Unexpected action-set fields");
    return result;
}

private ulong abilityGuid(uint player, uint classId, uint base) @safe
{
    foreach (i, ref ability; kitFor(classId).abilities)
        if (ability.base == base)
        {
            // Reserve the innate item's GUID even as the book grows beyond twelve abilities.
            auto index = i < innateSlot ? i : i + 1;
            return (cast(ulong)index << 48) | player;
        }
    assert(false, "Unknown ability in action set");
}

// The cast request addresses the ability inventory by bag index. Keep it aligned
// with LAS slots even when the player swaps or removes shortcuts.
ubyte[][] abilityItems(uint player, uint classId, ActionSet before, ActionSet after)
{
    ubyte[][] frames;
    foreach (slot, base; before.slots)
        if (base && after.slots[slot] != base)
        {
            BitWriter item;
            item.put!64(abilityGuid(player, classId, base));
            item.put!6(0x31);
            frames ~= encodeFrame(0x148, item.bytes);
        }
    foreach (slot, base; after.slots)
        if (base && before.slots[slot] != base)
        {
            BitWriter item;
            writeItem(item, abilityGuid(player, classId, base), base, 4, cast(uint)slot);
            frames ~= encodeFrame(0x111, item.bytes);
        }
    return frames;
}

ubyte[] abilityBook(uint classId, uint level)
{
    BitWriter book;
    auto kit = kitFor(classId);
    uint count;
    foreach (ref ability; kit.abilities) if (ability.requiredLevel <= level) ++count;
    book.put!32(count);
    foreach (ref ability; kit.abilities)
    {
        if (ability.requiredLevel > level) continue;
        book.put!18(ability.base);
        book.put!4(1);
        book.put!3(0);
    }
    return encodeFrame(0x1a0, book.bytes);
}

ubyte[][] learnedAbilities(uint classId, uint previous, uint level)
{
    ubyte[][] frames;
    auto kit = kitFor(classId);
    if (!kit) return frames;
    foreach (ref ability; kit.abilities)
    {
        if (ability.requiredLevel <= previous || ability.requiredLevel > level) continue;
        if (!frames.length) frames ~= abilityBook(classId, level);
        if (ability.charges) frames ~= abilityCharges(ability.spell, ability.charges);
    }
    return frames;
}

ubyte[][] starterActionBar(uint player, uint classId, uint level, ActionSet set)
{
    BitWriter item;
    writeItem(item, (ulong(innateSlot) << 48) | player, kitFor(classId).innate.base, 4, innateSlot);
    return abilityItems(player, classId, ActionSet.init, set) ~
        [encodeFrame(0x111, item.bytes)] ~ learnedAbilities(classId, 0, level) ~ [actionBar(set), startingStance()];
}

ubyte[] startingStance()
{
    return encodeFrame(0x19f, [ubyte(0)]); // index zero in Class.tbl
}

ubyte[] creatureTarget(uint unit, uint target, uint threat)
{
    BitWriter b;
    b.put!32(unit);
    b.put!32(target);
    b.put!32(threat);
    return encodeFrame(0x908, b.bytes);
}

ubyte[] combatState(uint player, bool fighting)
{
    BitWriter b;
    b.put!32(player);
    b.put!1(fighting);
    return encodeFrame(0x89a, b.bytes);
}

ubyte[] castFailed(uint clientId, CastResult result, uint spell)
{
    BitWriter b;
    b.put!32(clientId);
    b.put!18(spell);
    b.put!9(result);
    return encodeFrame(0x7fc, b.bytes);
}

ubyte[] resourceChanged(uint unit, uint stat, uint power)
{
    BitWriter b;
    b.put!32(unit);
    b.put!5(stat);
    if (stat == 20 || stat == 21)
    {
        b.put!32(power);
        return encodeFrame(0x938, b.bytes);
    }
    b.putFloat(power);
    return encodeFrame(0x935, b.bytes);
}

ubyte[] castConfirmed(const ref CombatHit hit)
{
    BitWriter b;
    b.put!32(hit.request.clientId);
    b.put!32(hit.id);
    b.put!32(hit.primary);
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

ubyte[] abilityCharges(uint spell, uint remaining)
{
    BitWriter b;
    b.put!18(spell);
    b.put!32(remaining);
    return encodeFrame(0x914, b.bytes);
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

ubyte[] creatureControl(uint unit, ControlEffect effect, bool applied)
{
    BitWriter b;
    b.put!32(unit);
    b.put!5(effect.state);
    if (!applied) b.put!32(effect.castId);
    b.put!32(effect.id);
    if (!applied) b.put!1(1);
    return encodeFrame(applied ? 0x87f : 0x880, b.bytes);
}

ubyte[][] chargeThreshold(const ref CombatHit hit)
{
    ubyte[][] frames;
    BitWriter b;
    if (hit.begin)
    {
        b.put!18(hit.spell);
        b.put!18(hit.spell);
        b.put!18(0);
        b.put!32(hit.id);
        frames ~= encodeFrame(0x816, b.bytes);
    }
    else if (hit.finish)
    {
        b.put!18(hit.spell);
        b.put!1(hit.cooldown != 0);
        frames ~= encodeFrame(0x814, b.bytes);
    }
    else if (hit.chargeStage)
    {
        b.put!18(hit.spell);
        b.put!8(hit.chargeStage - 1);
        frames ~= encodeFrame(0x817, b.bytes);
    }
    return frames;
}

private void writeTelegraphs(ref BitWriter b, const ref CombatHit hit)
{
    import std.math : cos, sin;
    // Gamma Rays has three parallel beams, each with its own client telegraph.
    auto count = hit.telegraph == 310 ? 3 : (hit.telegraph != 0 ? 1 : 0);
    b.put!8(count);
    foreach (i; 0 .. count)
    {
        b.put!16(hit.telegraph + i);
        b.put!32(hit.caster);
        b.put!8(3);
        float[3] position = hit.origin.position;
        if (count == 3)
        {
            float offset = i == 1 ? 1.2f : i == 2 ? -1.2f : 0;
            position[0] += offset * cos(hit.origin.yaw);
            position[2] -= offset * sin(hit.origin.yaw);
        }
        b.vector(position);
        b.putFloat(hit.origin.yaw);
        b.putFloat(0);
    }
}

private ubyte[] spellStart(const ref CombatHit hit)
{
    BitWriter start;
    start.put!32(hit.id);
    start.put!18(hit.spell);
    start.put!18(0); // root and parent spells
    start.put!18(0);
    start.put!32(hit.caster);
    start.put!16(0);
    start.put!32(hit.primary);
    start.vector(hit.origin.position);
    start.putFloat(hit.origin.yaw);
    start.put!8(0); // extra positions
    writeTelegraphs(start, hit);
    start.put!1(1); // player initiated
    start.put!1(0);

    return encodeFrame(0x7ff, start.bytes);
}

private void writeActiveEffect(ref BitWriter go, uint tableId, uint effectId, uint duration)
{
    go.put!19(tableId);
    go.put!32(effectId);
    go.put!32(0); // delay
    go.put!32(duration);
    go.put!2(0);
    go.put!1(0);
}

private ubyte[] spellGo(const ref CombatHit hit, InnateBuff buff = InnateBuff.init)
{
    BitWriter go;
    go.put!32(hit.id);
    go.put!1(0);
    go.vector(hit.destination.position);
    go.put!8(hit.impacts.length);
    foreach (i, impact; hit.impacts)
    {
        go.put!32(impact.target);
        go.put!8(i);
        go.put!8(i == 0 ? 1 : 0);
        go.put!16(impact.control.id ? impact.control.stacks : buff.stacks);
        go.put!4(impact.critical ? 1 : 2);
        go.put!8(buff.secondEffectId ? 2 : (impact.control.id != 0 || buff.effectId != 0));
        if (buff.effectId) writeActiveEffect(go, buff.effect, buff.effectId, buff.remainingMs);
        else if (impact.control.id)
            writeActiveEffect(go, impact.control.tableId, impact.control.id, cast(uint)(impact.control.expiresAt - hit.time));
        if (buff.secondEffectId) writeActiveEffect(go, buff.secondEffect, buff.secondEffectId, buff.remainingMs);
    }
    go.put!8(0); // extra positions
    writeTelegraphs(go, hit);
    go.put!8(0); // missiles
    go.put!8(0xff); // final phase

    return encodeFrame(0x7f4, go.bytes);
}

ubyte[][] innateBuffState(uint player, CharacterLocation location, InnateBuff buff, bool enabled)
{
    ubyte[][] frames;
    if (buff.spell == 38784)
    {
        // The stealth prerequisite uses the replicated unit state as well as its buff.
        BitWriter state;
        state.put!32(player);
        state.put!1(enabled);
        frames ~= encodeFrame(0x8f5, state.bytes);
    }
    if (buff.spell == 76766)
    {
        BitWriter armor;
        armor.put!32(player);
        armor.put!5(21); // interrupt armor
        armor.put!32(enabled ? 1 : 0);
        frames ~= encodeFrame(0x938, armor.bytes);
    }
    BitWriter b;
    if (!enabled)
    {
        b.put!32(buff.castId);
        b.put!32(player);
        BitWriter finish;
        finish.put!32(buff.castId);
        return frames ~ [ encodeFrame(0x813, b.bytes), encodeFrame(0x7fe, finish.bytes)];
    }
    CombatHit hit;
    hit.id = buff.castId;
    hit.spell = buff.spell;
    hit.primary = player;
    hit.caster = buff.caster ? buff.caster : player;
    hit.origin = hit.destination = location;
    hit.impacts = [Impact(player, 0, 0, location)];
    b.put!32(1);
    b.put!32(buff.castId);
    b.put!32(player);
    b.put!32(0);
    return frames ~ [ spellStart(hit), spellGo(hit, buff), encodeFrame(0x80f, b.bytes)];
}

private ubyte[] damageLog(const ref CombatHit hit, const ref Impact impact, uint amount, bool multi)
{
    BitWriter damage;
    damage.put!6(multi ? 6 : 3);
    damage.put!32(amount);
    damage.put!32(amount); // before mitigation
    foreach (i; 0 .. 4) damage.put!32(0); // shield, absorb, overkill, glance
    damage.put!1(0); // vulnerable
    damage.put!1(!impact.health && (multi || !impact.multiDamage)); // killed
    damage.put!1(0); // periodic
    damage.put!3(hit.school);
    damage.put!8(8); // damage effect
    damage.put!32(hit.caster);
    damage.put!32(impact.target);
    damage.put!18(hit.spell);
    damage.put!4(impact.critical ? 1 : 2);
    return encodeFrame(0x247, damage.bytes);
}

ubyte[] deflectLog(uint attacker, uint target)
{
    BitWriter b;
    b.put!6(17);
    b.put!1(0);
    b.put!32(attacker);
    b.put!32(target);
    b.put!18(0); // practice creature's ordinary melee swing
    b.put!4(0); // avoid
    return encodeFrame(0x247, b.bytes);
}

private ubyte[] healLog(const ref CombatHit hit, uint target, uint amount, uint overheal, bool multi)
{
    BitWriter b;
    b.put!6(multi ? 13 : 12);
    b.put!32(amount);
    b.put!32(overheal);
    b.put!32(0);
    b.put!8(10);
    b.put!32(hit.caster);
    b.put!32(target);
    b.put!18(hit.spell);
    b.put!4(2);
    return encodeFrame(0x247, b.bytes);
}

ubyte[][] abilityHit(const ref CombatHit hit)
{
    ubyte[][] frames;
    if (hit.begin) frames ~= spellStart(hit);
    if (hit.resolve) frames ~= spellGo(hit);
    foreach (impact; hit.impacts)
    {
        if (hit.beneficial || impact.friendly)
        {
            if (impact.healing || impact.overheal)
                frames ~= healLog(hit, impact.target, impact.healing, impact.overheal, false);
            if (impact.multiHealing || impact.multiOverheal)
                frames ~= healLog(hit, impact.target, impact.multiHealing, impact.multiOverheal, true);
            continue;
        }
        if ((!impact.damage && impact.control.id) || hit.spell == 34355 || hit.spell == 38803 || hit.spell == 42676) continue; // Gate only applies control
        frames ~= damageLog(hit, impact, impact.damage, false);
        if (impact.multiDamage) frames ~= damageLog(hit, impact, impact.multiDamage, true);
        frames ~= healthChanged(impact.target, impact.health);
    }
    if (hit.finish)
    {
        BitWriter finish;
        finish.put!32(hit.id);
        frames ~= encodeFrame(0x7fe, finish.bytes);
    }
    return frames;
}
