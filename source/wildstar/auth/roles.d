module wildstar.auth.roles;

import std.conv : to;
import std.exception : enforce;
import std.uni : toLower;
import wildstar.mysql : MySql;

bool isGameMaster(MySql db, string login)
{
    return db.query!(`SELECT g.account_id FROM account_gm g
        JOIN player_accounts a ON a.id=g.account_id WHERE a.login=?`)(login.toLower).length != 0;
}

void setGameMaster(MySql db, string login, bool grant)
{
    auto rows = db.query!"SELECT id FROM player_accounts WHERE login=?"(login.toLower);
    enforce(rows.length == 1, "Unknown player account");
    auto id = rows[0][0].to!uint;
    if (grant)
        db.execute!(`INSERT INTO account_gm (account_id) VALUES (?)
            ON DUPLICATE KEY UPDATE account_id=VALUES(account_id)`)(id);
    else db.execute!"DELETE FROM account_gm WHERE account_id=?"(id);
}
