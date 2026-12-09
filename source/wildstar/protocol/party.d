module wildstar.protocol.party;

import std.exception : enforce;
import wildstar.protocol.bits : BitReader, BitWriter;
import wildstar.protocol.frame : encodeFrame, Packet;
import wildstar.realm : LocalRealm;
import wildstar.world.character : Character;

@safe:

enum ushort groupInvite = 0x416, groupResponse = 0x41a, groupLeave = 0x42b;
enum partyLimit = 5;
private enum uint canInvite = 1 << 1;
enum InviteResult : ubyte { sent, declined, accepted, denied, missing = 5, grouped, pending,
    expiredInviter, invited, expiredInvitee, wrongRealm = 12, full, self = 15 }
enum LeaveReason : ubyte { disconnected = 2, left, disband }

struct PartyRequest
{
    string name, realm;
    ulong group;
    bool flag;
}

PartyRequest readPartyRequest(Packet packet)
{
    auto r = BitReader(packet.body);
    PartyRequest request;
    if (packet.opcode == groupInvite)
    {
        request.name = r.wideString();
        request.realm = r.wideString();
    }
    else
    {
        auto low = r.get!32();
        request.group = low | (ulong(r.get!32()) << 32);
        request.flag = r.get!1() != 0;
        if (packet.opcode == groupResponse) r.skip(32);
    }
    enforce(r.remaining < 8, "Trailing group request data");
    return request;
}

struct MemberInfo
{
    Character character;
    uint index; // One-based, stable until this character leaves the party.
}

private void identity(ref BitWriter b, ulong id)
{
    b.put!14(LocalRealm.id);
    b.put!64(id);
}

private void profile(ref BitWriter b, const ref MemberInfo info)
{
    const c = info.character;
    b.wideString(c.choices.name);
    b.put!14(c.option.faction);
    b.put!14(c.option.race);
    b.put!14(c.option.classId);
    b.put!2(c.option.sex);
    b.put!7(c.level); // level and effective level
    b.put!7(c.level);
    b.put!3(c.choices.path);
    b.put!17(0);
    b.put!16(0);
    foreach (i; 0 .. 5)
    {
        b.put!16(0);
        b.put!8(48);
    }
    b.put!14(0); // mentoring target
    b.put!64(0);
    b.put!32(0);
    foreach (i; 0 .. 12) b.put!16(0);
    b.put!14(LocalRealm.id);
    b.put!15(c.location.zone);
    b.put!32(c.location.world);
    b.put!32(1); // phase
    b.put!1(1);
    b.put!32(0);
    b.put!32(0);
    b.put!32(0); // zone entries
}

private void member(ref BitWriter b, const ref MemberInfo info, bool leader)
{
    identity(b, info.character.id);
    b.put!32(leader ? canInvite : 0);
    profile(b, info);
    b.put!32(info.index);
}

ubyte[] invitation(ulong group, const(MemberInfo)[] members)
{
    BitWriter b;
    b.put!64(group);
    b.put!32(0); // leader and inviter are the first profile in this list
    b.put!32(0);
    b.put!32(members.length);
    foreach (ref m; members) profile(b, m);
    return encodeFrame(0x41f, b.bytes);
}

ubyte[] inviteResult(ulong group, string name, InviteResult result)
{
    BitWriter b;
    b.put!64(group);
    b.wideString(name);
    b.put!5(result);
    return encodeFrame(0x41d, b.bytes);
}

ubyte[] partyJoined(ulong group, ulong recipient, const(MemberInfo)[] members)
{
    BitWriter b;
    identity(b, recipient);
    b.put!64(group);
    b.put!32(1); // open world
    b.put!32(members.length);
    b.put!32(partyLimit);
    b.put!3(0); b.put!3(0); b.put!4(1); b.put!2(0); // loot rules and threshold
    foreach (i, ref m; members) member(b, m, i == 0);
    identity(b, members[0].character.id);
    b.put!14(LocalRealm.id);
    b.put!32(0); // markers
    return encodeFrame(0x427, b.bytes);
}

ubyte[] memberAdded(ulong group, const ref MemberInfo m)
{
    BitWriter b;
    b.put!64(group);
    b.put!32(0);
    member(b, m, false);
    return encodeFrame(0x405, b.bytes);
}

ubyte[] unitParty(uint unitId, ulong partyId)
{
    BitWriter b;
    b.put!32(unitId);
    b.put!64(partyId);
    return encodeFrame(0x936, b.bytes);
}

ubyte[] partyLeft(ulong group, LeaveReason reason)
{
    BitWriter b;
    b.put!64(group);
    b.put!4(reason);
    return encodeFrame(0x42d, b.bytes);
}

ubyte[] memberRemoved(ulong group, ulong id, LeaveReason reason)
{
    BitWriter b;
    b.put!64(group);
    b.put!32(0);
    identity(b, id);
    b.put!4(reason);
    return encodeFrame(0x450, b.bytes);
}

ubyte[] leaderChanged(ulong group, const ref MemberInfo leader)
{
    BitWriter b;
    b.put!64(group);
    b.put!32(leader.index);
    identity(b, leader.character.id);
    return encodeFrame(0x447, b.bytes);
}

ubyte[] leaderPermissions(ulong group, const ref MemberInfo leader)
{
    BitWriter b;
    b.put!64(group);
    b.put!32(leader.index);
    identity(b, leader.character.id);
    b.put!32(canInvite);
    b.put!1(1); // promotion
    return encodeFrame(0x437, b.bytes);
}
