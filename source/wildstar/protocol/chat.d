module wildstar.protocol.chat;

import std.algorithm : all, any;
import std.exception : enforce;
import std.utf : codeLength;
import wildstar.world.map : ChatLine, WorldUnit;
import wildstar.protocol.bits : BitReader, BitWriter;
import wildstar.protocol.frame : encodeFrame;
import wildstar.realm : LocalRealm;

@safe:

enum ubyte realmTag = 0x0b;
enum ushort chatSend = 0x01c3;
enum ushort chatWhisper = 0x01d4;
enum ChatChannel : ushort { system = 2, say = 4, whisper = 6 }
private enum maxChatBody = 4096;

struct Whisper
{
    string targetName, targetRealm;
    ChatLine line;
    bool accountWhisper;
}

/// Return an empty line for unsupported channels, linked messages or invalid chat text.
ChatLine readSay(const(ubyte)[] body)
{
    if (body.length > maxChatBody)
        return ChatLine.init;
    auto reader = BitReader(body);
    if (reader.get!14() != ChatChannel.say)
        return ChatLine.init;
    if (reader.get!32() != 0 || reader.get!32() != 0) // built-in channel ID
        return ChatLine.init;
    ChatLine line;
    if (readChatLine(reader, line))
        enforce(reader.remaining < 8, "Trailing chat data");
    return line;
}

Whisper readWhisper(const(ubyte)[] body)
{
    if (body.length > maxChatBody)
        return Whisper.init;
    auto reader = BitReader(body);
    Whisper request;
    request.targetName = reader.wideString();
    request.targetRealm = reader.wideString();
    if (readChatLine(reader, request.line))
    {
        request.accountWhisper = reader.get!1() != 0;
        enforce(reader.remaining < 8, "Trailing whisper data");
    }
    return request;
}

// A linked line has a different layout after the link count.
private bool readChatLine(ref BitReader reader, out ChatLine line)
{
    auto text = reader.wideString();
    if (reader.get!5() != 0) // chat links
        return false;
    auto id = cast(ushort)reader.get!16();
    if (codeLength!wchar(text) <= 499 && !text.all!(c => c == ' ') && !text.any!barredInChat)
        line = ChatLine(id, text);
    return true;
}

private bool barredInChat(dchar c)
{
    // Controls, separators and illegal UTF-16 units barred by the client.
    switch (c)
    {
        case 0x00: .. case 0x1f:
        case 0x7f: .. case 0xa0:
        case 0xfdd0: .. case 0xfdef:
        case 0xad, 0x0a0d, 0x0d0a, 0x2028, 0x2029, 0xfeff, 0xfffe, 0xffff:
            return true;
        default:
            return false;
    }
}

ubyte[] chatAccepted(ushort chatId, string displayName, string realmName, uint speakerUnit)
{
    BitWriter b;
    b.put!16(chatId);
    b.put!1(0); // GM
    b.put!5(0); // linked items
    b.wideString(displayName);
    b.wideString(realmName);
    b.put!32(speakerUnit);
    b.put!8(0);
    return encodeFrame(0x01c2, b.bytes);
}

ubyte[] whisperFailed(const Whisper request)
{
    BitWriter b;
    b.wideString(request.targetName);
    b.put!1(request.accountWhisper);
    b.put!16(request.line.chatId);
    return encodeFrame(0x01d9, b.bytes);
}

ubyte[] chatReceived(ChatChannel channel, const WorldUnit speaker, string text)
{
    return chatReceived(channel, speaker.character.id, speaker.character.choices.name, speaker.id, text);
}

ubyte[] chatReceived(ChatChannel channel, ulong characterId, string name, uint unitId, string text)
{
    BitWriter b;
    b.put!14(channel);
    b.put!64(0); // built-in channel
    b.put!3(0);  // GM, self, auto-response
    b.put!14(LocalRealm.id);
    b.put!64(characterId);
    b.wideString(name);
    b.wideString(""); // sender is on this realm
    b.put!3(0); // presence
    b.wideString(text);
    b.put!5(0); // links
    b.put!1(0); // cross-faction flag
    b.put!16(0);
    b.put!32(unitId);
    b.put!8(0);
    return encodeFrame(0x01c8, b.bytes);
}
