module wildstar.world.main;

import std.exception : enforce;
import std.getopt : defaultGetoptPrinter, getopt;
import std.stdio : stderr;
import wildstar.mysql : DbConfig, MySql, loadMySql;
import wildstar.realm : LocalRealm;
import wildstar.world.creature : CreatureSpawn, loadCreatureSpawns;
import wildstar.world.server : listenWorld;

int main(string[] args)
{
    try
    {
        LocalRealm realm;
        string creationTable;
        auto options = getopt(args,
            "creation-table", "Extracted build-16042 CharacterCreation.tbl.", &creationTable,
            "world-port", "Realm TCP port (default 24000, 0 for automatic).", &realm.port,
            "realm-name", "Local PvE realm name.", &realm.name);
        if (options.helpWanted)
        {
            defaultGetoptPrinter("WildStar world server", options.options);
            return 0;
        }
        enforce(args.length == 1, "Unexpected argument. Use --help for usage.");
        realm.validateName();
        loadMySql();
        auto database = DbConfig.fromEnvironment();
        CreatureSpawn[] spawns;
        {
            auto db = new MySql(database);
            scope (exit) db.close();
            db.query!(`SELECT c.id FROM characters c JOIN character_rosters r
                ON r.owner=c.owner AND r.realm=c.realm
                LEFT JOIN character_locations l ON l.character_id=c.id LIMIT 0`)();
            db.query!"SELECT owner FROM realm_tickets LIMIT 0"();
            spawns = loadCreatureSpawns(db, realm.id);
        }
        stderr.writefln("Loaded %s creature spawns for realm %s", spawns.length, realm.id);
        listenWorld(realm, database, creationTable, spawns);
        return 0;
    }
    catch (Exception e)
    {
        stderr.writeln(e.msg);
        return 1;
    }
}
