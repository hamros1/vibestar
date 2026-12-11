module wildstar.auth.main;

import std.exception : enforce;
import std.getopt : defaultGetoptPrinter, getopt;
import std.process : environment;
import std.stdio : stderr, writefln;
import wildstar.auth.accounts : createAccount;
import wildstar.auth.roles : setGameMaster;
import wildstar.auth.server : listenAuth;
import wildstar.mysql : DbConfig, MySql, loadMySql;
import wildstar.realm : LocalRealm;

int main(string[] args)
{
    try
    {
        LocalRealm realm;
        ushort port = 23115, stsPort = 6600;
        string createLogin, grantGm, revokeGm;
        auto options = getopt(args,
            "world-port", "Realm TCP port advertised to clients (default 24000).", &realm.port,
            "realm-name", "Advertised realm name.", &realm.name,
            "create-account", "Create a player login using WILDSTAR_PASSWORD, then exit.", &createLogin,
            "grant-gm", "Grant GM commands to an existing account, then exit.", &grantGm,
            "revoke-gm", "Remove GM access from an account, then exit.", &revokeGm,
            "sts-port", "Loopback STS port (default 6600, 0 for automatic).", &stsPort,
            "port", "Loopback binary auth port (default 23115, 0 for automatic).", &port);
        if (options.helpWanted)
        {
            defaultGetoptPrinter("WildStar auth server", options.options);
            return 0;
        }
        enforce(args.length == 1, "Unexpected argument. Use --help for usage.");
        realm.validateName();
        loadMySql();
        auto database = DbConfig.fromEnvironment();
        {
            auto db = new MySql(database);
            scope (exit) db.close();
            enforce((createLogin !is null) + (grantGm !is null) + (revokeGm !is null) <= 1,
                "Choose one account operation");
            if (grantGm !is null || revokeGm !is null)
            {
                setGameMaster(db, grantGm !is null ? grantGm : revokeGm, grantGm !is null);
                writefln("GM access %s.", grantGm !is null ? "granted" : "revoked");
                return 0;
            }
            if (createLogin !is null)
            {
                auto id = createAccount(db, createLogin, environment.get("WILDSTAR_PASSWORD", ""));
                writefln("Created player account %s", id);
                return 0;
            }
            db.query!"SELECT id,login,srp_salt,srp_verifier FROM player_accounts LIMIT 0"();
            db.query!"SELECT owner FROM realm_tickets LIMIT 0"();
        }
        enforce(realm.port != 0, "Auth requires the listening realm's port");
        listenAuth(port, stsPort, realm, database);
        return 0;
    }
    catch (Exception e)
    {
        stderr.writeln(e.msg);
        return 1;
    }
}
