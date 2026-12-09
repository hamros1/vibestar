module wildstar.world.character;

import std.algorithm : canFind, sort;
import std.ascii : isAlpha;
import std.bitmanip : littleEndianToNative;
import std.exception : enforce;
import std.file : read;
import std.utf : toUTF16;

/// Personal instance IDs come from MySQL. Live party instances use a separate range.
enum partyInstanceBit = 1UL << 63;

struct InstanceRoute
{
    ulong id;
    string worker;
}

enum characterSlots = 2;

struct CreationOption
{
    uint id, race, sex, classId, faction;

    // The client accepts player races through 17 and a 14-bit faction in UnitCreate.
    bool canSpawn() const @safe { return race > 0 && race <= 17 && faction < (1 << 14); }
}

struct NewCharacter
{
    uint creationId;
    string name;
    uint path;
    uint[] lookIds, lookValues, boneBits;
}

struct CharacterLocation
{
    ushort world;
    float[3] position;
    float yaw;
    ushort zone;
}

enum noviceStart = CharacterLocation(3460, [29.1286f, -853.8716f, -560.188f], -2.751458f);

struct Character
{
    ulong id;
    NewCharacter choices;
    CreationOption option;
    CharacterLocation location = noviceStart;
    bool dead;
    uint totalXp;
    uint level() const pure @safe
    {
        import wildstar.world.experience : levelForXp;
        return levelForXp(totalXp);
    }
}

enum CreateStatus : ubyte { invalid = 1, created = 3, nameTaken = 6, full = 9, invalidName = 10 }

struct CreateResult
{
    CreateStatus status;
    ulong characterId;
}

bool validName(string name) @safe
{
    auto length = name.toUTF16.length;
    if (length < 5 || length > 30 || name[0] == ' ' || name[$-1] == ' ')
        return false;
    size_t spaces;
    foreach (dchar c; name)
    {
        if (c == ' ')
            ++spaces;
        else if (!isAlpha(c) && !"ÀÁÂÄÆÇÈÉÊËÌÍÎÏÑÒÓÔÖÙÚÛÜÝßàáâäæçèéêëìíîïñòóôöùúûüýÿŒœŸ".canFind(c))
            return false;
    }
    return spaces == 1;
}

/// A build-16042 CharacterCreation record is 28 little-endian 32-bit fields.
/// Resolve the template at creation time so later catalog changes do not alter a roster.
struct CreationCatalog
{
    private CreationOption[uint] options;
    uint[] offered;

    static CreationCatalog load(string tablePath)
    {
        CreationCatalog catalog;
        if (!tablePath.length)
        {
            catalog.add(CreationOption(1, 1, 0, 1, 166)); // original headless client preset
            // Free human male templates from build 16042, one per class and faction.
            foreach (i, classId; [1u, 2, 3, 4, 5, 7])
            {
                immutable uint[6] exile = [467, 468, 469, 470, 471, 472];
                immutable uint[6] dominion = [487, 479, 485, 484, 480, 486];
                catalog.add(CreationOption(exile[i], 1, 0, classId, 167));
                catalog.add(CreationOption(dominion[i], 1, 0, classId, 166));
            }
        }
        else
            catalog.readTable(cast(ubyte[])read(tablePath));
        enforce(catalog.options.length && catalog.options.length <= 4096,
            "Expected 1 to 4096 free level-one creation options");
        catalog.offered = catalog.options.keys.sort.release;
        return catalog;
    }

    const(CreationOption)* find(uint id) const @safe { return id in options; }

    private void add(CreationOption option)
    {
        enforce(option.id && option.sex <= 1 && option.canSpawn &&
            option.classId > 0 && option.classId < 32 && option.id !in options,
            "Invalid or duplicate character creation option");
        options[option.id] = option;
    }

    private void readTable(const(ubyte)[] data)
    {
        enum header = 96;
        enum rowBytes = 28 * uint.sizeof;
        enforce(data.length >= header && littleEndianToNative!uint(data[0 .. 4]) == 0x4454424c &&
            littleEndianToNative!ulong(data[24 .. 32]) == rowBytes &&
            littleEndianToNative!ulong(data[32 .. 40]) == 28, "Invalid CharacterCreation.tbl layout");
        auto offset = littleEndianToNative!ulong(data[64 .. 72]);
        auto rows = littleEndianToNative!ulong(data[48 .. 56]);
        enforce(offset <= data.length - header, "Invalid character table offset");
        data = data[header + cast(size_t)offset .. $];
        enforce(rows <= data.length / rowBytes, "Truncated character table");
        foreach (i; 0 .. rows)
        {
            auto row = data[0 .. rowBytes];
            data = data[rowBytes .. $];
            uint field(uint n) { return littleEndianToNative!uint(row[n * 4 .. $][0 .. 4]); }
            if (!field(22) || field(5) || field(23) == 5 || field(23) == 99 ||
                field(24) || field(26) || field(27))
                continue;
            add(CreationOption(field(0), field(2), field(3), field(1), field(4)));
        }
    }
}

unittest
{
    import std.exception : assertThrown;
    assert(validName("Pilot Söder") && !validName("") && !validName(" No Pilot"));
    CreationCatalog catalog;
    assertThrown(catalog.readTable(new ubyte[95]));
}
