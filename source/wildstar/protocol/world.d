module wildstar.protocol.world;

import std.bitmanip : littleEndianToNative;
import std.exception : enforce;
import std.uni : toLower;
import std.utf : toUTF8;
import wildstar.world.character : NewCharacter;
import wildstar.protocol.characters : readCreation;
import wildstar.protocol.chat : chatSend, chatWhisper, realmTag;
import wildstar.protocol.bits : BitWriter;
import wildstar.protocol.envelope : openTagged;
import wildstar.protocol.frame : encodeFrame, Packet;
import wildstar.realm : LocalRealm, WorldGrant;

@safe:

struct WorldHello
{
    string account;
    WorldGrant grant;
}

WorldHello readWorldHello(Packet packet, ushort realmId)
{
    auto body = packet.body;
    enforce(packet.opcode == 0x058f && body.length >= 33, "Expected world hello");
    WorldHello hello;
    hello.grant.realmId = realmId;
    hello.grant.accountId = littleEndianToNative!uint(body[0 .. 4]);
    hello.grant.sessionKey[] = body[4 .. 20];
    // After the key and an unused uint64 comes a length-prefixed UTF-16LE name.
    auto name = body[28 .. $-4];
    uint units = name[0];
    if (units & 1)
    {
        enforce(name.length >= 2, "Incomplete world account name length");
        units = littleEndianToNative!ushort(name[0 .. 2]);
        name = name[2 .. $];
    }
    else
        name = name[1 .. $];
    units >>= 1;
    enforce(units > 0 && units <= 251 && name.length == 2 * units, "Invalid world account name");
    auto text = new wchar[units];
    foreach (i, ref c; text)
        c = cast(wchar)littleEndianToNative!ushort(name[i*2 .. $][0 .. 2]);
    hello.account = text.toUTF8.toLower;
    return hello;
}

ubyte[] realmList(LocalRealm realm, size_t count)
{
    BitWriter body;
    body.put!64(0);
    body.put!32(1); // realms
    body.put!32(realm.id);
    body.wideString(realm.name);
    body.put!32(0); // note text ID
    body.put!32(0); // flags
    body.put!2(0);  // PvE
    body.put!3(4);  // up
    body.put!3(0);  // low population
    body.put!32(0);
    body.put!64(0); // reserved 16 bytes
    body.put!64(0);
    body.put!14(realm.id);
    body.put!32(count); // character count
    body.wideString("");
    body.put!64(0); // last played
    body.put!64(0); // four reserved uint16s
    body.put!32(0); // announcements
    return encodeFrame(0x0761, body.bytes);
}

enum PregameAction { ignore, listRealms, chooseRealm, listCharacters, createCharacter, selectCharacter }

struct PregameRequest
{
    PregameAction action;
    NewCharacter draft;
    ulong characterId;
}

PregameRequest readPregame(Packet request, LocalRealm realm)
{
    import std.format : format;
    switch (request.opcode)
    {
        case 0x025b:
            return PregameRequest(PregameAction.createCharacter, readCreation(request.body));
        case 0x07dd:
            enforce(request.body.length == 8, "Malformed character selection");
            return PregameRequest(PregameAction.selectCharacter, NewCharacter.init,
                littleEndianToNative!ulong(request.body[0 .. 8]));
        case 0x07a4:
            enforce(!request.body.length, "Malformed realm list request");
            return PregameRequest(PregameAction.listRealms);
        case 0x07e0:
            enforce(!request.body.length, "Malformed character list request");
            return PregameRequest(PregameAction.listCharacters);
        case 0x07df:
            enforce(request.body.length == 4 &&
                littleEndianToNative!uint(request.body[0 .. 4]) == realm.id, "Unknown realm selection");
            return PregameRequest(PregameAction.chooseRealm);
        case 0x038c:
            // The client also asks the store about the character-select screen.
            ubyte tag;
            auto inner = openTagged(request.body, tag);
            if (tag == realmTag && (inner.opcode == chatSend || inner.opcode == chatWhisper))
                return PregameRequest(PregameAction.ignore);
            enforce(tag == 0x13 && inner.opcode == 0x082d && inner.body.length == 2,
                format!"Unexpected pregame tag 0x%02x with opcode 0x%04x"(tag, inner.opcode));
            return PregameRequest(PregameAction.ignore);
        case 0x0241:
            enforce(!request.body.length, "Malformed pregame keepalive");
            return PregameRequest(PregameAction.ignore);
        default:
            throw new Exception(format!"Unsupported pregame opcode 0x%04x"(request.opcode));
    }
}
