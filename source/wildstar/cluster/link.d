module wildstar.cluster.link;

import core.sys.posix.sys.socket : getsockopt, socklen_t, SOL_SOCKET;
import core.sys.posix.unistd : geteuid;
import core.time : seconds;
import std.conv : to;
import std.exception : enforce;
import std.socket;
import wildstar.cluster.wire;
import wildstar.net.transport : readFrame, sendAll;
import wildstar.protocol.frame : Packet, encodeFrame;

/// Linux abstract sockets vanish with the listener. Both ends verify the OS peer.
private UnixAddress address(string kind, string name)
{
    enforce(name.length > 0 && name.length <= 60, "Invalid local worker name");
    return new UnixAddress("\0wildstar." ~ geteuid().to!string ~ "." ~ kind ~ "." ~ name);
}

Socket listener(string kind, string name)
{
    auto s = new Socket(AddressFamily.UNIX, SocketType.STREAM);
    scope (failure) s.close();
    s.bind(address(kind, name));
    s.listen(16);
    return s;
}

Socket connect(string kind, string name)
{
    auto s = new Socket(AddressFamily.UNIX, SocketType.STREAM);
    scope (failure) s.close();
    s.connect(address(kind, name));
    peerPid(s);
    return s;
}

int peerPid(Socket s)
{
    import core.sys.posix.sys.types : pid_t, uid_t, gid_t;
    struct Credentials { pid_t pid; uid_t uid; gid_t gid; }
    Credentials cred;
    socklen_t n = cred.sizeof;
    enum linuxPeerCredentials = 17; // SO_PEERCRED on Linux x86-64
    enforce(getsockopt(s.handle, SOL_SOCKET, linuxPeerCredentials, &cred, &n) == 0 &&
        n == cred.sizeof && cred.uid == geteuid(), "Unexpected local worker credentials");
    return cred.pid;
}

void sendMessage(Socket s, Message kind, const(ubyte)[] body = null)
{
    sendAll(s, encodeFrame(kind, body));
}

ubyte[] reply(Socket s)
{
    auto p = readFrame(s, 10.seconds);
    enforce(p.opcode == Message.reply, "Unexpected worker reply");
    return p.body;
}

/// Idle visits can wait indefinitely. A partial frame still has a deadline.
Packet nextMessage(Socket s)
{
    import core.stdc.errno : errno, EINTR;
    while (true)
    {
        auto reads = new SocketSet(1);
        reads.add(s);
        auto n = Socket.select(reads, null, null);
        if (n < 0 && errno == EINTR) continue;
        enforce(n == 1, "Worker channel unavailable");
        return readFrame(s, 10.seconds);
    }
}
