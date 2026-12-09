module wildstar.world.quest;

struct QuestTemplate
{
    ushort id;
    uint giver, target, alternateTarget, required, rewardItem, stackLimit, rewardXp;
    bool credits(uint creature) const { return creature == target || (alternateTarget && creature == alternateTarget); }
}

enum QuestState : uint { accepted = 1, achieved, completed, mentioned = 5 }
struct JournalEntry
{
    ushort id;
    QuestState state;
    uint progress;
    bool tracked;
}

enum QuestAction { accept, turnIn, abandon, track }
struct QuestCommand { QuestAction action; ushort id; bool tracked; }

/// Candidates are living players on this map within credit distance of the dead creature.
struct CreatureKill
{
    uint creature, unitId, xp;
    ubyte[16] key;
    ulong[] nearby;
}

struct CreditTarget { ulong character; QuestTemplate quest; }
struct QuestCredit { ulong character; ushort quest; uint progress; bool achieved; }
