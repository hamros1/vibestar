module wildstar.world.combat;

import wildstar.world.character : CharacterLocation;

// Build 16042, tier-one class abilities.
enum holocrypt = 2; // GameLib.RezType.Holocrypt
enum PlayerClass : uint { warrior = 1, engineer, esper, medic, stalker, spellslinger = 7 }
enum stalkerClass = PlayerClass.stalker;
enum shredBase = 23148;
enum shredSpell = 38765;
enum impaleBase = 23161;
enum impaleSpell = 38779;
enum maxSuitPower = 100u;
enum suitPowerPerSecond = 5u; // practice realm recovery
enum shredRange = 6.5;
enum shredDamage = 25;
enum shredCooldownMs = 1000;

// The map resolves geometry against creature centers. Beam width is a half-width.
struct Aim
{
    float range, arc;
    uint limit, telegraph;
    float beamWidth;
}

struct Timing
{
    uint globalMs, cooldownMs, delayMs;
    uint pulses = 1;
    uint intervalMs;
}

enum Mechanic
{
    ordinary, selectedMelee, rearBonus, psiFinisher, chargedShot, blink, rampage,
    generatorBeam, gammaBeams, spendPerPulse, actuatorStacks,
    leap, summon, blade, fissure, analyze, ignite, botShot, barrage, whirlwind, injection, reap, atomize, punish, flameBurst
}

enum Support { none, targetedHeal, targetedArmor, reverie, runes, vitality, runic, probes, crisis, emission }

bool usesFocus(uint cls) pure @safe
{
    return cls == PlayerClass.esper || cls == PlayerClass.medic || cls == PlayerClass.spellslinger;
}

enum practiceFocus = 1000u;

struct Ability
{
    uint base, spell;
    Aim aim;
    Timing time;
    float amountPerLevel;
    uint school = 1; // physical, technology, magic on the combat log
    int powerChange;
    uint disableMs;
    Mechanic mechanic;
    uint controlEffect, controlState;
    uint charges, rechargeMs;
    uint minimumPower, powerWaiverBuff, requiredBuff;
    Support support;
    uint focusCost;
    float threatMultiplier = 1;
    uint intimidateMs;
    bool powerPerHit;
    bool charged() const pure @safe { return mechanic == Mechanic.chargedShot || support == Support.vitality; }
    uint requiredLevel; // populated from SpellLevel at compile time
    double assaultRatio = 0, supportRatio = 0; // Spell4Effects parameter types 12 and 13
}

// The stock innate button looks up its class spell in the ability inventory.
enum innateSlot = 12;
struct Innate
{
    uint base, spell, cooldownMs;
    uint buffSpell, effect, durationMs;
    uint powerPerSecond;
}

struct InnateBuff
{
    uint castId, effectId, spell, effect, remainingMs;
    uint caster, secondEffectId, secondEffect;
}

struct Kit
{
    uint classId, exileWeapon, dominionWeapon, proficiency;
    uint resourceStat, maximum, initial;
    Innate innate;
    Ability[] abilities;
}

