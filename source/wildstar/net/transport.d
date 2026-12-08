module wildstar.net.transport;

import core.stdc.errno : errno, EINTR;
import core.time : Duration, MonoTime, seconds;
import std.exception : enforce;
import std.socket : Socket, SocketOption, SocketOptionLevel;
import wildstar.protocol.frame : decodeHeader, encodeFrame, headerSize, Packet;

Packet readFrame(Socket peer, Duration timeout)
{
    return readFrame(peer, MonoTime.currTime + timeout);
}

private Packet readFrame(Socket peer, MonoTime deadline)
{
    ubyte[headerSize] bytes;
    receiveExactly(peer, bytes[], deadline);
    auto header = decodeHeader(bytes);
    auto body = new ubyte[header.bodySize];
    receiveExactly(peer, body, deadline);
    return Packet(header.opcode, body);
}

// These control frames travel outside the encrypted envelope, even after login.
bool handleControl(Packet packet, scope void delegate(ubyte[]) sendReply)
{
    switch (packet.opcode)
    {
        case 0:
            enforce(packet.body.length == 1, "Invalid transport ping");
            sendReply(encodeFrame(1, packet.body));
            return true;
        case 1, 2: // ping answer and reserved transport message
            return true;
        default:
            return false;
    }
}

Packet readHello(Socket peer, Duration timeout)
{
    auto deadline = MonoTime.currTime + timeout;
    while (true)
    {
        auto packet = readFrame(peer, deadline);
        if (!handleControl(packet, frame => sendAll(peer, frame)))
            return packet;
    }
}

size_t receiveSome(Socket peer, ubyte[] bytes, MonoTime deadline)
{
    while (true)
    {
        auto remaining = deadline - MonoTime.currTime;
        enforce(remaining.total!"msecs" > 0, "Receive timed out");
        peer.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, remaining);
        auto count = peer.receive(bytes);
        if (count < 0 && errno == EINTR)
            continue;
        enforce(count > 0, "Peer disconnected or timed out");
        return cast(size_t)count;
    }
}

void receiveExactly(Socket peer, ubyte[] bytes, MonoTime deadline)
{
    while (bytes.length)
        bytes = bytes[receiveSome(peer, bytes, deadline) .. $];
}

void sendAll(Socket peer, const(ubyte)[] bytes)
{
    peer.setOption(SocketOptionLevel.SOCKET, SocketOption.SNDTIMEO, 5.seconds);
    while (bytes.length)
    {
        auto sent = peer.send(bytes);
        if (sent < 0 && errno == EINTR)
            continue;
        enforce(sent > 0, "Could not send response");
        bytes = bytes[sent .. $];
    }
}
