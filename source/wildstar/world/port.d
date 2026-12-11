module wildstar.world.port;

import wildstar.world.bag : BagRequest, BagResult;
import wildstar.protocol.frame : Packet;
import wildstar.world.character : Character, CharacterLocation;
import wildstar.world.quest;
import wildstar.world.combat : ActionSet;
import wildstar.world.experience;
import wildstar.world.gm : GmRequest;
import wildstar.world.loot : BagItem, GroundLoot, Pickup;
import wildstar.world.map : MapEvent, WorldUnit;

/// Immutable character data supplied by User when it reserves a visit.
struct Arrival
{
    Character character;
    BagItem[] bag;
    string realmName;
    uint health = WorldUnit.maxHealth;
    bool portalEnabled;
    ulong instanceId; // zero is the public world
    QuestTemplate[] quests;
    ActionSet actionSet;
}

interface VisitHost
{
    void send(ubyte[] frame);
    void arrived();
    void visiblePlayer(ulong characterId, uint unitId); // zero on departure
    void saveLocation(CharacterLocation location);
    bool saveDeath();
    BagResult editBag(BagRequest request);
    void saveActionSet(ActionSet set);
    ulong[] partyCharacters();
    void revive(CharacterLocation location);
    LevelChange[] requestQuest(QuestCommand command);
    LevelChange[] reportKill(CreatureKill kill);
    Pickup collect(GroundLoot drop);
}

interface WorldVisit
{
    uint id();
    MapEvent input(Packet packet);
    string gmCommand(GmRequest request);
    uint depart(); // A positive health value acknowledges release by the source.
    void close();
}

/// User provides a thread-owned persistence connection while serving remote events.
interface UserEndpoint : VisitHost
{
    void serviceEvents(void delegate() loop);
    void workerLost();
}

/// A reserved worker slot. Opening it transfers ownership to a WorldVisit.
struct Admission
{
    WorldVisit delegate(Arrival, UserEndpoint) enter;
    void delegate() cancel;
    void close() { if (cancel !is null) cancel(); }
}

alias PrepareVisit = Admission delegate(string privateWorker);
