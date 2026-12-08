module wildstar.protocol.frame;

import std.bitmanip : littleEndianToNative, nativeToLittleEndian;
import std.exception : enforce;

@safe:

enum headerSize = uint.sizeof + ushort.sizeof;
/// Local limit for the initial auth exchange, including the header.
enum maxFrameSize = 64 * 1024;

struct Packet
{
    ushort opcode;
    ubyte[] body;
}

struct FrameHeader
{
    ushort opcode;
    size_t bodySize;
}

FrameHeader decodeHeader(const(ubyte)[headerSize] header)
{
    uint size = littleEndianToNative!uint(header[0 .. 4]);
    enforce(size >= headerSize && size <= maxFrameSize, "Invalid auth frame length");
    return FrameHeader(littleEndianToNative!ushort(header[4 .. 6]), size - headerSize);
}

ubyte[] encodeFrame(ushort opcode, const(ubyte)[] body)
{
    enforce(body.length <= maxFrameSize - headerSize, "Auth frame exceeds size limit");
    auto size = cast(uint)(headerSize + body.length);
    auto frame = new ubyte[size];
    frame[0 .. 4] = nativeToLittleEndian(size);
    frame[4 .. 6] = nativeToLittleEndian(opcode);
    frame[headerSize .. $] = body;
    return frame;
}

unittest
{
    import std.exception : assertThrown;
    ubyte[headerSize] header = [6, 0, 0, 0, 0x92, 0x05];
    assert(decodeHeader(header) == FrameHeader(0x592, 0));
    header[0] = 5;
    assertThrown(decodeHeader(header));
    header[0 .. 4] = nativeToLittleEndian(cast(uint)maxFrameSize);
    assert(decodeHeader(header).bodySize == maxFrameSize - headerSize);
    header[0]++;
    assertThrown(decodeHeader(header));
}
