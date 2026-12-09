module wildstar.world.port;

import wildstar.protocol.frame : Packet;
import wildstar.world.character : Character, CharacterLocation;
import wildstar.world.loot : BagItem, GroundLoot, Pickup;
import wildstar.world.map : MapEvent;

/// Immutable character data supplied by User when it reserves a visit.
struct Arrival
{
    Character character;
    BagItem[] bag;
    string realmName;
}

interface VisitHost
{
    void send(ubyte[] frame);
    void arrived();
    void saveLocation(CharacterLocation location);
    bool saveDeath();
    void revive(CharacterLocation location);
    Pickup collect(GroundLoot drop);
}

interface WorldVisit
{
    uint id();
    MapEvent input(Packet packet);
    void close();
}

/// User provides a thread-owned persistence connection while serving remote events.
interface UserEndpoint : VisitHost
{
    void serviceEvents(void delegate() loop);
    void workerLost();
}

alias OpenVisit = WorldVisit delegate(Arrival, UserEndpoint);
