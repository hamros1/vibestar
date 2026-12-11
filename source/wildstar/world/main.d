module wildstar.world.main;

import std.algorithm : canFind;
import std.exception : enforce;
import std.getopt : defaultGetoptPrinter, getopt;
import std.stdio : stderr;
import wildstar.mysql : DbConfig, MySql, loadMySql;
import wildstar.realm : LocalRealm;
import wildstar.world.creature : CreatureSpawn, CreatureSpawnStore, loadCreatureSpawns;
import wildstar.world.server : listenUser;
import wildstar.cluster.worker : listenWorker;
import wildstar.cluster.remote : RemoteVisit;
import wildstar.world.visit : SimulationVisit;
import wildstar.world.instances : InstanceMaps;
import wildstar.world.port : Admission, PrepareVisit;

int main(string[] args)
{
    try
    {
        LocalRealm realm;
        string creationTable, worker, connectWorker;
        string[] privateWorkers;
        bool privateInstance;
        auto options = getopt(args,
            "worker", "Run a simulation worker on a named local socket.", &worker,
            "connect-worker", "Run User and send gameplay to this local worker.", &connectWorker,
            "private-worker", "Private instance worker name (repeat for a pool).", &privateWorkers,
            "private-instance", "Host private instances on this worker.", &privateInstance,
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
        foreach (i, name; privateWorkers)
            enforce(connectWorker.length && name.length && name.length <= 60 && name != connectWorker &&
                !privateWorkers[0 .. i].canFind(name), "Expected distinct public and private worker names");
        InstanceMaps maps;
        if (!connectWorker.length)
        {
            CreatureSpawn[] spawns;
            {
                auto db = new MySql(database);
                scope (exit) db.close();
                spawns = loadCreatureSpawns(db, realm.id);
            }
            stderr.writefln("Loaded %s creature spawns for realm %s", spawns.length, realm.id);
            maps = new InstanceMaps(spawns, privateInstance ? null : new CreatureSpawnStore(database, realm.id));
            maps.start(privateInstance);
        }
        if (worker.length) listenWorker(maps, worker, privateInstance);
        else
        {
            PrepareVisit prepare;
            if (connectWorker.length)
                prepare = (name) => RemoteVisit.reserve(name.length ? name : connectWorker, name.length != 0);
            else
            {
                auto map = maps.acquire(0);
                prepare = (name) => Admission((arrival, host) => SimulationVisit.open(map, arrival, host));
            }
            listenUser(realm, database, creationTable, prepare, privateWorkers);
        }
        return 0;
    }
    catch (Exception e)
    {
        stderr.writeln(e.msg);
        return 1;
    }
}
