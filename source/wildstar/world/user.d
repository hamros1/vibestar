module wildstar.world.user;

import core.time : minutes, seconds;
import std.exception : enforce;
import std.socket : Socket;
import std.stdio : stderr;
import std.uni : toLower;
import wildstar.world.character : CharacterLocation, CreationCatalog, CreateResult, CreateStatus;
import wildstar.world.characterstore : CharacterStore;
import wildstar.world.loot;
import wildstar.world.port;
import wildstar.world.map : MapEvent;
import wildstar.world.outbox : WorldOutbox;
import wildstar.protocol.characters : characterList, creationResult, selectionUnavailable, slotEntitlement;
import wildstar.protocol.chat : ChatChannel, Whisper, chatAccepted, chatReceived,
    chatWhisper, readWhisper, realmTag, whisperFailed;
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
    private OpenVisit openVisit;
    private CreationCatalog catalog;
    private DbConfig database;

    private UserSession[string] online;
    private bool[ulong] reserved;

    this(LocalRealm realm, OpenVisit openVisit, DbConfig database, string creationTable)
    {
        this.realm = realm;
        this.openVisit = openVisit;
        catalog = CreationCatalog.load(creationTable);
        stderr.writefln("Loaded %s character creation templates from %s", catalog.offered.length,
            creationTable.length ? creationTable : "the development preset");
        this.database = database;
    }

    private bool reserve(ulong id)
    {
        synchronized (this)
        {
            if (id in reserved) return false;
            reserved[id] = true;
            return true;
        }
    }

    private void arrive(UserSession session)
    {
        synchronized (this)
            if (session.outbox.send(entryComplete()))
                online[session.name.toLower] = session;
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
                    speaker.visit.id, request.line.text);
                if ((*recipient).outbox.send(message))
                {
                    speaker.outbox.send(chatAccepted(request.line.chatId, (*recipient).name, "", speaker.visit.id));
                    return;
                }
            }
            speaker.outbox.send(whisperFailed(request));
        }
    }

    private void release(UserSession session)
    {
        synchronized (this)
        {
            auto holder = session.name.toLower in online;
            if (holder && *holder is session) online.remove(session.name.toLower);
            reserved.remove(session.characterId);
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
    ulong characterId;
    string name;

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
        if (packet.opcode == 0x038c)
        {
            ubyte tag;
            auto inner = openTagged(packet.body, tag);
            if (tag == realmTag && inner.opcode == chatWhisper)
            {
                user.whisper(this, readWhisper(inner.body));
                return;
            }
        }
        if (visit.input(packet) == MapEvent.left)
        {
            leaveWorld();
            outbox.send(returnToRoster());
        }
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
        if (id && user.reserve(id))
        {
            characterId = id;
            scope (failure) leaveWorld();
            foreach (c; characters.list(account, user.realm.id))
                if (c.id == id && c.option.canSpawn)
                {
                    name = c.choices.name;
                    visit = user.openVisit(Arrival(c, characters.inventory(id), user.realm.name), this);
                    if (visit !is null) return;
                    break;
                }
            leaveWorld();
        }
        outbox.send(selectionUnavailable());
    }

    override void send(ubyte[] frame) { outbox.send(frame); }
    override void arrived() { user.arrive(this); }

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
        persistence.revive(account, user.realm.id, characterId, location);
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
            user.release(this);
            visit = null;
            characterId = 0;
            name = null;
        }
        if (visit !is null) visit.close();
    }
}
