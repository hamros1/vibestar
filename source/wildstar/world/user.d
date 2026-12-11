module wildstar.world.user;

import wildstar.auth.roles : isGameMaster;
import wildstar.world.gm;
import wildstar.world.bag : BagRequest, BagResult, BagChange;
import core.time : minutes, seconds;
import std.algorithm : canFind;
import std.exception : enforce;
import std.socket : Socket;
import std.stdio : stderr;
import std.uni : toLower;
import wildstar.world.character : Character, InstanceRoute, partyInstanceBit, CharacterLocation, CreationCatalog, CreateResult, CreateStatus;
import wildstar.world.characterstore : CharacterStore;
import wildstar.world.loot;
import wildstar.world.quest;
import wildstar.world.combat : ActionSet;
import wildstar.world.experience;
import wildstar.protocol.experience;
import wildstar.protocol.quest : questJournal, questState, objectiveUpdate;
import wildstar.protocol.loot : bagChanged, inventoryFull;
import wildstar.world.port;
import wildstar.world.party : Party, PartyPeer;
import wildstar.protocol.party;
import wildstar.world.map : MapEvent, WorldUnit;
import wildstar.world.outbox : WorldOutbox;
import wildstar.protocol.characters : characterList, creationResult, selectionUnavailable, slotEntitlement;
import wildstar.protocol.chat : ChatChannel, Whisper, chatAccepted, chatReceived,
    chatWhisper, readWhisper, chatSend, readSay, realmTag, whisperFailed;
import wildstar.protocol.entry : entryComplete, returnToRoster;
import wildstar.protocol.envelope : buildKey, openClientEnvelope, openTagged, worldKey;
import wildstar.protocol.frame : Packet;
import wildstar.protocol.world : PregameAction, PregameRequest, readPregame, readWorldHello, realmList;
import wildstar.realm : LocalRealm;
import wildstar.mysql : DbConfig, MySql;
import wildstar.handoff : redeemTicket;
import wildstar.net.transport : handleControl, readFrame, readHello, sendAll;

/// One User service per realm, shared by its authenticated sessions.
final class RealmUser
{
    private LocalRealm realm;
    private PrepareVisit prepare;
    private string[] privateWorkers;
    private CreationCatalog catalog;
    private DbConfig database;

    private UserSession[string] online;
    private UserSession[ulong] reserved;

    this(LocalRealm realm, PrepareVisit prepare, DbConfig database, string creationTable, string[] privateWorkers)
    {
        this.realm = realm;
        this.prepare = prepare;
        this.privateWorkers = privateWorkers;
        catalog = CreationCatalog.load(creationTable);
        stderr.writefln("Loaded %s character creation templates from %s", catalog.offered.length,
            creationTable.length ? creationTable : "the built-in creation presets");
        this.database = database;
    }

    private bool reserve(ulong id, UserSession session)
    {
        synchronized (this)
        {
            if (id in reserved) return false;
            reserved[id] = session;
            return true;
        }
    }

    private void arrive(UserSession session)
    {
        synchronized (this)
            if (session.outbox.send(entryComplete()))
            {
                online[session.name.toLower] = session;
                if (session.partyPeer.party) session.partyPeer.party.refresh(session.partyPeer);
                session.visiblePlayer(session.characterId, session.visit.id);
            }
    }

    private void whisper(UserSession speaker, Whisper request)
    {
        if (!request.line.text.length) return;
        synchronized (this)
        {
            auto sender = speaker.name.toLower in online;
            if (!sender || *sender !is speaker) return;
            bool localRealm = !request.targetRealm.length || request.targetRealm.toLower == realm.name.toLower;
            auto recipient = request.targetName.toLower in online;
            if (localRealm && !request.accountWhisper && recipient && *recipient !is speaker)
            {
                auto message = chatReceived(ChatChannel.whisper, speaker.characterId, speaker.name,
                    speaker.instanceId == (*recipient).instanceId ? speaker.visit.id : 0, request.line.text);
                if ((*recipient).outbox.send(message))
                {
                    speaker.outbox.send(chatAccepted(request.line.chatId, (*recipient).name, "", speaker.visit.id));
                    return;
                }
            }
            speaker.outbox.send(whisperFailed(request));
        }
    }

