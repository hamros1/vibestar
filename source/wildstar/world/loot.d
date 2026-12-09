module wildstar.world.loot;

import wildstar.world.character : CharacterLocation;

enum bagSlots = 16;

struct LootTemplate
{
    uint itemId, stackLimit, quality;
}

struct GroundLoot
{
    uint sourceId, lootId;
    ulong characterId;
    ubyte[16] claimKey;
    CharacterLocation location;
    LootTemplate item;
    ulong expiresAt;
}

enum LootEvent { appeared, taken, disappeared }

struct BagItem
{
    ulong guid;
    uint itemId, slot, count;
}

enum PickupResult { full, added, stacked, alreadySaved }

struct Pickup
{
    PickupResult result;
    BagItem item;
}
