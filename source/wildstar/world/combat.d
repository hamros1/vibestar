module wildstar.world.combat;

import wildstar.world.character : CharacterLocation;

// Build 16042 SpellLevel and Spell4, Stalker level one, tier one.
enum holocrypt = 2; // GameLib.RezType.Holocrypt
enum stalkerClass = 5;
enum shredBase = 23148;
enum shredSpell = 38765;
enum impaleBase = 23161;
enum impaleSpell = 38779;
enum maxSuitPower = 100u;
enum suitPowerPerSecond = 5u; // practice realm recovery
enum impaleCost = 35u;
enum shredRange = 6.5;
enum shredDamage = 25;
enum shredCooldownMs = 1000;

enum CastResult : ushort
{
    ok, lowSuitPower = 0x35, unknown = 4, cooldown = 15, invalidSlot = 20, casterDead = 0x39, noTarget = 0x5b,
    friendly = 0x63, facing = 0x65, tooFar = 0x69, targetDead = 0x6a, evading = 0x111
}

struct CastRequest
{
    uint clientId, target;
    ushort slot;
    bool released;
    bool hasClientId;
}

struct ActionSet
{
    uint[8] slots = [shredBase, impaleBase, 0, 0, 0, 0, 0, 0];
}

enum slotLevels = [1, 1, 1, 4, 5, 7, 9, 10];

struct Impact
{
    uint target, damage, health;
    CharacterLocation destination;
}

struct CombatHit
{
    uint id, caster, spell, cooldown;
    CharacterLocation origin;
    Impact[] impacts;
    CastRequest request;
}
