module wildstar.auth.sts.message;

import core.time : MonoTime, seconds;
import std.algorithm : all, endsWith, min;
import std.ascii : isDigit;
import std.conv : to;
import std.exception : enforce;
import std.socket : Socket;
import std.string : fromStringz, indexOf, representation, split, toLower;
import wildstar.auth.sts.crypto : StreamCipher;
import wildstar.net.transport : receiveSome, sendAll;

struct Request
{
    string path;
    uint sequence;
    string body;
}

/// Keep read-ahead bytes in wire form. A pipelined LoginFinish uses the
/// new key even when it arrives in the same TCP segment as the proof.
struct RequestReader
{
    Socket peer;
    private ubyte[4096] buffer;
    private ubyte[] pending;

    private void read(ubyte[] output, MonoTime deadline, StreamCipher cipher)
    {
        auto remaining = output;
        while (remaining.length)
        {
            if (!pending.length)
                pending = buffer[0 .. receiveSome(peer, buffer[], deadline)];
            auto count = min(pending.length, remaining.length);
            remaining[0 .. count] = pending[0 .. count];
            pending = pending[count .. $];
            remaining = remaining[count .. $];
        }
        if (cipher) cipher.apply(output);
    }

    Request next(StreamCipher cipher)
    {
        auto deadline = MonoTime.currTime + 30.seconds;
        char[] head;
        while (!head.endsWith("\r\n\r\n"))
        {
            enforce(head.length < 4096, "STS header too large");
            ubyte[1] byteRead;
            read(byteRead[], deadline, cipher);
            enforce(byteRead[0] <= 127, "Invalid STS header");
            head ~= cast(char)byteRead[0];
        }
        size_t length;
        auto request = parseHeader(head[0 .. $-4].idup, length);
        auto body = new ubyte[length];
        read(body, deadline, cipher);
        request.body = cast(string)body;
        return request;
    }
}

private Request parseHeader(string head, out size_t length)
{
    auto lines = head.split("\r\n");
    auto first = lines[0].split(" ");
    enforce(first.length == 3 && first[0].length && first[2] == "STS/1.0", "Invalid STS request");
    string[string] headers;
    foreach (line; lines[1 .. $])
    {
        auto sep = line.indexOf(':');
        enforce(sep > 0, "Invalid STS header");
        auto key = line[0 .. sep].toLower;
        enforce(key !in headers, "Duplicate STS header");
        headers[key] = line[sep+1 .. $];
    }
    uint number(string name)
    {
        auto digits = headers.get(name, "");
        enforce(digits.length && digits.all!isDigit, "Invalid numeric STS header");
        return digits.to!uint;
    }
    length = number("l");
    enforce(length <= 16384, "STS body too large");
    return Request(first[1], "s" in headers ? number("s") : 0);
}

void reply(Socket peer, StreamCipher cipher, uint sequence, string xml, bool ok = true)
{
    auto body = xml ~ "\n";
    auto status = ok ? "200  OK" : "400  Bad Request";
    auto packet = ("STS/1.0 " ~ status ~ "\r\nl:" ~ body.length.to!string ~
        "\r\ns:" ~ sequence.to!string ~ "R\r\n\r\n" ~ body).representation.dup;
    if (cipher) cipher.apply(packet);
    sendAll(peer, packet);
}

private extern(C) nothrow
{
    void xmlInitParser();
    void* xmlReaderForMemory(const(char)*, int, const(char)*, const(char)*, int);
    int xmlTextReaderRead(void*);
    int xmlTextReaderNodeType(void*);
    int xmlTextReaderDepth(void*);
    const(char)* xmlTextReaderConstName(void*);
    const(char)* xmlTextReaderConstValue(void*);
    void xmlFreeTextReader(void*);
}

shared static this()
{
    xmlInitParser();
}

/// Extract one direct scalar child, with external resources and DTDs disabled.
string xmlField(string xml, string root, string field)
{
    enum options = 2048 | 32 | 64; // NONET, NOERROR, NOWARNING
    auto reader = xmlReaderForMemory(xml.ptr, cast(int)xml.length, null, "UTF-8", options);
    enforce(reader !is null, "Invalid STS XML");
    scope (exit) xmlFreeTextReader(reader);
    bool active, found;
    string value;
    int status;
    while ((status = xmlTextReaderRead(reader)) == 1)
    {
        auto type = xmlTextReaderNodeType(reader);
        auto depth = xmlTextReaderDepth(reader);
        enforce(type != 10 && type != 5 && depth < 16, "Unsupported STS XML");
        if (type == 1)
        {
            auto name = xmlTextReaderConstName(reader).fromStringz;
            if (depth == 0) enforce(name == root, "Unexpected XML root");
            if (depth == 1)
            {
                active = name == field;
                if (active)
                {
                    enforce(!found, "Duplicate STS field");
                    found = true;
                }
            }
            else if (active) enforce(depth <= 1, "Expected scalar STS field");
        }
        else if (type == 15 && depth <= 1)
            active = false;
        else if (active && depth == 2 && (type == 3 || type == 4))
            value ~= xmlTextReaderConstValue(reader).fromStringz;
    }
    enforce(status == 0 && found && value.length, "Missing or malformed STS field");
    return value;
}

unittest
{
    import std.exception : assertThrown;
    assert(xmlField("<Request><LoginName>a&amp;b</LoginName></Request>", "Request", "LoginName") == "a&b");
    assertThrown(xmlField("<Request><LoginName>a</LoginName><LoginName>b</LoginName></Request>",
        "Request", "LoginName"));
    assertThrown(xmlField("<Request><Nested><LoginName>a</LoginName></Nested></Request>",
        "Request", "LoginName"));
}
