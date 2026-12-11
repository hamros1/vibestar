module wildstar.world.combat;

import wildstar.world.character : CharacterLocation;

// Build 16042, tier-one class abilities.
enum ClassSpell : uint
{
    polarityField = 38964, breachingStrikes = 32353, savageStrike = 57248, plasmaWall = 38787, defenseGrid = 54475,
    boltCaster = 34836, quickBurst = 41477, feedback = 41864, personalDefenseUnit = 44471, obstructVision = 51605,
    telekineticStorm = 32814, projectedSpirit = 36233, pyrokineticFlame = 36821, incapacitate = 33359, psychicFrenzy = 36009,
    nullifier = 70757, devastatorProbes = 41470, triage = 29888, magneticLockdown = 42338, flash = 41926,
    neutralize = 38838, ruin = 38841, decimate = 48033, falseRetreat = 39246, nanoVirus = 39361,
    wildBarrage = 34772, astralInfusion = 35870, chill = 43609, healingSalve = 39121, arcaneShock = 46160,
    atomicSpear = 32129, emergencyReserves = 32358, mortarStrike = 41543, bruiserbot = 42894,
    fadeOut = 33081, soothe = 33140, restrictor = 38279, quantumCascade = 41866,
    tetherMine = 38860, razorDisk = 39268, rapidFire = 35356, voidSlip = 58428,
}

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
    float beamWidth = 0;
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
    leap, summon, blade, fissure, analyze, ignite, botShot, barrage, whirlwind, injection, reap, atomize, punish, flameBurst,
    grapple, withdrawal, miasma, geist, urgency, pounce, steadfast, dualShock, dualFire
}