    private void handleParty(UserSession session, Packet packet)
    {
        auto request = readPartyRequest(packet);
        synchronized (this)
        {
            if (online.get(session.name.toLower, null) !is session) return;
            auto p = session.partyPeer;
            if (packet.opcode == groupInvite)
            {
                auto target = online.get(request.name.toLower, null);
                Party.invite(p, target ? target.partyPeer : null, request.name,
                    !request.realm.length || request.realm.toLower == realm.name.toLower);
            }
            else if (packet.opcode == groupResponse)
                Party.respond(p, request.group, request.flag);
            else if (p.party && p.party.id == request.group)
                p.party.leave(p, request.flag, LeaveReason.left);
            updateAssociations();
        }
    }

    // A unit ID belongs to one map. Notify only clients that currently see it.
    private void updateAssociations()
    {
        foreach (session; online)
            foreach (id, ref seen; session.visible)
                updateAssociation(session, id, seen);
    }

    private void updateAssociation(UserSession viewer, ulong id, ref SeenPlayer seen)
    {
        auto owner = reserved.get(id, null);
        auto group = owner && owner.partyPeer ? owner.partyPeer.party : null;
        ulong current = group && group.formed ? group.id : 0;
        if (current != seen.group)
        {
            viewer.send(unitParty(seen.unit, current));
            seen.group = current;
        }
    }

    private void unpublish(UserSession session, bool releaseCharacter = false)
    {
        synchronized (this)
        {
            auto holder = session.name.toLower in online;
            if (holder && *holder is session) online.remove(session.name.toLower);
            session.visible = null;
            if (releaseCharacter)
            {
                if (session.partyPeer) Party.disconnected(session.partyPeer);
                reserved.remove(session.characterId);
                updateAssociations();
            }
        }
    }

    void serve(Socket peer, const(ubyte)[] greeting)
    {
        sendAll(peer, greeting);
        auto packet = openClientEnvelope(readHello(peer, 5.seconds), buildKey);
        auto hello = readWorldHello(packet, realm.id);
        auto db = new MySql(database);
        scope (exit) db.close();
        enforce(redeemTicket(db, hello.account, hello.grant), "Invalid world credentials");
        auto key = worldKey(hello.grant.sessionKey);
        auto outbox = new WorldOutbox(peer, key);
        scope (exit) outbox.finish();
        auto session = new UserSession(this, new CharacterStore(db), peer, hello.account, key, outbox);
        session.run();
    }
}

private struct SeenPlayer { uint unit; ulong group; }

/// The realm socket and its key stay with the account across character visits.
private final class UserSession : UserEndpoint
{
    RealmUser user;
    CharacterStore characters;
    private CharacterStore eventStore;
    Socket peer;
    string account;
    ulong key;
    WorldOutbox outbox;
    WorldVisit visit;
    PartyPeer partyPeer;
    SeenPlayer[ulong] visible;
    ulong characterId;
    string name;
    ulong instanceId;
    bool notifyArrival;
    QuestTemplate[] quests;

    this(RealmUser user, CharacterStore store, Socket peer, string account, ulong key, WorldOutbox outbox)
    {
        this.user = user;
        this.characters = store;
        this.peer = peer;
        this.account = account;
        this.key = key;
        this.outbox = outbox;
    }

    void run()
    {
        scope (exit) leaveWorld();
        outbox.send(slotEntitlement());
        while (true)
        {
            auto frame = readFrame(peer, 2.minutes);
            if (handleControl(frame, (reply) { outbox.send(reply, true); }))
                continue;
            auto packet = openClientEnvelope(frame, key);
            if (visit is null)
                pregame(readPregame(packet, user.realm));
            else
                inWorld(packet);
        }
    }

    private void inWorld(Packet packet)
    {
        auto inner = packet;
        if (packet.opcode == 0x038c)
        {
            ubyte tag;
            inner = openTagged(packet.body, tag);
            if (tag == realmTag && inner.opcode == chatSend)
            {
                auto line = readSay(inner.body);
                if (isCommand(line.text))
                {
                    handleCommand(line.chatId, line.text);
                    return;
                }
            }
            if (tag == realmTag && inner.opcode == chatWhisper)
            {
                user.whisper(this, readWhisper(inner.body));
                return;
            }
        }
        if (inner.opcode == groupInvite || inner.opcode == groupResponse || inner.opcode == groupLeave)
        {
            user.handleParty(this, inner);
            return;
        }
        auto event = visit.input(packet);
        if (event == MapEvent.portal)
            transfer();
        else if (event == MapEvent.left)
        {
            leaveWorld();
            outbox.send(returnToRoster());
        }
    }

