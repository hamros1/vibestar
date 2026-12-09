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
import wildstar.world.port : PrepareVisit;
import wildstar.world.map : LocalMap;
import wildstar.world.creature : CreatureSpawn;
import wildstar.world.user : RealmUser;
import wildstar.mysql : DbConfig, MySql;

LocalMap startMap(CreatureSpawn[] spawns, bool privateInstance)
{
    auto map = new LocalMap(spawns, privateInstance);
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
    return map;
}

void listenUser(LocalRealm realm, DbConfig database, string creationTable, PrepareVisit prepare, bool portalEnabled)
{
    {
        auto db = new MySql(database);
        scope (exit) db.close();
        db.query!(`SELECT c.id FROM characters c JOIN character_rosters r
            ON r.owner=c.owner AND r.realm=c.realm
            LEFT JOIN character_locations l ON l.character_id=c.id LIMIT 0`)();
        db.query!"SELECT owner FROM realm_tickets LIMIT 0"();
        db.query!"SELECT character_id FROM character_private_instance LIMIT 0"();
        db.query!"SELECT guid,item_id,bag_slot,stack_count FROM character_inventory LIMIT 0"();
    }
    auto world = bindLoopback(realm.port);
    scope (exit) world.close();
    realm.port = (cast(InternetAddress)world.localAddress).port;
    auto user = new RealmUser(realm, prepare, database, creationTable, portalEnabled);
    auto greeting = wrap(worldEnvelope, serverGreeting(realm.id));
    writefln("World listening on %s for realm %s", world.localAddress, realm.name);
    stdout.flush();
    acceptLoop(world, (peer) => user.serve(peer, greeting));
}
