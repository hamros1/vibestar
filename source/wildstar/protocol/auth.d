module wildstar.protocol.auth;

import wildstar.protocol.bits : BitWriter;
import std.bitmanip : littleEndianToNative;
import std.exception : enforce;
import wildstar.protocol.frame : encodeFrame;

@safe:

enum uint targetBuild = 16042;
enum uint protocolVersion = 0x097998A0;
private enum ushort serverHello = 0x0003;
private enum ushort clientHelloAuth = 0x0592;

ubyte[] serverGreeting(uint realmId = 0)
{
    BitWriter body;
    body.put!32(targetBuild);
    body.put!32(realmId);
    body.put!32(realmId ? 21 : 0); // realm group ID
    body.put!32(0);          // realm group enum
    body.put!64(0);          // startup time
    body.put!16(0);          // advertised listen port
    body.put!5(realmId ? 11 : 3); // world or auth connection
    body.put!32(protocolVersion); // auth message
    body.put!32(0);          // process ID
    body.put!64(0);          // process creation time
    body.put!32(0);          // reserved
    return encodeFrame(serverHello, body.bytes);
}

/// Decode the build before interpreting the version-specific login fields.
uint readHelloBuild(ushort opcode, const(ubyte)[] body)
{
    enforce(opcode == clientHelloAuth, "Expected ClientHelloAuth");
    enforce(body.length >= uint.sizeof, "Missing ClientHelloAuth build");
    return littleEndianToNative!uint(body[0 .. 4]);
}

unittest
{
    import std.exception : assertThrown;
    ubyte[] body = [0xaa, 0x3e, 0, 0, 7];
    assert(readHelloBuild(clientHelloAuth, body) == targetBuild);
    assertThrown(readHelloBuild(clientHelloAuth, body[0 .. 3]));
    assertThrown(readHelloBuild(serverHello, body));
}
