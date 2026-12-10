module wildstar.world.party;

import core.time : MonoTime, seconds;
import std.algorithm : any, filter;
import std.array : array;
import std.bitmanip : littleEndianToNative;
import std.uuid : randomUUID;
import wildstar.protocol.party;
import wildstar.world.character : Character, InstanceRoute;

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
    // The first worker reservation pins this route for the lifetime of the party.
    InstanceRoute practice;
    private PartyPeer[] members, invites;

    private this(PartyPeer founder)
    {
        auto uuid = randomUUID();
        // Keep IDs exactly representable when an addon passes one through Lua.
        auto value = littleEndianToNative!ulong(uuid.data[0 .. 8]) & ((1UL << 53) - 1);
        id = value ? value : 1;
        add(founder);
    }

    private void add(PartyPeer peer)
    {
        assert(members.length < partyLimit);
        uint slot = 1;
        while (members.any!(m => m.info.index == slot)) ++slot;
        peer.info.index = slot;
        peer.party = this;
        members ~= peer;
    }

    bool formed() const { return members.length >= 2; }

    ulong[] characterIds() const
    {
        ulong[] ids;
        foreach (p; members) ids ~= p.info.character.id;
        return ids;
    }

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

    void refreshMembers()
    {
        foreach (p; members) refresh(p);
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

    private static void expireInvitations(PartyPeer peer)
    {
        expire(peer);
        if (peer.party)
            foreach (waiting; peer.party.invites) expire(waiting);
    }

    static void invite(PartyPeer sender, PartyPeer target, string name, bool local)
    {
        expireInvitations(sender);
        if (target) expireInvitations(target);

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
            if (leader)
            {
                remaining.send(leaderChanged(id, members[0].info));
                remaining.send(leaderPermissions(id, members[0].info));
            }
        }
    }

    static void disconnected(PartyPeer p)
    {
        if (p.pending) respond(p, p.pending.id, false);
        if (p.party) p.party.leave(p, false, LeaveReason.disconnected);
    }
}

unittest
{
    PartyPeer[] players;
    foreach (i; 0 .. 6)
    {
        Character c;
        c.id = i + 1;
        players ~= new PartyPeer(c, (frame) {});
    }
    auto leader = players[0];
    Party.invite(leader, players[1], "", true);
    auto stale = leader.party.id;
    players[1].expires = MonoTime.currTime;
    Party.respond(players[1], stale, true);
    assert(!leader.party && !players[1].party);

    foreach (player; players[1 .. 5])
    {
        Party.invite(leader, player, "", true);
        Party.respond(player, leader.party.id, true);
    }
    auto party = leader.party;
    party.practice = InstanceRoute(party.id | (1UL << 63), "practice");
    Party.invite(leader, players[5], "", true);
    assert(players[5].pending is null);
    Party.disconnected(leader);
    assert(party.members.length == 4 && party.members[0] is players[1]);
    Party.invite(players[2], players[5], "", true);
    assert(players[5].pending is null);
    Party.invite(players[1], players[5], "", true);
    Party.respond(players[5], party.id, true);
    assert(players[5].party is party && players[5].info.index == 1);
    assert(party.practice.worker == "practice");
    party.leave(players[1], true, LeaveReason.disband);
    foreach (player; players) assert(player.party is null);
}