    private void handleCommand(ushort chatId, string text)
    {
        synchronized (user)
            if (user.online.get(name.toLower, null) !is this) return;
        send(chatAccepted(chatId, name, user.realm.name, visit.id));

        auto db = new MySql(user.database);
        scope (exit) db.close();
        bool gm = isGameMaster(db, account);
        GmRequest request;
        auto error = parseCommand(text, gm, request);
        if (error.length) { notice(error); return; }
        switch (request.action)
        {
            case GmAction.help: notice(commandList(gm)); break;
            case GmAction.identity:
                notice(gm ? "Role: GM (inspect, progression, combat, creatures)." : "Role: player.");
                break;
            case GmAction.level:
                modifyLevel(request, new CharacterStore(db));
                break;
            default: notice(visit.gmCommand(request)); break;
        }
    }

    private void modifyLevel(GmRequest request, CharacterStore store)
    {
        bool lowered;
        synchronized (user)
        {
            auto current = partyPeer.info.character;
            if (current.level == request.level) { notice("Already at that level."); return; }
            store.setLevel(current, request.level);
            lowered = request.level < current.level;
            if (lowered)
            {
                // Exclude the old visit from further kill credit before releasing the lock.
                user.unpublish(this);
            }
            else
            {
                auto total = levelThresholds[request.level-1];
                publishXp(XpAward(characterId, total - current.totalXp, total), XpReason.general, 0);
                if (partyPeer.party) partyPeer.party.refreshMembers();
            }
        }
        if (lowered)
        {
            notice("Level lowered. Select your character from the roster to load its spellbook and action set.");
            leaveWorld();
            send(returnToRoster());
        }
        else notice(visit.gmCommand(request));
    }

    private void pregame(const PregameRequest request)
    {
        final switch (request.action)
        {
            case PregameAction.createCharacter:
                CreateResult result;
                try
                    result = characters.create(account, user.realm.id, request.draft, user.catalog);
                catch (Exception e)
                {
                    stderr.writefln("Character creation failed: %s", e.msg);
                    result = CreateResult(CreateStatus.invalid);
                }
                outbox.send(creationResult(result));
                break;
            case PregameAction.listCharacters:
                auto roster = characters.list(account, user.realm.id);
                if (outbox.send(characterList(user.realm.id, roster, user.catalog.offered)))
                    stderr.writefln("Character roster queued (%s characters)", roster.length);
                break;
            case PregameAction.listRealms:
                outbox.send(realmList(user.realm, characters.list(account, user.realm.id).length));
                break;
            case PregameAction.selectCharacter:
                selectCharacter(request.characterId);
                break;
            case PregameAction.chooseRealm:
            case PregameAction.ignore:
                break;
        }
    }

    private void selectCharacter(ulong id)
    {
        if (id && user.reserve(id, this))
        {
            characterId = id;
            scope (failure) leaveWorld();
            foreach (c; characters.list(account, user.realm.id))
                if (c.id == id && c.option.canSpawn)
                {
                    name = c.choices.name;
                    synchronized (user) partyPeer = new PartyPeer(c, &send);
                    InstanceRoute route;
                    auto slot = reserveDestination(characters.inPrivateInstance(id), route);
                    scope (exit) slot.close();
                    if (slot.enter is null) break;
                    enter(slot, route, c, WorldUnit.maxHealth);
                    notifyArrival = instanceId != 0;
                    if (visit !is null) return;
                    break;
                }
            leaveWorld();
        }
        outbox.send(selectionUnavailable());
    }

    override void visiblePlayer(ulong id, uint unit)
    {
        synchronized (user)
        {
            if (unit)
            {
                visible[id] = SeenPlayer(unit);
                user.updateAssociation(this, id, visible[id]);
            }
            else visible.remove(id);
        }
    }

    override void send(ubyte[] frame) { outbox.send(frame); }
    private void notice(string text)
    {
        send(chatReceived(ChatChannel.system, 0, "", 0, text));
    }

    private Admission reserveDestination(bool practice, out InstanceRoute route)
    {
        if (!practice) return user.prepare(null);

        Party party;
        synchronized (user) party = partyPeer.party && partyPeer.party.formed ? partyPeer.party : null;
        if (party)
        {
            // Reserve outside the realm lock. Concurrent arrivals must use the
            // same worker, even when the first worker in the pool is unavailable.
            synchronized (party)
            {
                route = party.practice;
                auto slot = reserveWorker(party.id, route);
                if (slot.enter !is null && !route.id)
                {
                    route.id = partyInstanceBit | party.id;
                    party.practice = route;
                }
                return slot;
            }
        }
        route = characters.practiceInstance(characterId);
        return reserveWorker(characterId, route);
    }

