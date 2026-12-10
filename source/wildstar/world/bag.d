module wildstar.world.bag;

import wildstar.world.loot : BagItem, GearPower, bagSlots, inventoryBag, inventoryEquipped;

enum BagAction { move, split, discard }

struct BagRequest
{
    BagAction action;
    uint from = bagSlots, to = bagSlots;
    ulong guid;
    uint count;
    uint fromLocation = inventoryBag, toLocation = inventoryBag;
}

enum BagChange { invalid, unchanged, moved, swapped, split, merged, removed }

struct BagResult
{
    BagChange change;
    BagItem source, destination; // committed slots and stack counts
    GearPower power; // total after a committed equipment change

    bool changedEquipment(BagRequest request) const pure @safe
    {
        return (change == BagChange.moved || change == BagChange.swapped) &&
            (request.fromLocation == inventoryEquipped || request.toLocation == inventoryEquipped);
    }
}