enum Support { none, targetedHeal, targetedArmor, reverie, runes, vitality, runic, probes, crisis, emission, bolster, projectedSpirit, triage, flash, grid, plasmaWall, defenseUnit, infusion, salve, emergencyReserves, soothe, voidSlip }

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
    // A field samples its area on each tick. An affliction keeps its initial victims.
    float fieldRadius = 0;
    bool followsPrimary, affliction;
    bool background() const pure @safe
    {
        return spell == ClassSpell.quantumCascade || fieldRadius > 0 || affliction || support == Support.grid || support == Support.infusion;
    }
    bool charged() const pure @safe { return mechanic == Mechanic.chargedShot || support == Support.vitality || support == Support.soothe; }
    bool mixed() const pure @safe { return mechanic == Mechanic.dualFire || mechanic == Mechanic.dualShock; }
    bool needsFoe() const pure @safe
    {
        if (spell == ClassSpell.bruiserbot || spell == ClassSpell.fadeOut || spell == ClassSpell.tetherMine ||
            spell == ClassSpell.quantumCascade) return false;
        if (support != Support.none || mixed || spell == ClassSpell.falseRetreat || (fieldRadius && spell != ClassSpell.polarityField)) return false;
        switch (mechanic)
        {
            case Mechanic.blink: case Mechanic.leap: case Mechanic.summon: case Mechanic.injection:
            case Mechanic.fissure: case Mechanic.whirlwind: case Mechanic.miasma: case Mechanic.withdrawal:
            case Mechanic.geist: case Mechanic.urgency: case Mechanic.steadfast: return false;
            default: return true;
        }
    }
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
    uint stacks = 1;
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
        Ability(18578, 32351, Aim(12, 360, 5, 181), Timing(1500, 20000, 0, 5, 1000), 2.49, 2, intimidateMs: 4000, supportRatio: 0.0786),
        // Grapple and Jolt
        Ability(18363, 32132, Aim(20, 0, 2, 7264, 2.5), Timing(500, 20000, 500), 5.8, 2,
            disableMs: 1200, mechanic: Mechanic.grapple, controlEffect: 174894, controlState: 2, assaultRatio: 0.0916, supportRatio: 0.0916),
        Ability(35468, 54342, Aim(20, 50, 5, 1240), Timing(1000, 12000, 500), 14.69, 2, 250, threatMultiplier: 1.5, supportRatio: 0.4638),
        // Polarity Field, Breaching Strikes, Savage Strike, Plasma Wall, Defense Grid
        Ability(23328, ClassSpell.polarityField, Aim(20, 0, 1, 1973, 5), Timing(500, 15000, 1000, 10, 1000), 3.15, 2, threatMultiplier: 1.5, supportRatio: 0.0997, fieldRadius: 8, followsPrimary: true),
        Ability(18580, ClassSpell.breachingStrikes, Aim(7, 120, 5, 168), Timing(500, 10000, 300, 2, 566), 13.6, 1, 125, requiredBuff: 54378, assaultRatio: 0.4294),
        Ability(36860, ClassSpell.savageStrike, Aim(8, 90, 5, 15036), Timing(1250, 9000, 1200), 26.97, 1, 180, assaultRatio: 0.8514),
        Ability(23169, ClassSpell.plasmaWall, Aim(0, 360, 1, 0), Timing(500, 30000), 0, minimumPower: 250, support: Support.plasmaWall),
        Ability(35526, ClassSpell.defenseGrid, Aim(15, 360, 10, 1774), Timing(1500, 30000, 0, 10, 1000), 0, support: Support.grid),
        Ability(18360, ClassSpell.atomicSpear, Aim(7, 100, 5, 168), Timing(500, 10000, 366), 14.56, 2, 250,
            requiredBuff: 50150, threatMultiplier: 2, supportRatio: 0.4597),
        Ability(18585, ClassSpell.emergencyReserves, Aim(0, 360, 1, 9457), Timing(1500, 25000), 27.18,
            support: Support.emergencyReserves, assaultRatio: 0.4292, supportRatio: 0.4292)]),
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
        Ability(25623, 41426, Aim(20, 60, 5, 2753, 3), Timing(1250, 0, 0, 5, 500), 3.42, 1, 5, threatMultiplier: 1.25, powerPerHit: true, supportRatio: 0.1076),
        // Urgent Withdrawal and Unsteady Miasma
        Ability(20492, 34522, Aim(15, 70, 5, 11291), Timing(1250, 500), 3.5, 1, disableMs: 4000,
            mechanic: Mechanic.withdrawal, controlEffect: 106884, controlState: 21, charges: 2, rechargeMs: 12000, assaultRatio: 0.0641, supportRatio: 0.0641),
        Ability(25680, 41484, Aim(25, 0, 1, 2882, 1.5), Timing(750, 0, 1000, 3, 1000), 6.14, 2, -35, mechanic: Mechanic.miasma, supportRatio: 0.1939),
        // Bolt Caster, Quick Burst, Feedback, Personal Defense Unit, Obstruct Vision
        Ability(20763, ClassSpell.boltCaster, Aim(30, 0, 1, 333, 0.5), Timing(1250, 0, 0, 3, 150), 7.43, 1, -25, assaultRatio: 0.2345),
        Ability(25673, ClassSpell.quickBurst, Aim(25, 45, 5, 2870, 2), Timing(500, 8000), 18.2, 2, requiredBuff: 58451, assaultRatio: 0.6),
        Ability(26059, ClassSpell.feedback, Aim(20, 35, 5, 3021, 2), Timing(0, 8000), 36.39, 2, requiredBuff: 70459, supportRatio: 1.1491),
        Ability(28614, ClassSpell.personalDefenseUnit, Aim(0, 360, 1, 4030), Timing(0, 45000), 0, support: Support.defenseUnit),
        Ability(34176, ClassSpell.obstructVision, Aim(10, 360, 5, 7038), Timing(0, 30000), 9.9, 1, disableMs: 3750, controlEffect: 121722, controlState: 15, assaultRatio: 0.1563, supportRatio: 0.1563),
        Ability(25739, ClassSpell.mortarStrike, Aim(25, 0, 1, 2873, 3), Timing(500, 10000, 250), 25.18, 2, -25,
            assaultRatio: 0.7953, fieldRadius: 6),
        Ability(27082, ClassSpell.bruiserbot, Aim(25, 180, 1, 9457), Timing(500, 1000), 0)]),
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
        Ability(19218, 33181, Aim(25, 360, 10, 195), Timing(1250), 0, 3, -1, support: Support.reverie, focusCost: 89, supportRatio: 0.149),
        // Bolster and Geist
        Ability(19031, 32821, Aim(35, 360, 1, 4779), Timing(500, 1000, 1000, 8, 1000), 10.54,
            support: Support.bolster, focusCost: 70, supportRatio: 0.1977),
        Ability(21743, 36155, Aim(25, 90, 1, 1043), Timing(1250, 25000), 0, mechanic: Mechanic.geist),
        // Telekinetic Storm, Projected Spirit, Pyrokinetic Flame, Incapacitate, Psychic Frenzy
        Ability(19024, ClassSpell.telekineticStorm, Aim(35, 0, 1, 3647, 3), Timing(1250, 0, 1000, 7, 1000), 2.6, 3, -1, assaultRatio: 0.0489, fieldRadius: 8, followsPrimary: true),
        Ability(21812, ClassSpell.projectedSpirit, Aim(25, 0, 6, 1162, 3), Timing(750, 30000), 28.86, support: Support.projectedSpirit, focusCost: 40, assaultRatio: 0.27, supportRatio: 0.27),
        Ability(22282, ClassSpell.pyrokineticFlame, Aim(35, 0, 1, 4789, 3), Timing(1250, 10000, 1250, 6, 1000), 6.5, 3, 1, focusCost: 65, supportRatio: 0.1211, fieldRadius: 10, followsPrimary: true),
        Ability(19355, ClassSpell.incapacitate, Aim(30, 0, 5, 1433, 4.5), Timing(500, 40000), 13.39, 3, disableMs: 4000, controlEffect: 75512, controlState: 24, assaultRatio: 0.125, supportRatio: 0.125),
        Ability(21613, ClassSpell.psychicFrenzy, Aim(10, 90, 5, 940), Timing(750, 0, 200, 3, 150), 7.82, 3, 1, assaultRatio: 0.1465),
        Ability(19190, ClassSpell.fadeOut, Aim(15, 360, 5, 192), Timing(1250, 30000), 0,
            disableMs: 4000, controlEffect: 77810, controlState: 14),
        Ability(19207, ClassSpell.soothe, Aim(30, 0, 5, 155, 4.5), Timing(1250, 0, 7500), 8.41,
            support: Support.soothe, focusCost: 34, supportRatio: 0.1576)]),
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
        Ability(38210, 58841, Aim(15, 180, 5, 3063), Timing(1250, 0, 410, 3, 410), 3.41, 2, 1, support: Support.emission, focusCost: 15, supportRatio: 0.0784),
        // Urgency and Dual Shock
        Ability(25747, 41551, Aim(20, 0, 1, 1721), Timing(1000, 20000), 0, mechanic: Mechanic.urgency),
        Ability(47807, 70975, Aim(15, 100, 5, 3358), Timing(500, 10000, 200, 2, 333), 13.1, 2,
            mechanic: Mechanic.dualShock, requiredBuff: 59037, focusCost: 34, supportRatio: 0.3009),
        // Nullifier, Devastator Probes, Triage, Magnetic Lockdown, Flash
        Ability(47675, ClassSpell.nullifier, Aim(15, 90, 1, 2787), Timing(1000, 8000, 0, 8, 1000), 4.73, 2, assaultRatio: 0.1084, fieldRadius: 10),
        Ability(25666, ClassSpell.devastatorProbes, Aim(15, 90, 5, 1080), Timing(1000, 12000, 2000, 7, 2000), 9.36, 2, -1, assaultRatio: 0.2147, affliction: true),
        Ability(16336, ClassSpell.triage, Aim(30, 360, 1, 3071), Timing(500), 13.67, 2, 1, charges: 2, rechargeMs: 20000, support: Support.triage, focusCost: 42, supportRatio: 0.3139),
        Ability(26529, ClassSpell.magneticLockdown, Aim(15, 50, 5, 2462, 1), Timing(500, 25000), 6.75, 2, disableMs: 3000, controlEffect: 96086, controlState: 2, assaultRatio: 0.0789, supportRatio: 0.0789),
        Ability(26120, ClassSpell.flash, Aim(17.5, 180, 9, 3059), Timing(1000, 15000), 23.36, 2, -1, support: Support.flash, supportRatio: 0.5368),
        Ability(22861, ClassSpell.restrictor, Aim(15, 360, 10, 1657), Timing(1000, 18000, 0, 8, 500), 0,
            disableMs: 2000, controlEffect: 200476, controlState: 21, fieldRadius: 15),
        Ability(26061, ClassSpell.quantumCascade, Aim(12, 100, 5, 3017), Timing(500, 1500, 500, 3, 500), 10.49, 2, -1,
            assaultRatio: 0.2412)]),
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
        Ability(23892, 39561, Aim(12, 360, 10, 2237), Timing(750, 30000, 0, 3, 250), 9.68, 2, intimidateMs: 6000, supportRatio: 0.2222),
        // Pounce and Steadfast
        Ability(26865, 42676, Aim(25, 0, 1, 3579, 1.5), Timing(750, 20000), 0, disableMs: 4000,
            mechanic: Mechanic.pounce, controlEffect: 159451, controlState: 21),
        Ability(31976, 48117, Aim(0, 360, 1, 0), Timing(1000, 1000), 0, mechanic: Mechanic.steadfast, charges: 2, rechargeMs: 26000),
        // Neutralize, Ruin, Decimate, False Retreat, Nano Virus
        Ability(23218, ClassSpell.neutralize, Aim(6.5, 360, 5, 1958), Timing(750), 26.77, 2, -15, assaultRatio: 0.6149),
        Ability(23221, ClassSpell.ruin, Aim(6.5, 360, 5, 16332), Timing(750, 3000, 750, 7, 1000), 6.42, 2, -40, assaultRatio: 0.1477, affliction: true),
        Ability(31937, ClassSpell.decimate, Aim(6.5, 360, 5, 11137), Timing(750, 8000), 11.14, 1, supportRatio: 0.2562),
        Ability(23587, ClassSpell.falseRetreat, Aim(8, 360, 5, 10975), Timing(250, 25000), 8.19, 1, disableMs: 2000, controlEffect: 87301, controlState: 8, assaultRatio: 0.094, supportRatio: 0.094),
        Ability(23694, ClassSpell.nanoVirus, Aim(6.5, 90, 3, 2212), Timing(500, 15000, 300, 6, 1000), 13.17, 2, -10, threatMultiplier: 1.75, supportRatio: 0.3027, affliction: true),
        Ability(23236, ClassSpell.tetherMine, Aim(20, 180, 1, 1962), Timing(250), 0, charges: 2, rechargeMs: 35000),
        Ability(23608, ClassSpell.razorDisk, Aim(30, 0, 5, 2122, 3), Timing(500, 10000), 18.89, 2, -20,
            supportRatio: 0.4341)]),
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
        Ability(23012, 38507, Aim(25, 360, 1, 14556), Timing(1000, 0, 500, 4, 500), 10.83, support: Support.runic, focusCost: 16, supportRatio: 0.2032),
        // Flash Freeze and Dual Fire
        Ability(20323, 34353, Aim(25, 30, 5, 14181), Timing(500, 30000), 16.59, 3, disableMs: 4000,
            controlEffect: 70581, controlState: 2, assaultRatio: 0.1555, supportRatio: 0.1555),
        Ability(23418, 39068, Aim(25, 45, 5, 2057), Timing(1000, 6000, 1600), 26.06, 3,
            mechanic: Mechanic.dualFire, focusCost: 89, supportRatio: 0.4885),
        // Wild Barrage, Astral Infusion, Chill, Healing Salve, Arcane Shock
        Ability(20734, ClassSpell.wildBarrage, Aim(25, 20, 5, 205, 3), Timing(1000, 12000, 0, 10, 250), 5.93, 1, assaultRatio: 0.1113),
        Ability(21490, ClassSpell.astralInfusion, Aim(25, 360, 2, 14573), Timing(1000, 24000, 0, 6, 1000), 4.84, support: Support.infusion, focusCost: 150, supportRatio: 0.0909),
        Ability(27774, ClassSpell.chill, Aim(35, 0, 5, 3729, 3), Timing(1000, 7000, 1000), 12.39, 3, disableMs: 4500, controlEffect: 100011, controlState: 21, assaultRatio: 0.2325),
        Ability(23468, ClassSpell.healingSalve, Aim(20, 360, 9, 2206), Timing(1000, 10000, 1000), 6.78, support: Support.salve, focusCost: 68, supportRatio: 0.0792),
        Ability(30160, ClassSpell.arcaneShock, Aim(35, 0, 5, 7049, 2.5), Timing(500, 20000), 18.08, 3, assaultRatio: 0.1695, supportRatio: 0.1695),
        Ability(21056, ClassSpell.rapidFire, Aim(25, 0, 5, 2199, 2.5), Timing(666, 5000, 183, 3, 83), 4.75,
            assaultRatio: 0.0889),
        Ability(37920, ClassSpell.voidSlip, Aim(0, 360, 1, 9457), Timing(1000, 50000), 0, support: Support.voidSlip)])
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

