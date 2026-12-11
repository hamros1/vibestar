module wildstar.world.server;

import std.socket : InternetAddress;
import std.stdio : stdout, writefln;
import wildstar.net.server : acceptLoop, bindLoopback;
import wildstar.protocol.auth : serverGreeting;
import wildstar.protocol.envelope : worldEnvelope, wrap;
import wildstar.realm : LocalRealm;
import wildstar.world.port : PrepareVisit;
import wildstar.world.user : RealmUser;
import wildstar.mysql : DbConfig, MySql;

void listenUser(LocalRealm realm, DbConfig database, string creationTable, PrepareVisit prepare, string[] privateWorkers)
{
    {
        auto db = new MySql(database);
        scope (exit) db.close();
        db.query!(`SELECT c.id FROM characters c JOIN character_rosters r
            ON r.owner=c.owner AND r.realm=c.realm
            LEFT JOIN character_locations l ON l.character_id=c.id LIMIT 0`)();
        db.query!"SELECT owner FROM realm_tickets LIMIT 0"();
        db.query!"SELECT account_id FROM account_gm LIMIT 0"();
        db.query!"SELECT id,character_id,worker FROM practice_instance LIMIT 0"();
        db.query!"SELECT character_id FROM character_private_instance LIMIT 0"();
        db.query!"SELECT claim_key,character_id FROM character_loot_receipt LIMIT 0"();
        db.query!"SELECT guid,item_id,bag_slot,stack_count FROM character_inventory LIMIT 0"();
    }
    auto world = bindLoopback(realm.port);
    scope (exit) world.close();
    realm.port = (cast(InternetAddress)world.localAddress).port;
    auto user = new RealmUser(realm, prepare, database, creationTable, privateWorkers);
    auto greeting = wrap(worldEnvelope, serverGreeting(realm.id));
    writefln("World listening on %s for realm %s", world.localAddress, realm.name);
    stdout.flush();
    acceptLoop(world, (peer) => user.serve(peer, greeting));
}
