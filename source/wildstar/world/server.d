module wildstar.world.server;

import core.thread : Thread;
import core.time : MonoTime, msecs;
import std.algorithm : any;
import std.socket : InternetAddress;
import std.stdio : stdout, writefln;
import wildstar.net.server : acceptLoop, bindLoopback;
import wildstar.protocol.auth : serverGreeting;
import wildstar.protocol.envelope : worldEnvelope, wrap;
import wildstar.realm : LocalRealm;
import wildstar.world.map : LocalMap;
import wildstar.world.creature : CreatureSpawn;
import wildstar.world.user : RealmUser;
import wildstar.mysql : DbConfig;

void listenWorld(LocalRealm realm, DbConfig database, string creationTable, CreatureSpawn[] spawns)
{
    auto world = bindLoopback(realm.port);
    scope (exit) world.close();
    realm.port = (cast(InternetAddress)world.localAddress).port;
    auto map = new LocalMap(spawns, (id) => RealmUser.saveDeath(database, id));
    auto user = new RealmUser(realm, map, database, creationTable);
    if (spawns.any!(s => s.wanderRadius > 0 || s.trainingTarget || s.meleeDamage))
    {
        auto simulation = new Thread({
            auto start = MonoTime.currTime;
            while (true)
            {
                map.tick((MonoTime.currTime - start).total!"msecs");
                Thread.sleep(100.msecs);
            }
        });
        simulation.isDaemon = true;
        simulation.start();
    }
    auto greeting = wrap(worldEnvelope, serverGreeting(realm.id));
    writefln("World listening on %s for realm %s", world.localAddress, realm.name);
    stdout.flush();
    acceptLoop(world, (peer) => user.serve(peer, greeting));
}
