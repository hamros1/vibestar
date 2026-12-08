module wildstar.auth.main;

import std.exception : enforce;
import std.getopt : defaultGetoptPrinter, getopt;
import std.process : environment;
import std.stdio : stderr, writefln;
import wildstar.auth.accounts : createAccount;
import wildstar.auth.server : listenAuth;
import wildstar.mysql : DbConfig, MySql, loadMySql;
import wildstar.realm : LocalRealm;

int main(string[] args)
{
    try
    {
        LocalRealm realm;
        ushort port = 23115, stsPort = 6600;
        string createLogin;
        auto options = getopt(args,
            "world-port", "Realm TCP port advertised to clients (default 24000).", &realm.port,
            "realm-name", "Advertised realm name.", &realm.name,
            "create-account", "Create a player login using WILDSTAR_PASSWORD, then exit.", &createLogin,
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
