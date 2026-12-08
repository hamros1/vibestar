module wildstar.realm;

struct LocalRealm
{
    enum ushort id = 1;
    enum uint address = 0x7f000001;
    string name = "Local";
    ushort port = 24000;

    void validateName() const
    {
        import std.algorithm : any;
        import std.exception : enforce;
        import std.utf : toUTF16;
        enforce(name.length && name.toUTF16.length <= 127 &&
            !name.any!(c => c < 32 || c == 127), "Invalid realm name (1 to 127 UTF-16 units)");
    }
}

struct WorldGrant
{
    uint accountId;
    ushort realmId;
    ubyte[16] sessionKey;
}
