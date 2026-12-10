module wildstar.protocol.bag;

import std.exception : enforce;
import wildstar.protocol.bits : BitReader, BitWriter;
import wildstar.protocol.frame : Packet, encodeFrame;
import wildstar.protocol.loot : bagChanged;
import wildstar.world.bag;
import wildstar.world.loot : BagItem, Pickup, PickupResult, bagSlots, inventoryBag, inventoryEquipped;

@safe:

enum ushort itemMove = 0x182, itemSplit = 0x17d, itemDiscard = 0x149;
private enum splitReason = 0, playerRequested = 0x15;

private uint readSlot(ref BitReader b, out uint location)
{
    location = b.get!9();
    auto slot = b.get!32();
    return (location == inventoryBag || location == inventoryEquipped) && slot < bagSlots ? slot : bagSlots;
}

BagRequest readBagRequest(Packet p)
{
    BitReader b = BitReader(p.body);
    BagRequest request;
    switch (p.opcode)
    {
        case itemMove:
            request.action = BagAction.move;
            request.from = readSlot(b, request.fromLocation);
            request.to = readSlot(b, request.toLocation);
            break;
        case itemSplit:
            request.action = BagAction.split;
            ulong low = b.get!32();
            request.guid = low | (ulong(b.get!32()) << 32);
            request.to = readSlot(b, request.toLocation);
            request.count = b.get!32();
            break;
        case itemDiscard:
            request.action = BagAction.discard;
            request.from = readSlot(b, request.fromLocation);
            break;
        default: throw new Exception("Unknown bag operation");
    }
    enforce(b.remaining < 8, "Unexpected bag request length");
    return request;
}

private void writeDestination(ref BitWriter b, BagItem item)
{
    b.put!64(item.guid);
    b.put!64((item.location << 8) | item.slot);
}

private ubyte[] removed(BagItem item, uint reason)
{
    BitWriter b;
    b.put!64(item.guid);
    b.put!6(reason);
    return encodeFrame(0x148, b.bytes);
}

ubyte[][] bagUpdates(BagResult result)
{
    BitWriter b;
    auto src = result.source;
    auto dst = result.destination;
    final switch (result.change)
    {
        case BagChange.invalid:
            b.put!64(src.guid);
            b.put!32(0x1f); // ItemNotValidForSlot
            return [encodeFrame(0x56a, b.bytes)];
        case BagChange.unchanged: return null;
        case BagChange.moved:
            writeDestination(b, src);
            return [encodeFrame(0x569, b.bytes)];
        case BagChange.swapped:
            writeDestination(b, src);
            writeDestination(b, dst);
            return [encodeFrame(0x568, b.bytes)];
        case BagChange.split:
            return [bagChanged(Pickup(PickupResult.added, dst), splitReason),
                bagChanged(Pickup(PickupResult.stacked, src), splitReason)];
        case BagChange.merged:
            return [bagChanged(Pickup(PickupResult.stacked, dst), playerRequested),
                src.count ? bagChanged(Pickup(PickupResult.stacked, src), playerRequested) : removed(src, playerRequested)];
        case BagChange.removed:
            return [removed(src, playerRequested)];
    }
}
