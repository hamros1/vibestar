module wildstar.net.server;

import core.sync.semaphore : Semaphore;
import core.thread : Thread;
import std.socket : InternetAddress, Socket, SocketOption, SocketOptionLevel, TcpSocket;
import std.stdio : stderr;

Socket bindLoopback(ushort port)
{
    auto server = new TcpSocket;
    scope (failure) server.close();
    server.setOption(SocketOptionLevel.SOCKET, SocketOption.REUSEADDR, true);
    server.bind(new InternetAddress("127.0.0.1", port));
    server.listen(16);
    return server;
}

private alias Handler = void delegate(Socket);

private void startSession(Socket peer, Semaphore slots, Handler handle)
{
    void run()
    {
        scope (exit) slots.notify();
        scope (exit) peer.close();
        try { handle(peer); }
        catch (Exception e) { stderr.writefln("Connection closed: %s", e.msg); }
    }

    auto worker = new Thread(&run);
    worker.isDaemon = true;
    worker.start();
}

void acceptLoop(Socket server, Handler handle)
{
    auto slots = new Semaphore(16);
    while (true)
    {
        auto peer = server.accept();
        if (slots.tryWait())
            startSession(peer, slots, handle);
        else
            peer.close();
    }
}
