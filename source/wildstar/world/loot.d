module wildstar.world.loot;

import wildstar.world.character : CharacterLocation;

enum bagSlots = 16;
enum inventoryEquipped = 0u, inventoryBag = 1u;

struct GearPower
{
    float assault = 0, support = 0;
    uint shieldCapacity;
}

struct EquipmentTemplate
{
    uint itemId, slot, minLevel;
    GearPower power;
}

// Build 16042 Item2 88041, Item2Type 301 and ItemSlot 60. GameFormula 549
// gives 3.6 * item level 9. Formula 1265 splits the balanced rating equally.
immutable equipmentTemplates = [
    EquipmentTemplate(88041, 10, 5, GearPower(20.0475f, 20.0475f)),
    // Scout's Resonant Aegis. Build 16042 identifies the slot and level. The capacity is practice tuning.
    EquipmentTemplate(9635, 15, 6, GearPower(0, 0, 250))
];

immutable(EquipmentTemplate)* equipmentFor(uint item) pure @safe
{
    foreach (i, ref gear; equipmentTemplates)
        if (gear.itemId == item) return &equipmentTemplates[i];
    return null;
}

GearPower equippedPower(const(BagItem)[] items) pure @safe
{
    GearPower total;
    foreach (item; items)
    {
        if (item.location != inventoryEquipped) continue;
        auto gear = equipmentFor(item.itemId);
        if (!gear || gear.slot != item.slot || item.count != 1) continue;
        total.assault += gear.power.assault;
        total.support += gear.power.support;
        total.shieldCapacity += gear.power.shieldCapacity;
    }
    return total;
}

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
    uint location = inventoryBag;
}

enum PickupResult { full, added, stacked, alreadySaved }

struct Pickup
{
    PickupResult result;
    BagItem item;
}
