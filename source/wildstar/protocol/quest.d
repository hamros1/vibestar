module wildstar.protocol.quest;

import std.algorithm : count;
import std.exception : enforce;
import wildstar.protocol.bits : BitReader, BitWriter;
import wildstar.protocol.frame : encodeFrame, Packet;
import wildstar.world.quest;

@safe:

enum ushort interact = 0x7ea, acceptQuest = 0x35b, completeQuest = 0x35d,
    abandonQuest = 0x35a, trackQuest = 0x364;

uint dialogTarget(Packet p)
{
    enforce(p.body.length == 5, "Invalid interaction");
    auto bits = BitReader(p.body);
    uint unit = bits.get!32(), kind = bits.get!7();
    // TalkTo, reward, the main/ordinary offer icons, and quest giver/receiver.
    return kind == 0x25 || kind == 0x0b || (kind >= 0x0d && kind <= 0x10) ||
        kind == 0x33 || kind == 0x3d ? unit : 0;
}

ubyte[] dialogStart(uint unit)
{
    BitWriter b;
    b.put!32(unit);
    b.put!1(0);
    return encodeFrame(0x357, b.bytes);
}

QuestCommand readQuestCommand(Packet p)
{
    auto r = BitReader(p.body);
    QuestCommand cmd;
    switch (p.opcode)
    {
        case acceptQuest:
            auto location = r.get!9();
            r.skip(32);
            cmd.id = cast(ushort)r.get!15();
            if (location != 300) cmd.id = 0; // NPC offer, no inventory item
            cmd.action = QuestAction.accept;
            break;
        case completeQuest:
            cmd.id = cast(ushort)r.get!15();
            r.skip(15); // no selectable reward for the practice quest
            if (r.get!1()) cmd.id = 0; // local turn-in requires the giver
            cmd.action = QuestAction.turnIn;
            break;
        case abandonQuest:
            cmd.id = cast(ushort)r.get!15();
            cmd.action = QuestAction.abandon;
            break;
        case trackQuest:
            cmd.id = cast(ushort)r.get!15();
            cmd.tracked = r.get!1() != 0;
            cmd.action = QuestAction.track;
            break;
        default: throw new Exception("Unexpected quest opcode");
    }
    enforce(r.remaining < 8, "Trailing quest data");
    return cmd;
}

ubyte[] questState(ushort quest, QuestState state)
{
    BitWriter b;
    b.put!15(quest);
    b.put!32(state);
    b.put!32(0);
    return encodeFrame(0x35c, b.bytes);
}

ubyte[] objectiveUpdate(ushort quest, uint progress)
{
    BitWriter b;
    b.put!15(quest);
    b.put!32(0); // first and only objective
    b.put!32(progress);
    return encodeFrame(0x361, b.bytes);
}

ubyte[] questJournal(const(JournalEntry)[] entries)
{
    BitWriter b;
    auto completed = entries.count!(e => e.state == QuestState.completed);
    auto mentioned = entries.count!(e => e.state == QuestState.mentioned);
    b.put!32(completed);
    foreach (e; entries) if (e.state == QuestState.completed)
    {
        b.put!15(e.id);
        b.put!1(0); // permanent completion
    }
    b.put!32(mentioned);
    foreach (e; entries) if (e.state == QuestState.mentioned)
    {
        b.put!15(e.id);
        b.put!4(e.state);
    }
    b.put!32(entries.length - completed - mentioned);
    foreach (e; entries) if (e.state == QuestState.accepted || e.state == QuestState.achieved)
    {
        b.put!15(e.id);
        b.put!4(e.state);
        b.put!32(0);
        uint flags = e.tracked ? 2 : 0;
        if (e.state == QuestState.achieved) flags |= 4;
        b.put!32(flags);
        b.put!32(1);
        b.put!32(e.progress);
        b.put!32(0); // elapsed quest and objective timers
        b.put!32(0);
    }
    b.put!64(0); // daily random seed
    return encodeFrame(0x35f, b.bytes);
}