// Triggered and pet spells are outside the player ability book.
immutable plasmaCounter = Ability(0, 57852, Aim(8, 360, 1, 0), Timing(0), 6.99, 2, supportRatio: 0.2208);
immutable geistStrike = Ability(0, 36174, Aim(5, 360, 1, 0), Timing(0), 12.18, 3, mechanic: Mechanic.botShot,
    threatMultiplier: 4, assaultRatio: 0.114, supportRatio: 0.114);
immutable tetherTrigger = Ability(0, 38861, Aim(2.5, 360, 1, 0), Timing(0), 0);
immutable bruiserStrike = Ability(0, 49907, Aim(4, 360, 5, 0), Timing(0, 0, 0, 2, 250),
    2.7, mechanic: Mechanic.botShot, threatMultiplier: 3, supportRatio: 0.0851);
immutable bruiserBlitz = Ability(27082, 35501, Aim(25, 360, 1, 7165), Timing(500, 15000),
    3.61, mechanic: Mechanic.barrage, intimidateMs: 4000, supportRatio: 0.1141);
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
    uint stacks = 1;
}

struct Impact
{
    uint target, damage, health;
    CharacterLocation destination;
    ControlEffect control;
    bool critical;
    uint multiDamage;
    uint healing, overheal, multiHealing, multiOverheal;
    bool friendly;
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
    uint chargeStage, resetCooldown, cooldownSpell;
    ulong time;
}
