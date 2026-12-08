module wildstar.world.outbox;

import core.sync.condition : Condition;
import core.sync.mutex : Mutex;
import core.thread : Thread;
import std.socket : Socket, SocketShutdown;
import wildstar.protocol.envelope : wrap, worldEnvelope;
import wildstar.net.transport : sendAll;

/// All frames for one authenticated socket pass through a single writer. Map
/// notifications enqueue here even when the recipient is blocked reading input.
final class WorldOutbox
{
    private Socket peer;
    private ulong key;
    private Mutex mutex;
    private Condition ready;
    private Thread writer;
    private struct Outgoing
    {
        ubyte[] frame;
        bool bare;
    }
    private Outgoing[] pending;
    private size_t pendingBytes;
    private bool closed;

    this(Socket peer, ulong key)
    {
        this.peer = peer;
        this.key = key;
        mutex = new Mutex;
        ready = new Condition(mutex);
        writer = new Thread(&writeLoop);
        writer.isDaemon = true;
        writer.start();
    }

    /// Takes ownership of the frame and returns whether it entered the socket's queue.
    bool send(ubyte[] frame, bool bare = false)
    {
        synchronized (mutex)
        {
            if (closed) return false;
            if (pendingBytes + frame.length > 256 * 1024)
                abortConnection();
            else
            {
                pending ~= Outgoing(frame, bare);
                pendingBytes += frame.length;
            }
            ready.notify();
            return !closed;
        }
    }

    private void abortConnection()
    {
        closed = true;
        pending = null;
        pendingBytes = 0;
        peer.shutdown(SocketShutdown.BOTH);
    }

    private void writeLoop()
    {
        try
        {
            while (true)
            {
                Outgoing[] frames;
                synchronized (mutex)
                {
                    while (!pending.length && !closed) ready.wait();
                    if (!pending.length) return;
                    frames = pending;
                    pending = null;
                    pendingBytes = 0;
                }
                foreach (item; frames)
                    sendAll(peer, item.bare ? item.frame : wrap(worldEnvelope, item.frame, key));
            }
        }
        catch (Exception)
        {
            synchronized (mutex) abortConnection();
        }
    }

    void finish()
    {
        synchronized (mutex)
        {
            closed = true;
            ready.notify();
        }
        writer.join();
    }
}