    private Admission reserveWorker(ulong owner, ref InstanceRoute route)
    {
        auto workers = user.privateWorkers;
        if (route.id)
            return workers.canFind(route.worker) ? user.prepare(route.worker) : Admission.init;

        // A new copy can start on any available private worker. Once assigned,
        // its stored worker remains authoritative even if the configured order changes.
        foreach (offset; 0 .. workers.length)
        {
            auto name = workers[((owner - 1) % workers.length + offset) % workers.length];
            auto slot = user.prepare(name);
            if (slot.enter !is null)
            {
                route.worker = name;
                return slot;
            }
        }
        return Admission.init;
    }

    private void enter(Admission slot, InstanceRoute route, Character character, uint health)
    {
        if (route.worker.length && !route.id)
            route = characters.assignInstance(characterId, route.worker);
        quests = characters.quests(character.option.faction);
        visit = slot.enter(Arrival(character, characters.inventory(characterId), user.realm.name,
            health, user.privateWorkers.length != 0, route.id, quests,
            characters.actionSet(characterId, character.option.classId, character.level)), this);
        if (visit !is null) instanceId = route.id;
    }

    private void transfer()
    {
        InstanceRoute route;
        auto destination = reserveDestination(instanceId == 0, route);
        scope (exit) destination.close();
        if (destination.enter is null)
        {
            notice("The destination instance is offline.");
            return;
        }
        auto health = visit.depart();
        if (!health)
        {
            notice("Use the portal beside the Target Dummy in zone 5966 while alive and out of combat.");
            return;
        }

        // depart acknowledged the location commit and unit removal. Drain callbacks
        // before opening the next visit, keeping the character reservation throughout.
        user.unpublish(this);
        visit.close();
        visit = null;
        foreach (c; characters.list(account, user.realm.id))
            if (c.id == characterId)
            {
                enter(destination, route, c, health);
                enforce(visit !is null, "Destination refused the transfer");
                // Party membership ends on logout. The next login from a party
                // visit starts in public at the last committed location.
                characters.setPrivateInstance(characterId, instanceId != 0 && !(instanceId & partyInstanceBit));
                notifyArrival = true;
                return;
            }
        throw new Exception("Missing character during transfer");
    }

    override void arrived()
    {
        synchronized (user)
        {
            user.arrive(this);
            if (quests.length)
            {
                JournalEntry[] journal;
                foreach (quest; quests) journal ~= persistence.journalEntry(characterId, quest);
                send(questJournal(journal));
            }
        }
        if (notifyArrival)
        {
            if (instanceId & partyInstanceBit) notice("Entered the party practice instance.");
            else notice(instanceId ? "Entered the private test instance." : "Returned to the public instance.");
            notifyArrival = false;
        }
    }

    override void serviceEvents(void delegate() loop)
    {
        // Only this thread handles persistence during a remote visit. The
        // session thread resumes roster operations after the visit is drained.
        auto db = new MySql(user.database);
        scope (exit) db.close();
        eventStore = new CharacterStore(db);
        scope (exit) eventStore = null;
        loop();
    }

    override void workerLost()
    {
        import std.socket : SocketShutdown;
        peer.shutdown(SocketShutdown.BOTH);
    }

    private CharacterStore persistence() { return eventStore is null ? characters : eventStore; }

    override void saveLocation(CharacterLocation location)
    {
        persistence.saveLocation(account, user.realm.id, characterId, location);
        synchronized (user) partyPeer.info.character.location = location;
    }

    override bool saveDeath()
    {
        // Standalone swings can originate on the simulation thread.
        try
        {
            if (eventStore !is null)
            {
                eventStore.markDead(characterId);
                return true;
            }
            auto db = new MySql(user.database);
            scope (exit) db.close();
            new CharacterStore(db).markDead(characterId);
            return true;
        }
        catch (Exception e)
        {
            stderr.writefln("Could not save death for character %s: %s", characterId, e.msg);
            return false;
        }
    }