// Wire IDs from the local client. Effect amounts combine level and equipped power.
// Delays and pulses run on the World clock independently of the session input loop.
private enum Kit[] combatKits = [
    Kit(1, 81346, 81352, 18, 3, 1000, 0, Innate(30828, 46867, 60000, 42908, 127652, 8000), [
        // Relentless Strikes
        Ability(18309, 32078, Aim(7, 120, 5, 168), Timing(750, 0, 266), 7.24, 1, 180, assaultRatio: 0.2285),
        // Rampage
        Ability(37968, 58524, Aim(7, 100, 3, 168), Timing(500, 8000, 333), 13.34, 1, 0, mechanic: Mechanic.rampage, assaultRatio: 0.4211),
        // Kick
        Ability(38017, 58591, Aim(7, 100, 5, 168), Timing(1250, 20000, 166), 4.16, 1, disableMs: 3000, controlEffect: 140382, controlState: 8, assaultRatio: 0.0656, supportRatio: 0.0656),
        Ability(18359, 32128, Aim(6, 360, 5, 3390), Timing(750, 15000, 700), 8.77, 1, 250, mechanic: Mechanic.leap, assaultRatio: 0.2766),
        Ability(19778, 33802, Aim(7, 360, 5, 173), Timing(500, 6000, 0, 5, 500), 11.52, mechanic: Mechanic.whirlwind, minimumPower: 250, powerWaiverBuff: 42908, assaultRatio: 0.3635),
        Ability(37245, 57694, Aim(7, 360, 5, 1769), Timing(1000, 6000), 14.66, 2, minimumPower: 250, powerWaiverBuff: 42908, threatMultiplier: 1.5, supportRatio: 0.4629),
        Ability(39339, 61053, Aim(7, 120, 5, 134), Timing(1250, 0, 0, 2, 250), 4.27, 1, 150, threatMultiplier: 1.5, powerPerHit: true, supportRatio: 0.1346),
        Ability(18578, 32351, Aim(12, 360, 5, 181), Timing(1500, 20000, 0, 5, 1000), 2.49, 2, intimidateMs: 4000, supportRatio: 0.0786)]),
    Kit(2, 81347, 81353, 66, 3, 100, 0, Innate(31779, 47866, 60000, 47860, 121345, 10000, 10), [
        // Pulse Blast
        Ability(26468, 42276, Aim(25, 60, 5, 212, 2.5), Timing(1250, 0, 1250), 11.07, 1, 15, mechanic: Mechanic.generatorBeam, assaultRatio: 0.3493),
        // Electrocute
        Ability(25473, 41276, Aim(25, 0, 5, 2799, 2.5), Timing(1250, 0, 0, 6, 500), 7.30, 2, -8, mechanic: Mechanic.spendPerPulse, assaultRatio: 0.2303),
        // Zap
        Ability(25635, 41438, Aim(25, 0, 5, 2836, 3.5), Timing(0, 30000), 9.08, 1, disableMs: 2500, controlEffect: 125183, controlState: 0, assaultRatio: 0.1434, supportRatio: 0.1434),
        Ability(27002, 42814, Aim(30, 360, 1, 0), Timing(500, 1000), 0, mechanic: Mechanic.summon),
        Ability(25951, 41756, Aim(25, 360, 19, 14261), Timing(0, 20000), 0, mechanic: Mechanic.injection),
        Ability(20628, 34658, Aim(20, 60, 5, 284, 3), Timing(1250, 0, 500, 6, 500), 6.59, 2, -5, mechanic: Mechanic.spendPerPulse, threatMultiplier: 1.35, supportRatio: 0.2082),
        Ability(25472, 41275, Aim(25, 60, 5, 2813, 3), Timing(0, 15000), 6.14, 2, intimidateMs: 6000, supportRatio: 0.1941),
        Ability(25623, 41426, Aim(20, 60, 5, 2753, 3), Timing(1250, 0, 0, 5, 500), 3.42, 1, 5, threatMultiplier: 1.25, powerPerHit: true, supportRatio: 0.1076)]),
    Kit(3, 81351, 81357, 262152, 3, 5, 0, Innate(38012, 58586, 30000, 70369, 178429, 5000, 1), [
        // Telekinetic Strike
        Ability(19102, 32893, Aim(30, 0, 5, 133, 3), Timing(1000, 0, 1250), 18, 3, 1, assaultRatio: 0.336),
        // Mind Burst
        Ability(19019, 32809, Aim(25, 30, 5, 139, 1), Timing(1250), 13.85, 3, -1, mechanic: Mechanic.psiFinisher, assaultRatio: 0.2595),
        // Crush
        Ability(19022, 32812, Aim(25, 45, 4, 5124, 1), Timing(1250, 35000, 100), 8.94, 3, disableMs: 4000, controlEffect: 95949, controlState: 8, assaultRatio: 0.0837, supportRatio: 0.0837),
        Ability(28756, 44641, Aim(30, 0, 1, 4081, 3), Timing(1250, 250, 3000), 19.61, 3, 1, mechanic: Mechanic.blade, charges: 2, rechargeMs: 12000, assaultRatio: 0.368),
        Ability(19136, 32936, Aim(25, 0, 1, 4993, 3), Timing(1250, 8000), 27.75, 3, 1, mechanic: Mechanic.reap, minimumPower: 3, assaultRatio: 0.5203),
        Ability(19030, 32820, Aim(35, 360, 1, 4779), Timing(1250, 0, 1250), 17.51, 3, 1, support: Support.targetedHeal, focusCost: 22, supportRatio: 0.3281),
        Ability(19033, 32823, Aim(35, 360, 1, 1103), Timing(1250, 45000), 103.41, support: Support.targetedArmor, focusCost: 149, supportRatio: 1.9389),
        Ability(19218, 33181, Aim(25, 360, 10, 195), Timing(1250), 0, 3, -1, support: Support.reverie, focusCost: 89, supportRatio: 0.149)]),
    Kit(4, 81348, 81354, 260, 3, 4, 4, Innate(46615, 69450, 30000, 69450, 228911, 8000), [
        // Discharge
        Ability(38201, 58832, Aim(15, 50, 5, 2462, 1), Timing(1250, 0, 410, 3, 410), 4.26, 2, 1, mechanic: Mechanic.actuatorStacks, assaultRatio: 0.098),
        // Gamma Rays
        Ability(16322, 29874, Aim(20, 0, 2, 310, 0.9), Timing(1250, 0, 1250), 13.66, 2, -2, mechanic: Mechanic.gammaBeams, assaultRatio: 0.3141),
        // Paralytic Surge
        Ability(26543, 42352, Aim(15, 62.5, 5, 2889, 1), Timing(500, 25000), 8.14, 2, disableMs: 2700, controlEffect: 96126, controlState: 0, assaultRatio: 0.0935, supportRatio: 0.0935),
        Ability(26038, 41843, Aim(15, 0, 5, 2859, 5), Timing(750, 12000, 0, 4, 1000), 10.51, 2, mechanic: Mechanic.fissure, assaultRatio: 0.2417),
        Ability(25692, 41496, Aim(15, 62.5, 5, 2889, 1), Timing(500, 10000), 18.72, 2, 1, mechanic: Mechanic.atomize, requiredBuff: 54913, assaultRatio: 0.4303),
        Ability(25530, 41333, Aim(15, 180, 5, 2312), Timing(1000, 12000, 2000, 6, 2000), 8.14, 2, -1, support: Support.probes, focusCost: 73, supportRatio: 0.1874),
        Ability(25579, 41382, Aim(17.5, 180, 5, 2833), Timing(1000, 0, 1250), 36.34, 2, -2, support: Support.crisis, focusCost: 152, supportRatio: 0.8345),
        Ability(38210, 58841, Aim(15, 180, 5, 3063), Timing(1250, 0, 410, 3, 410), 3.41, 2, 1, support: Support.emission, focusCost: 15, supportRatio: 0.0784)]),
    Kit(5, 81349, 81355, 1048580, 5, maxSuitPower, maxSuitPower, Innate(30075, 46073, 25000, 38784, 83834, 0), [
        // Shred
        Ability(shredBase, shredSpell, Aim(shredRange, 180, 1, 0), Timing(shredCooldownMs), shredDamage, 1, 0, mechanic: Mechanic.selectedMelee, assaultRatio: 0.0967),
        // Impale
        Ability(impaleBase, impaleSpell, Aim(7, 70, 2, 2102), Timing(500), 31.43, 1, -35, mechanic: Mechanic.rearBonus, assaultRatio: 0.722),
        // Stagger
        Ability(23173, 38791, Aim(8, 90, 5, 2189), Timing(750, 25000, 0, 4, 250), 3, 1, disableMs: 2500, controlEffect: 83827, controlState: 0, assaultRatio: 0.035, supportRatio: 0.035),
        Ability(23183, 38803, Aim(20, 0, 3, 1954, 2.5), Timing(500, 60000), 0, mechanic: Mechanic.analyze),
        Ability(32336, 48584, Aim(6.5, 90, 5, 1956, 1), Timing(750), 30.57, 1, 30, mechanic: Mechanic.punish, charges: 2, rechargeMs: 15000, assaultRatio: 0.702),
        Ability(23500, 39157, Aim(6.5, 90, 5, 2071), Timing(1000, 0, 0, 2, 250), 5.23, threatMultiplier: 1.25, supportRatio: 0.1204),
        Ability(23699, 39366, Aim(6.5, 90, 5, 2174), Timing(1000, 0, 100, 5, 500), 10.3, 1, -10, mechanic: Mechanic.spendPerPulse, threatMultiplier: 1.5, supportRatio: 0.2364),
        Ability(23892, 39561, Aim(12, 360, 10, 2237), Timing(750, 30000, 0, 3, 250), 9.68, 2, intimidateMs: 6000, supportRatio: 0.2222)]),
    Kit(7, 81350, 81356, 4104, 6, 100, 100, Innate(31213, 47273, 500, 47439, 111669, 0), [
        // Quick Draw
        Ability(27638, 43468, Aim(25, 15, 3, 3693, 3), Timing(1000, 0, 0, 4, 333), 5.5, assaultRatio: 0.1029),
        // Charged Shot
        Ability(20684, 34718, Aim(35, 0, 5, 6960, 3.5), Timing(1000, 10000), 12.95, 3, 0, mechanic: Mechanic.chargedShot, assaultRatio: 0.2428),
        // Gate
        Ability(20325, 34355, Aim(20, 0, 5, 142, 4), Timing(750, 30000), 0, 1, 0, 3250, Mechanic.blink, 100836, 0),
        Ability(20718, 34756, Aim(35, 0, 5, 7117, 3), Timing(1000, 0, 1000), 2.47, 3, mechanic: Mechanic.ignite, assaultRatio: 0.0465),
        Ability(30666, 46690, Aim(35, 0, 5, 4845, 3), Timing(1000, 8000), 28.9, 3, mechanic: Mechanic.flameBurst, requiredBuff: 69706, assaultRatio: 0.5416),
        Ability(23441, 39092, Aim(35, 360, 5, 2044), Timing(1000, 18000), 45.23, support: Support.runes, focusCost: 137, supportRatio: 0.848),
        Ability(23479, 39132, Aim(25, 360, 5, 2022), Timing(1000, 0, 8500), 14.41, support: Support.vitality, focusCost: 61, supportRatio: 0.27),
        Ability(23012, 38507, Aim(25, 360, 1, 14556), Timing(1000, 0, 500, 4, 500), 10.83, support: Support.runic, focusCost: 16, supportRatio: 0.2032)])
];

