module wildstar.handoff;

import std.digest.sha : sha256Of;
import wildstar.mysql : MySql;
import wildstar.realm : WorldGrant;

void publishTicket(MySql db, string owner, WorldGrant grant)
{
    auto digest = sha256Of(grant.sessionKey[]);
    db.execute!(`INSERT INTO realm_tickets (owner,account_id,realm,key_hash,expires_at)
        VALUES (?,?,?,?,UTC_TIMESTAMP(6) + INTERVAL 2 MINUTE)
        ON DUPLICATE KEY UPDATE account_id=VALUES(account_id),realm=VALUES(realm),
            key_hash=VALUES(key_hash),expires_at=VALUES(expires_at)`)(
        owner, grant.accountId, grant.realmId, digest[]);
}

bool redeemTicket(MySql db, string owner, WorldGrant grant)
{
    auto digest = sha256Of(grant.sessionKey[]);
    return db.execute!(`DELETE FROM realm_tickets WHERE owner=? AND account_id=? AND realm=?
        AND key_hash=? AND expires_at > UTC_TIMESTAMP(6)`)(
        owner, grant.accountId, grant.realmId, digest[]) == 1;
}
