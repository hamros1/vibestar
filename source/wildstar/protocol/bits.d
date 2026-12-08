module wildstar.protocol.bits;

import std.utf : toUTF16;
import std.exception : enforce;

@safe:

/// WildStar fields can begin at any bit position. The low bit goes first.
struct BitWriter
{
    ubyte[] bytes;
    private uint bit;

    void put(uint width)(ulong value) if (width > 0 && width <= 64)
    {
        static if (width < 64)
            assert(value < (1UL << width));
        foreach (i; 0 .. width)
        {
            if (bit == 0)
                bytes ~= 0;
            bytes[$ - 1] |= cast(ubyte)(((value >> i) & 1) << bit);
            bit = (bit + 1) % 8;
        }
    }

    void putFloat(float value)
    {
        import std.bitmanip : littleEndianToNative, nativeToLittleEndian;
        put!32(littleEndianToNative!uint(nativeToLittleEndian(value)));
    }

    void vector(const float[3] value)
    {
        foreach (component; value)
            putFloat(component);
    }

    void wideString(string value)
    {
        auto units = toUTF16(value);
        enforce(units.length <= 0x7fff, "Realm string exceeds the wire limit");
        if (units.length < 128)
            put!8(units.length << 1);
        else
            put!16((units.length << 1) | 1);
        foreach (unit; units)
            put!16(unit);
    }
}

struct BitReader
{
    const(ubyte)[] bytes;
    size_t position;

    size_t remaining() const { return bytes.length * 8 - position; }

    uint get(uint width)() if (width > 0 && width <= 32)
    {
        enforce(remaining >= width, "Truncated bit field");
        uint value;
        foreach (i; 0 .. width)
        {
            value |= uint((bytes[position / 8] >> (position % 8)) & 1) << i;
            ++position;
        }
        return value;
    }

    void skip(size_t width)
    {
        enforce(width <= remaining, "Truncated bit field");
        position += width;
    }

    float getFloat()
    {
        import std.bitmanip : littleEndianToNative, nativeToLittleEndian;
        return littleEndianToNative!float(nativeToLittleEndian(get!32()));
    }

    string wideString()
    {
        import std.utf : toUTF8;
        auto units = get!1() ? get!15() : get!7();
        enforce(units <= remaining / 16, "Truncated UTF-16 string");
        auto chars = new wchar[units];
        foreach (ref c; chars)
            c = cast(wchar)get!16();
        return chars.toUTF8;
    }
}
