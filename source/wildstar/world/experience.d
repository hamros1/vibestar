module wildstar.world.experience;

// Cumulative build-16042 XpPerLevel.MinXpForLevel for player levels 1–50.
immutable uint[50] levelThresholds = [
    0, 655, 1710, 2860, 4320, 6280, 8920, 12510,
    17330, 23860, 32470, 43830, 58570, 77520, 101530, 131820,
    169380, 215750, 272350, 340950, 423300, 521770, 638250, 775580,
    936310, 1123510, 1340160, 1590200, 1876730, 2204290, 2576890, 2999270,
    3475990, 4012950, 4614770, 5288090, 6038720, 6873450, 7798740, 8822880,
    9952300, 11196140, 12562350, 14060140, 15698220, 17487670, 19437010, 21558320,
    23862010, 26360090,
];

uint levelForXp(uint total) pure @safe
{
    foreach (i, threshold; levelThresholds)
        if (total < threshold) return cast(uint)i;
    return levelThresholds.length;
}

struct XpAward
{
    ulong character;
    uint amount, total;
}

struct LevelChange
{
    ulong character;
    uint level;
    uint unit; // Visit that received the XP, including across roster re-entry.
}

unittest
{
    assert(levelForXp(0) == 1 && levelForXp(654) == 1);
    assert(levelForXp(655) == 2 && levelForXp(1709) == 2);
    assert(levelForXp(1710) == 3 && levelForXp(uint.max) == 50);
}
