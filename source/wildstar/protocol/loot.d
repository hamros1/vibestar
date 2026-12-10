module wildstar.protocol.loot;

import wildstar.protocol.bits : BitWriter;
import wildstar.protocol.frame : encodeFrame;
import wildstar.world.loot;

@safe:

enum lootItemRequest = 0x014f;
enum lootVacuum = 0x01ad;
enum lootReason = 0x0f;

void writeItem(ref BitWriter item, ulong guid, uint entryId, uint location, uint slot,
    uint count = 1, uint reason = 0x31)
{
    item.put!64(guid);
    item.put!64(0); // maker
    item.put!18(entryId);
    item.put!9(location);
    item.put!32(slot);
    item.put!32(count); // stack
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
    item.put!6(reason);
}

private void writeDrop(ref BitWriter b, const ref GroundLoot drop)
{
    b.put!32(drop.lootId);
    b.put!32(0); // Item2
    b.put!32(drop.item.itemId);
    b.put!32(1); // amount
    b.put!4(1); // can loot, no roll, no master looter, undelivered
    b.put!32(0); // roll time
    b.put!64(0); // random circuit
    b.put!32(0); // random glyph
    b.put!32(drop.item.quality);
    b.put!32(0); // eligible master looters
}

ubyte[] availableLoot(const ref GroundLoot drop)
{
    BitWriter b;
    b.put!32(drop.sourceId);
    b.put!32(0); // independent ground container
    b.put!1(0); // keep the server's item ID for collection
    b.put!32(1);
    writeDrop(b, drop);
    return encodeFrame(0x07f2, b.bytes);
}

ubyte[] lootTaken(const ref GroundLoot drop, uint player)
{
    BitWriter b;
    b.put!32(drop.sourceId);
    b.put!32(player);
    writeDrop(b, drop);
    return encodeFrame(0x08a5, b.bytes);
}

ubyte[] lootRemoved(uint source)
{
    BitWriter b;
    b.put!32(source);
    return encodeFrame(0x08a1, b.bytes);
}

ubyte[] bagChanged(Pickup pickup, uint reason = lootReason)
{
    BitWriter b;
    auto item = pickup.item;
    if (pickup.result == PickupResult.stacked)
    {
        b.put!64(item.guid);
        b.put!32(item.count);
        b.put!6(reason);
        return encodeFrame(0x017f, b.bytes);
    }
    writeItem(b, item.guid, item.itemId, item.location, item.slot, item.count, reason);
    return encodeFrame(0x0111, b.bytes);
}

ubyte[] inventoryFull() { return encodeFrame(0x0106, [cast(ubyte)0x1b]); }
