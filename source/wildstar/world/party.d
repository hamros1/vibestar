module wildstar.world.party;

import core.time : MonoTime, seconds;
import std.algorithm : filter;
import std.array : array;
import std.bitmanip : littleEndianToNative;
import std.uuid : randomUUID;
import wildstar.protocol.party;
import wildstar.world.character : Character;

/// Party operations run under the realm's session-directory lock. Peers survive a
/// World transfer, but belong to exactly one character selection.
final class PartyPeer
{
    MemberInfo info;
    void delegate(ubyte[]) send;
    Party party;
    private Party pending;
    private MonoTime expires;

    this(Character character, void delegate(ubyte[]) send)
    {
        info.character = character;
        this.send = send;
    }
}

final class Party
{
    immutable ulong id;
    private PartyPeer[] members, invites;
    private uint nextIndex = 1;

    private this(PartyPeer founder)
    {
        auto uuid = randomUUID();
        id = (littleEndianToNative!ulong(uuid.data[0 .. 8]) & long.max) | 1UL;
        add(founder);
    }

    private void add(PartyPeer peer)
    {
        peer.info.index = nextIndex++;
        peer.party = this;
        members ~= peer;
    }

    bool formed() const { return members.length >= 2; }

    private MemberInfo[] roster()
    {
        MemberInfo[] list;
        foreach (p; members) list ~= p.info;
        return list;
    }

    void refresh(PartyPeer p)
    {
        if (formed) p.send(partyJoined(id, p.info.character.id, roster()));
    }

    private void cancel(PartyPeer target)
    {
        invites = invites.filter!(p => p !is target).array;
        target.pending = null;
    }

    private void prune()
    {
        if (members.length == 1 && !invites.length)
        {
            members[0].party = null;
            members = null;
        }
    }

    private static void expire(PartyPeer target)
    {
        auto group = target.pending;
        if (!group || MonoTime.currTime < target.expires) return;
        auto leader = group.members[0];
        group.cancel(target);
        leader.send(inviteResult(group.id, target.info.character.choices.name, InviteResult.expiredInviter));
        target.send(inviteResult(group.id, leader.info.character.choices.name, InviteResult.expiredInvitee));
        group.prune();
    }

    static void invite(PartyPeer sender, PartyPeer target, string name, bool local)
    {
        expire(sender);
        if (target) expire(target);
        if (sender.party)
            foreach (waiting; sender.party.invites) expire(waiting);

        auto group = sender.party;
        InviteResult result;
        if (!local) result = InviteResult.wrongRealm;
        else if (!target) result = InviteResult.missing;
        else if (target is sender) result = InviteResult.self;
        else if (sender.pending || (group && group.members[0] !is sender)) result = InviteResult.denied;
        else if (target.party) result = InviteResult.grouped;
        else if (target.pending) result = InviteResult.invited;
        else if (group && group.members.length + group.invites.length >= partyLimit) result = InviteResult.full;
        else
        {
            if (!group) group = new Party(sender);
            group.invites ~= target;
            target.pending = group;
            target.expires = MonoTime.currTime + 60.seconds;
            target.send(invitation(group.id, group.roster()));
            result = InviteResult.sent;
        }
        sender.send(inviteResult(group ? group.id : 0, name, result));
    }

    static void respond(PartyPeer target, ulong id, bool accept)
    {
        expire(target);
        auto group = target.pending;
        if (!group || group.id != id) return;
        group.cancel(target);
        group.members[0].send(inviteResult(id, target.info.character.choices.name,
            accept ? InviteResult.accepted : InviteResult.declined));
        if (!accept)
        {
            group.prune();
            return;
        }
        bool existing = group.formed;
        group.add(target);
        foreach (m; group.members)
        {
            if (existing && m !is target) m.send(memberAdded(id, target.info));
            else group.refresh(m);
        }
    }

    void leave(PartyPeer who, bool disband, LeaveReason reason)
    {
        bool leader = members[0] is who;
        bool active = formed;
        if (leader || members.length <= 2)
        {
            foreach (waiting; invites)
            {
                waiting.pending = null;
                waiting.send(inviteResult(id, members[0].info.character.choices.name, InviteResult.expiredInvitee));
            }
            invites = null;
        }
        members = members.filter!(p => p !is who).array;
        who.party = null;
        if (active) who.send(partyLeft(id, reason));
        if ((leader && disband) || members.length < 2)
        {
            foreach (remaining; members)
            {
                remaining.party = null;
                remaining.send(partyLeft(id, LeaveReason.disband));
            }
            members = null;
            return;
        }
        foreach (remaining; members)
        {
            remaining.send(memberRemoved(id, who.info.character.id, reason));
            if (leader) remaining.send(leaderChanged(id, members[0].info));
        }
    }

    static void disconnected(PartyPeer p)
    {
        if (p.pending) respond(p, p.pending.id, false);
        if (p.party) p.party.leave(p, false, LeaveReason.disconnected);
    }
}