private Kit[] progressionKits() pure @safe
{
    import std.algorithm : splitter;
    import std.conv : to;
    import std.string : lineSplitter;
    auto kits = combatKits;
    foreach (line; import("ability_grants.csv").lineSplitter)
    {
        if (line == "class,level,spell") continue;
        uint[3] row;
        uint n;
        foreach (field; line.splitter(',')) row[n++] = field.to!uint;
        assert(n == 3 && row[1] > 0);
        bool matched;
        foreach (ref kit; kits)
            if (kit.classId == row[0])
                foreach (ref ability; kit.abilities)
                    if (ability.spell == row[2])
                    {
                        assert(!ability.requiredLevel && !matched, "Duplicate ability grant");
                        ability.requiredLevel = row[1];
                        matched = true;
                    }
        assert(matched, "SpellLevel grant is missing a combat implementation");
    }
    foreach (kit; kits)
        foreach (ability; kit.abilities)
            assert(ability.requiredLevel, "Class ability is missing a SpellLevel grant");
    return kits;
}

immutable Kit[] starterKits = progressionKits();

// These are cast by a summoned unit and never enter a player's ability book.
immutable artilleryShot = Ability(0, 34521, Aim(30, 360, 1, 0), Timing(0), 4.77, mechanic: Mechanic.botShot, assaultRatio: 0.1509);
immutable artilleryBarrage = Ability(0, 49502, Aim(30, 360, 5, 0), Timing(500, 12000, 0, 6, 500),
    4.13, mechanic: Mechanic.barrage, assaultRatio: 0.13);

