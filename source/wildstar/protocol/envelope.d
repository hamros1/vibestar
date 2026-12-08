module wildstar.protocol.envelope;

import std.bitmanip : littleEndianToNative, nativeToLittleEndian;
import std.exception : enforce;
import wildstar.protocol.auth : targetBuild, protocolVersion;
import wildstar.protocol.frame : encodeFrame, headerSize, Packet;

@safe:

private enum ulong initial = 0x718da9074f2deb91;
private enum ulong factor = 0xaa7f8ea9;
enum ulong buildKey = (((initial + 0x5b88d61139619662UL) * factor + targetBuild)
    * factor + protocolVersion) * factor;
enum ushort clientEnvelope = 0x0244;
enum ushort authEnvelope = 0x0076;
enum ushort worldEnvelope = 0x03dc;

ulong worldKey(const ref ubyte[16] sessionKey)
{
    ulong key = initial;
    foreach (b; sessionKey)
        key = (key + b) * factor;
    return (key + buildKey) * factor;
}

// The packet cipher restarts from the connection key for each envelope.
private void transform(ubyte[] data, bool encrypt, ulong key)
{
    ulong seed = initial;
    ulong word = (seed + key) * factor;
    ubyte[128] table;
    foreach (i; 0 .. 16)
    {
        table[i*8 .. (i+1)*8] = nativeToLittleEndian(word);
        seed = (seed + word) * factor;
        word = (word + key) * factor;
    }
    auto state = nativeToLittleEndian(seed);
    auto first = 0xaa7f8eaaU * cast(uint)data.length;
    foreach (i, ref value; data)
    {
        auto lane = i % 8;
        auto block = (first + i / 8) % 16;
        auto original = value;
        value ^= state[lane] ^ table[8 * block + lane];
        state[lane] = encrypt ? value : original;
    }
}

ubyte[] wrap(ushort envelope, ubyte[] inner, ulong key = buildKey)
{
    transform(inner[4 .. $], true, key);
    return encodeFrame(envelope, inner);
}

Packet openClientEnvelope(Packet packet, ulong key)
{
    import std.format : format;
    auto body = packet.body;
    enforce(packet.opcode == clientEnvelope, format!"Expected client envelope, received opcode 0x%04x"(packet.opcode));
    checkInnerLength(body);
    transform(body[4 .. $], false, key);
    auto opcode = littleEndianToNative!ushort(body[4 .. 6]);
    if (opcode == 0x025c) // one additional clear inner frame
    {
        body = body[6 .. $];
        checkInnerLength(body);
        opcode = littleEndianToNative!ushort(body[4 .. 6]);
    }
    return Packet(opcode, body[6 .. $]);
}

private void checkInnerLength(const(ubyte)[] body)
{
    enforce(body.length >= headerSize && littleEndianToNative!uint(body[0 .. 4]) == body.length,
        "Invalid client envelope length");
}

/// A client tagged message carries a five-bit tag, byte padding and a clear frame.
Packet openTagged(ubyte[] body, out ubyte tag)
{
    enforce(body.length >= 1, "Missing world message tag");
    tag = body[0] & 31;
    auto inner = body[1 .. $];
    checkInnerLength(inner);
    return Packet(littleEndianToNative!ushort(inner[4 .. 6]), inner[headerSize .. $]);
}

unittest
{
    // Published build-key packet vector, independent of our envelope round trip.
    ubyte[] bytes = [0x92, 0x05, 0xaa, 0x3e, 0];
    transform(bytes, true, buildKey);
    assert(bytes == [0xd3, 0x63, 0x07, 0x90, 0x0c]);
    transform(bytes, false, buildKey);
    assert(bytes == [0x92, 0x05, 0xaa, 0x3e, 0]);
    ubyte[16] ticket;
    foreach (i, ref b; ticket)
        b = cast(ubyte)(i + 1);
    assert(worldKey(ticket) == 0xe096253f50c8934eUL);
}
