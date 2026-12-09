module wildstar.world.main;

import std.exception : enforce;
import std.getopt : defaultGetoptPrinter, getopt;
import std.stdio : stderr;
import wildstar.mysql : DbConfig, MySql, loadMySql;
import wildstar.realm : LocalRealm;
import wildstar.world.creature : CreatureSpawn, loadCreatureSpawns;
import wildstar.world.server : startMap, listenUser;
import wildstar.cluster.worker : listenWorker;
import wildstar.cluster.remote : RemoteVisit;
import wildstar.world.visit : SimulationVisit;
import wildstar.world.map : LocalMap;
import wildstar.world.port : OpenVisit;

int main(string[] args)
{
    try
    {
        LocalRealm realm;
        string creationTable, worker, connectWorker;
        auto options = getopt(args,
            "worker", "Run a simulation worker on a named local socket.", &worker,
            "connect-worker", "Run User and send gameplay to this local worker.", &connectWorker,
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
        enforce(!worker.length || !connectWorker.length, "Choose one worker role");
        LocalMap map;
        if (!connectWorker.length)
        {
            CreatureSpawn[] spawns;
            {
                auto db = new MySql(database);
                scope (exit) db.close();
                spawns = loadCreatureSpawns(db, realm.id);
            }
            stderr.writefln("Loaded %s creature spawns for realm %s", spawns.length, realm.id);
            map = startMap(spawns);
        }
        if (worker.length) listenWorker(map, worker);
        else
        {
            OpenVisit openVisit;
            if (connectWorker.length)
                openVisit = (arrival, host) => RemoteVisit.open(connectWorker, arrival, host);
            else
                openVisit = (arrival, host) => SimulationVisit.open(map, arrival, host);
            listenUser(realm, database, creationTable, openVisit);
        }
        return 0;
    }
    catch (Exception e)
    {
        stderr.writeln(e.msg);
        return 1;
    }
}
