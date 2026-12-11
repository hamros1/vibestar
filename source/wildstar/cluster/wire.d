module wildstar.cluster.wire;

import std.bitmanip : littleEndianToNative, nativeToLittleEndian;
import std.exception : enforce;
import std.traits : isIntegral, isFloatingPoint, isDynamicArray, isStaticArray;
import wildstar.world.port : Arrival;

/// Version 11 visit messages. Numbers are little endian; arrays have a uint length.
/// Structures are encoded field by field, without compiler padding or pointers.
enum Message : ushort { open = 1, input, leave, reply, frame, arrived, location, death, revive, loot, end, reserve, depart, visiblePlayer, quest, kill, actionSet, partyCharacters, bag, gmCommand, flush }
enum protocolVersion = 11u;

struct VisiblePlayer { ulong characterId; uint unitId; }

struct VisitHello
{
    uint versionNumber;
    string eventChannel;
    Arrival arrival;
}

ubyte[] pack(T)(T value)
{
    ubyte[] bytes;
    append(bytes, value);
    return bytes;
}

private void append(T)(ref ubyte[] bytes, T value)
{
    static if (is(T == enum)) append(bytes, cast(int)value);
    else static if (is(T == bool)) bytes ~= cast(ubyte)value;
    else static if (isIntegral!T || isFloatingPoint!T) bytes ~= nativeToLittleEndian(value);
    else static if (is(T == string))
    {
        append(bytes, cast(uint)value.length);
        bytes ~= cast(const(ubyte)[])value;
    }
    else static if (isDynamicArray!T || isStaticArray!T)
    {
        static if (isDynamicArray!T) append(bytes, cast(uint)value.length);
        foreach (element; value) append(bytes, element);
    }
    else static if (is(T == struct))
        foreach (field; value.tupleof) append(bytes, field);
    else static assert(false, T.stringof);
}

T unpack(T)(const(ubyte)[] bytes)
{
    auto value = take!T(bytes);
    enforce(!bytes.length, "Trailing worker message data");
    return value;
}

unittest
{
    import std.exception : assertThrown;
    VisitHello hello;
    hello.versionNumber = protocolVersion;
    hello.eventChannel = "callback";
    hello.arrival.character.choices.name = "Cluster Pilöt";
    auto encoded = pack(hello);
    assert(unpack!VisitHello(encoded) == hello);
    assertThrown(unpack!VisitHello(encoded[0 .. $ - 1]));
    assertThrown(unpack!VisitHello(encoded ~ ubyte(0)));
}

private T take(T)(ref const(ubyte)[] bytes)
{
    T value;
    static if (is(T == enum)) value = cast(T)take!int(bytes);
    else static if (is(T == bool)) value = take!ubyte(bytes) != 0;
    else static if (isIntegral!T || isFloatingPoint!T)
    {
        enforce(bytes.length >= T.sizeof, "Truncated worker field");
        value = littleEndianToNative!T(bytes[0 .. T.sizeof]);
        bytes = bytes[T.sizeof .. $];
    }
    else static if (is(T == string))
    {
        auto n = take!uint(bytes);
        enforce(bytes.length >= n, "Truncated worker string");
        value = (cast(const(char)[])bytes[0 .. n]).idup;
        bytes = bytes[n .. $];
    }
    else static if (isDynamicArray!T || isStaticArray!T)
    {
        static if (isDynamicArray!T)
        {
            auto n = take!uint(bytes);
            enforce(n <= bytes.length && n <= 4096, "Invalid worker array size");
            value.length = n;
        }
        foreach (ref element; value) element = take!(typeof(element))(bytes);
    }
    else static if (is(T == struct))
        foreach (ref field; value.tupleof) field = take!(typeof(field))(bytes);
    else static assert(false, T.stringof);
    return value;
}