immutable(Kit)* kitFor(uint classId) @safe pure
{
    foreach (i, ref kit; starterKits) if (kit.classId == classId) return &starterKits[i];
    return null;
}

immutable(Ability)* abilityFor(uint classId, uint base, uint level) @safe pure
{
    auto kit = kitFor(classId);
    if (kit !is null)
        foreach (i, ref ability; kit.abilities) if (ability.base == base && ability.requiredLevel <= level) return &kit.abilities[i];
    return null;
}

ActionSet defaultSet(uint classId) @safe pure
{
    ActionSet set;
    if (auto kit = kitFor(classId))
    {
        size_t slot;
        foreach (ref ability; kit.abilities)
            if (ability.requiredLevel == 1) set.slots[slot++] = ability.base;
    }
    return set;
}

enum CastResult : ushort
{
    ok, lowFocus = 0xa7, prerequisite = 0x97, requiresCombat = 0x3c, requiresStealth = 0x42, lowClassPower = 0x33, lowSuitPower = 0x35, unknown = 4, cooldown = 15, invalidSlot = 20, casterDead = 0x39, noTarget = 0x5b,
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
    uint[8] slots;
}

enum slotLevels = [1, 1, 1, 4, 5, 7, 9, 10];

struct ControlEffect
{
    uint castId, id, tableId, state;
    ulong expiresAt;
}

struct Impact
{
    uint target, damage, health;
    CharacterLocation destination;
    ControlEffect control;
    bool critical;
    uint multiDamage;
    uint healing, overheal;
}

struct CombatHit
{
    uint id, caster, spell, cooldown;
    CharacterLocation origin;
    Impact[] impacts;
    CastRequest request;
    uint primary, controller;
    CharacterLocation destination;
    uint telegraph, school;
    bool begin, resolve, finish, buffCast, beneficial;
    uint chargeStage, resetCooldown;
    ulong time;
}
