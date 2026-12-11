module wildstar.world.gm;

import std.ascii : isAlpha, isDigit;
import std.string : toLower;
import std.algorithm : all, startsWith;
import std.array : split, join;
import std.conv : to, ConvException;
import wildstar.world.experience : levelThresholds;

enum GmAction { unknown, help, identity, gps, npcInfo, level, kill, revive, npcSpawn, npcMove, npcWander }
enum Capability { everyone, inspect, progression, combat, creatures }

private struct Command
{
    string name, usage;
    GmAction action;
    Capability permission;
}

private immutable Command[] catalog = [
    Command("help", ".help", GmAction.help, Capability.everyone),
    Command("access whoami", ".access whoami", GmAction.identity, Capability.everyone),
    Command("gps", ".gps", GmAction.gps, Capability.inspect),
    Command("npc info", ".npc info", GmAction.npcInfo, Capability.inspect),
    Command("npc spawn", ".npc spawn <template-id>", GmAction.npcSpawn, Capability.creatures),
    Command("npc move", ".npc move", GmAction.npcMove, Capability.creatures),
    Command("npc wander", ".npc wander <radius>", GmAction.npcWander, Capability.creatures),
    Command("modify level", ".modify level <1-50>", GmAction.level, Capability.progression),
    Command("kill", ".kill [self]", GmAction.kill, Capability.combat),
    Command("revive", ".revive [self]", GmAction.revive, Capability.combat),
];

struct GmRequest
{
    GmAction action;
    uint level;
    bool self;
    uint templateId;
    double radius;
}

bool isCommand(string text) pure
{
    return text.length >= 2 && text[0] == '.' && isAlpha(text[1]);
}

string commandList(bool gm)
{
    string[] commands;
    foreach (ref cmd; catalog)
        if (gm || cmd.permission == Capability.everyone) commands ~= cmd.usage;
    return commands.join(", ");
}

// User authorizes the authenticated account before creating a typed World request.
string parseCommand(string text, bool gm, out GmRequest request)
{
    auto words = text[1 .. $].toLower.split;
    if (words.length && words[0] == "where") words[0] = "gps";
    foreach (ref cmd; catalog)
    {
        auto path = cmd.name.split;
        if (!words.startsWith(path)) continue;
        if (!gm && cmd.permission != Capability.everyone) return "GM permission required.";
        auto args = words[path.length .. $];
        if (cmd.action == GmAction.npcSpawn)
        {
            if (args.length != 1 || !args[0].all!isDigit) return "Usage: " ~ cmd.usage;
            try { request.templateId = args[0].to!uint; }
            catch (ConvException) { return "Usage: " ~ cmd.usage; }
            if (!request.templateId) return "Usage: " ~ cmd.usage;
        }
        else if (cmd.action == GmAction.npcWander)
        {
            // Match the database's DECIMAL(6,2). Zero removes the wander setting.
            if (args.length != 1) return "Usage: " ~ cmd.usage;
            auto parts = args[0].split(".");
            if (!parts[0].length || parts[0].length > 4 || !parts[0].all!isDigit ||
                parts.length > 2 || (parts.length == 2 &&
                (!parts[1].length || parts[1].length > 2 || !parts[1].all!isDigit)))
                return "Radius must be 0 to 9999.99 with at most two decimal places.";
            request.radius = args[0].to!double;
        }
        else if (cmd.action == GmAction.level && args.length == 1 && args[0].length <= 2 && args[0].all!isDigit)
        {
            request.level = args[0].to!uint;
            if (!request.level || request.level > levelThresholds.length) return "Usage: " ~ cmd.usage;
        }
        else if ((cmd.action == GmAction.kill || cmd.action == GmAction.revive) && args == ["self"])
            request.self = true;
        else if (args.length || cmd.action == GmAction.level) return "Usage: " ~ cmd.usage;
        request.action = cmd.action;
        return null;
    }
    return "Unknown command. Use .help.";
}
