module wildstar.auth.server;

import core.stdc.errno : errno, EINTR;
import core.thread : Thread;
import core.time : Duration, seconds;
import std.socket : Socket, SocketFlags, SocketOption, SocketOptionLevel;
import std.stdio : stdout, writefln;
import wildstar.net.server : acceptLoop, bindLoopback;
import wildstar.protocol.auth : serverGreeting, targetBuild;
import wildstar.protocol.login : LoginResult, loginReply, parseLogin, realmMessages, realmHandoff;
import wildstar.realm : LocalRealm, WorldGrant;
import wildstar.mysql : MySql, DbConfig;
import wildstar.handoff : publishTicket;
import wildstar.auth.sts.session : handleSts;
import wildstar.auth.tokens : GameTokens;
import wildstar.net.transport : handleControl, readFrame, readHello, sendAll;

private void handleAuth(Socket peer, const(ubyte)[] greeting, GameTokens tokens, LocalRealm realm)
{
    sendAll(peer, greeting);
    auto packet = readHello(peer, 5.seconds);
    auto hello = parseLogin(packet.opcode, packet.body);
    WorldGrant grant;
    if (hello.build != targetBuild)
    {
        sendAll(peer, loginReply(LoginResult.wrongBuild));
        return;
    }
    if (!tokens.exchange(hello.account, hello.token, realm.id, grant))
    {
        sendAll(peer, loginReply(LoginResult.invalidToken));
        return;
    }
    sendAll(peer, loginReply(LoginResult.accepted));
    sendAll(peer, realmMessages());
    sendAll(peer, realmHandoff(realm, grant));

    // The client keeps its login connection alongside the new world socket.
    // Wait indefinitely between pings, retaining the deadline for a partial frame.
    while (true)
    {
        peer.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, Duration.zero);
        ubyte[1] first;
        auto count = peer.receive(first[], SocketFlags.PEEK);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0 || !handleControl(readFrame(peer, 5.seconds), frame => sendAll(peer, frame)))
            return;
    }
}

void listenAuth(ushort port, ushort stsPort, LocalRealm realm, DbConfig database)
{
    auto auth = bindLoopback(port);
    scope (exit) auth.close();
    auto sts = bindLoopback(stsPort);
    scope (exit) sts.close();
    auto tokens = new GameTokens((string owner, WorldGrant grant) {
        auto db = new MySql(database);
        scope (exit) db.close();
        publishTicket(db, owner, grant);
    });
    auto greeting = serverGreeting();
    auto stsThread = new Thread({
        acceptLoop(sts, (peer) => handleSts(peer, database, tokens));
    });
    stsThread.isDaemon = true;
    stsThread.start();
    writefln("Listening on %s for build %s", auth.localAddress, targetBuild);
    writefln("STS listening on %s", sts.localAddress);
    stdout.flush();
    acceptLoop(auth, (peer) => handleAuth(peer, greeting, tokens, realm));
}