    override void revive(CharacterLocation location)
    {
        // In standalone mode a GM can revive another session from its own thread.
        if (eventStore !is null) eventStore.revive(account, user.realm.id, characterId, location);
        else
        {
            auto db = new MySql(user.database);
            scope (exit) db.close();
            new CharacterStore(db).revive(account, user.realm.id, characterId, location);
        }
        synchronized (user) partyPeer.info.character.location = location;
    }

    override BagResult editBag(BagRequest request)
    {
        synchronized (user)
        {
            if (user.online.get(name.toLower, null) !is this)
                return BagResult(BagChange.unchanged);
        }
        return persistence.editBag(characterId, request);
    }

    override void saveActionSet(ActionSet set) { persistence.saveActionSet(characterId, set); }

    override LevelChange[] requestQuest(QuestCommand command)
    {
        synchronized (user)
        {
            if (user.online.get(name.toLower, null) !is this) return null;
            foreach (quest; quests)
            {
                if (quest.id != command.id) continue;
                final switch (command.action)
                {
                    case QuestAction.accept:
                        if (persistence.acceptQuest(characterId, quest.id))
                            send(questState(quest.id, QuestState.accepted));
                        return null;
                    case QuestAction.abandon:
                        if (persistence.abandonQuest(characterId, quest.id))
                            send(questState(quest.id, QuestState.mentioned));
                        return null;
                    case QuestAction.track:
                        persistence.trackQuest(characterId, quest.id, command.tracked);
                        return null;
                    case QuestAction.turnIn:
                        XpAward award;
                        auto pickup = persistence.turnInQuest(characterId, quest, award);
                        if (pickup.result == PickupResult.full) send(inventoryFull());
                        else if (pickup.result != PickupResult.alreadySaved)
                        {
                            send(bagChanged(pickup));
                            send(questState(quest.id, QuestState.completed));
                            if (award.amount)
                            {
                                auto levels = publishXp(award, XpReason.quest, 0);
                                if (levels.length && partyPeer.party) partyPeer.party.refreshMembers();
                                return levels;
                            }
                        }
                        return null;
                }
            }
        }
        return null;
    }

    override ulong[] partyCharacters()
    {
        synchronized (user)
        {
            auto group = partyPeer.party;
            return group && group.formed ? group.characterIds() : null;
        }
    }

    override LevelChange[] reportKill(CreatureKill kill)
    {
        synchronized (user)
        {
            if (user.online.get(name.toLower, null) !is this) return null;
            CreditTarget[] eligible;
            ulong[] xpOwners;
            auto party = partyPeer.party;
            foreach (id; kill.nearby)
            {
                auto peer = user.reserved.get(id, null);
                if (!peer || peer.instanceId != instanceId || user.online.get(peer.name.toLower, null) !is peer)
                    continue;
                if (peer !is this && (!party || !party.formed || party !is peer.partyPeer.party)) continue;
                if (kill.xp) xpOwners ~= id;
                foreach (quest; peer.quests)
                    if (quest.credits(kill.creature)) eligible ~= CreditTarget(id, quest);
            }
            XpAward[] awards;
            auto credits = persistence.creditKill(kill, eligible, xpOwners, awards);
            LevelChange[] levels;
            foreach (award; awards)
                levels ~= user.reserved[award.character].publishXp(award, XpReason.kill, kill.unitId);
            if (levels.length && party) party.refreshMembers();
            foreach (change; credits)
            {
                auto peer = user.reserved[change.character];
                peer.send(objectiveUpdate(change.quest, change.progress));
                if (change.achieved) peer.send(questState(change.quest, QuestState.achieved));
            }
            return levels;
        }
    }

    // User publishes private XP and party data. World applies level changes to visible units.
    private LevelChange[] publishXp(XpAward award, XpReason reason, uint target)
    {
        auto oldLevel = partyPeer.info.character.level;
        partyPeer.info.character.totalXp = award.total;
        send(experienceGained(award.amount, reason, target));
        auto level = partyPeer.info.character.level;
        if (oldLevel == level) return null;
        return [LevelChange(characterId, level, visible[characterId].unit)];
    }

    override Pickup collect(GroundLoot drop)
    {
        enforce(drop.characterId == characterId, "Loot belongs to a different character");
        return persistence.collectLoot(drop);
    }

    private void leaveWorld()
    {
        if (!characterId) return;
        scope (exit)
        {
            user.unpublish(this, true);
            instanceId = 0;
            notifyArrival = false;
            visit = null;
            partyPeer = null;
            characterId = 0;
            name = null;
        }
        if (visit !is null) visit.close();
    }
}
