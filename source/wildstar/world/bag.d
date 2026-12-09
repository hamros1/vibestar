module wildstar.world.bag;

import wildstar.world.loot : BagItem, bagSlots;

enum BagAction { move, split, discard }

struct BagRequest
{
    BagAction action;
    uint from = bagSlots, to = bagSlots;
    ulong guid;
    uint count;
}

enum BagChange { invalid, unchanged, moved, swapped, split, merged, removed }

struct BagResult
{
    BagChange change;
    BagItem source, destination; // committed slots and stack counts
}
