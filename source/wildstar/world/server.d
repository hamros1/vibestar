module wildstar.world.server;

import std.socket : InternetAddress;
import std.stdio : stdout, writefln;
import wildstar.net.server : acceptLoop, bindLoopback;
import wildstar.protocol.auth : serverGreeting;
import wildstar.protocol.envelope : worldEnvelope, wrap;
import wildstar.realm : LocalRealm;
import wildstar.world.map : LocalMap;
import wildstar.world.user : RealmUser;
import wildstar.mysql : DbConfig;

void listenWorld(LocalRealm realm, DbConfig database, string creationTable)
{
    auto world = bindLoopback(realm.port);
    scope (exit) world.close();
    realm.port = (cast(InternetAddress)world.localAddress).port;
    auto user = new RealmUser(realm, new LocalMap, database, creationTable);
    auto greeting = wrap(worldEnvelope, serverGreeting(realm.id));
    writefln("World listening on %s for realm %s", world.localAddress, realm.name);
    stdout.flush();
    acceptLoop(world, (peer) => user.serve(peer, greeting));
}
