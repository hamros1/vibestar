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
import wildstar.world.port : Admission, PrepareVisit;

int main(string[] args)
{
    try
    {
        LocalRealm realm;
        string creationTable, worker, connectWorker, privateWorker;
        bool privateInstance;
        auto options = getopt(args,
            "worker", "Run a simulation worker on a named local socket.", &worker,
            "connect-worker", "Run User and send gameplay to this local worker.", &connectWorker,
            "private-worker", "User routes the test instance to this second worker.", &privateWorker,
            "private-instance", "Serve the private copy of the test world on this worker.", &privateInstance,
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
        enforce(!privateInstance || worker.length, "--private-instance requires --worker");
        enforce(!privateWorker.length || (connectWorker.length && privateWorker != connectWorker),
            "--private-worker requires a distinct public --connect-worker");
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
            map = startMap(spawns, privateInstance);
        }
        if (worker.length) listenWorker(map, worker, privateInstance);
        else
        {
            PrepareVisit prepare;
            if (connectWorker.length)
                prepare = (isPrivate) => RemoteVisit.reserve(isPrivate ? privateWorker : connectWorker, isPrivate);
            else
                prepare = (isPrivate) => Admission((arrival, host) => SimulationVisit.open(map, arrival, host));
            listenUser(realm, database, creationTable, prepare, privateWorker.length != 0);
        }
        return 0;
    }
    catch (Exception e)
    {
        stderr.writeln(e.msg);
        return 1;
    }
}
