module wildstar.auth.tokens;

import core.time : MonoTime, minutes;
import std.uuid : UUID;
import wildstar.auth.sts.crypto : fillRandom, sameSecret;

import wildstar.realm : WorldGrant;

/// STS and binary auth share these short-lived tokens inside the auth process.
final class GameTokens
{
    private struct Ticket
    {
        UUID id;
        uint accountId;
        MonoTime expires;
    }
    private Ticket[string] tickets;

    private void delegate(string, WorldGrant) publish;
    this(void delegate(string, WorldGrant) publish) { this.publish = publish; }

    UUID issue(string login, uint accountId, MonoTime now = MonoTime.currTime)
    {
        synchronized (this)
        {
            UUID id;
            fillRandom(id.data[]);
            id.data[6] = (id.data[6] & 15) | 0x40;
            id.data[8] = (id.data[8] & 63) | 0x80;
            tickets[login] = Ticket(id, accountId, now + 2.minutes);
            return id;
        }
    }

    bool exchange(string login, UUID id, ushort realmId, out WorldGrant grant, MonoTime now = MonoTime.currTime)
    {
        synchronized (this)
        {
            auto ticket = login in tickets;
            if (!ticket)
                return false;
            if (now >= ticket.expires)
            {
                tickets.remove(login);
                return false;
            }
            if (!sameSecret(ticket.id.data[], id.data[]))
                return false;
            grant.accountId = ticket.accountId;
            grant.realmId = realmId;
            fillRandom(grant.sessionKey[]);
            publish(login, grant);
            tickets.remove(login);
            return true;
        }
    }
}

unittest
{
    import core.time : seconds;
    WorldGrant published;
    auto tokens = new GameTokens((string login, WorldGrant grant) { published = grant; });
    auto now = MonoTime.currTime;
    WorldGrant grant;
    auto old = tokens.issue("alice", 47, now);
    auto id = tokens.issue("alice", 47, now);
    assert(!tokens.exchange("alice", old, 1, grant, now));
    assert(!tokens.exchange("bob", id, 1, grant, now));
    assert(tokens.exchange("alice", id, 1, grant, now));
    assert(!tokens.exchange("alice", id, 1, grant, now));
    id = tokens.issue("alice", 47, now);
    assert(!tokens.exchange("alice", id, 1, grant, now + 120.seconds));
    assert(published.accountId == 47 && published.realmId == 1);
}
