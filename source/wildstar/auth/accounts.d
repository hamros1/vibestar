module wildstar.auth.accounts;

import std.conv : to;
import std.exception : enforce;
import std.uni : toLower;
import std.utf : toUTF16;
import wildstar.mysql : MySql, DbError;
import wildstar.auth.sts.crypto : Credentials;

uint createAccount(MySql db, string name, string password)
{
    auto login = name.toLower;
    enforce(login.length && login.toUTF16.length <= 251, "Login must be 1 to 251 UTF-16 units");
    foreach (dchar c; login)
        enforce(c >= 0x20 && c != 0xfffe && c != 0xffff, "Invalid character in login");
    auto account = Credentials.create(login, password);
    try
        db.execute!(`INSERT INTO player_accounts (login,srp_salt,srp_verifier) VALUES (?,?,?)`)(
            login, account.salt[], account.verifier[]);
    catch (DbError e)
    {
        if (e.code == 1062) throw new Exception("Player account already exists");
        throw e;
    }
    return db.lastId.to!uint;
}

Credentials loadAccount(MySql db, string name)
{
    auto login = name.toLower;
    auto rows = db.query!"SELECT id,srp_salt,srp_verifier FROM player_accounts WHERE login=?"(login);
    enforce(rows.length == 1, "Unknown player account");
    auto row = rows[0];
    Credentials account;
    enforce(row[1].length == account.salt.length && row[2].length == account.verifier.length,
        "Invalid stored player credentials");
    account.accountId = row[0].to!uint;
    account.login = login;
    account.salt[] = cast(const(ubyte)[])row[1];
    account.verifier[] = cast(const(ubyte)[])row[2];
    return account;
}
