module wildstar.protocol.login;

import std.algorithm : reverse;
import std.uni : toLower;
import std.bitmanip : littleEndianToNative, nativeToLittleEndian;
import std.exception : enforce;
import std.utf : toUTF8;
import std.uuid : UUID;
import wildstar.realm : LocalRealm, WorldGrant;
import wildstar.protocol.bits : BitWriter;
import wildstar.protocol.auth : readHelloBuild, targetBuild;
import wildstar.protocol.frame : encodeFrame, Packet;
import wildstar.protocol.envelope : authEnvelope, clientEnvelope, buildKey, wrap, openClientEnvelope;

@safe:

struct LoginHello
{
    uint build;
    string account;
    UUID token;
}

// These fields are descriptive. Walk their lengths before spending the token.
private void validateMachineFields(const(ubyte)[] tail)
{
    void skip(size_t count)
    {
        enforce(count <= tail.length, "Incomplete client description");
        tail = tail[count .. $];
    }
    void skipWideString()
    {
        enforce(tail.length > 0, "Missing client description");
        uint length = tail[0];
        if (length & 1)
        {
            enforce(tail.length >= 2, "Incomplete string length");
            length = littleEndianToNative!ushort(tail[0 .. 2]);
            skip(2);
        }
        else
            skip(1);
        skip(2 * (length >> 1));
    }
    skip(4 * uint.sizeof); // network address, language, game mode, reserved
    foreach (i; 0 .. 3)
        skipWideString(); // CPU manufacturer, name, description
    skip(6 * uint.sizeof); // CPU properties and physical memory
    skipWideString();      // GPU description
    skip(10 * uint.sizeof); // GPU, OS and data center
    enforce(tail.length == 0, "Trailing client description data");
}

LoginHello parseLogin(ushort opcode, ubyte[] body)
{
    if (opcode == clientEnvelope)
    {
        auto inner = openClientEnvelope(Packet(opcode, body), buildKey);
        opcode = inner.opcode;
        body = inner.body;
    }
    LoginHello hello;
    hello.build = readHelloBuild(opcode, body);
    if (hello.build != targetBuild)
        return hello;
    enforce(body.length >= 14, "Incomplete login credentials");
    auto units = littleEndianToNative!ushort(body[12 .. 14]);
    size_t end = 14 + units * 2;
    enforce(units >= 2 && units <= 252 && body.length >= end + 32, "Invalid login credentials");
    enforce(body[end-2 .. end] == [0, 0], "Unterminated account name");
    wchar[] name;
    for (size_t pos = 14; pos < end - 2; pos += 2)
    {
        auto unit = littleEndianToNative!ushort(body[pos .. pos+2]);
        enforce(unit != 0, "Invalid account name");
        name ~= cast(wchar)unit;
    }
    hello.account = name.toUTF8.toLower;
    // The first GUID is the user ID. The second is the STS game token.
    ubyte[16] id = body[end+16 .. end+32];
    id[0 .. 4].reverse;
    id[4 .. 6].reverse;
    id[6 .. 8].reverse;
    hello.token = UUID(id);
    validateMachineFields(body[end+32 .. $]);
    return hello;
}

enum LoginResult : uint { accepted = 0, invalidToken = 16, wrongBuild = 19 }

ubyte[] loginReply(LoginResult result)
{
    ubyte[] inner;
    if (result == LoginResult.accepted)
        inner = encodeFrame(0x0591, new ubyte[4]);
    else
    {
        ubyte[12] denial;
        denial[0 .. 4] = nativeToLittleEndian(cast(uint)result);
        inner = encodeFrame(0x063d, denial[]);
    }
    return wrap(authEnvelope, inner);
}

ubyte[] realmMessages()
{
    return wrap(authEnvelope, encodeFrame(0x0763, new ubyte[4])); // no announcements
}

ubyte[] realmHandoff(LocalRealm realm, const ref WorldGrant grant)
{
    BitWriter body;
    body.put!32(realm.address);
    body.put!16(realm.port);
    foreach (b; grant.sessionKey)
        body.put!8(b);
    body.put!32(grant.accountId);
    body.wideString(realm.name);
    body.put!32(0); // flags
    body.put!2(0);  // PvE
    body.put!21(0); // note text ID
    return wrap(authEnvelope, encodeFrame(0x03db, body.bytes));
}
