module wildstar.world.user;

import core.time : minutes, seconds;
import std.exception : enforce;
import std.socket : Socket;
import std.stdio : stderr;
import std.uni : toLower;
import wildstar.world.character : CharacterLocation, CreationCatalog, CreateResult, CreateStatus;
import wildstar.world.characterstore : CharacterStore;
import wildstar.world.map : LocalMap, MapEvent, WorldUnit, MovementBatch, PeerAction, ChatLine;
import wildstar.world.outbox : WorldOutbox;
import wildstar.protocol.movement : unitMovement;
import wildstar.protocol.characters : characterList, creationResult, selectionUnavailable, slotEntitlement;
import wildstar.protocol.chat : ChatChannel, Whisper, chatAccepted, chatReceived, chatSend,
    chatWhisper, readSay, readWhisper, realmTag, whisperFailed;
import wildstar.protocol.entry : arrivalPackets, entryComplete, playerUnitCreate, unitPathType, unitDestroyed, logoutCountdown, readMapRequest, returnToRoster;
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
    private LocalMap world;
    private CreationCatalog catalog;
    private DbConfig database;

    private struct OnlineCharacter
    {
        WorldUnit unit;
        WorldOutbox outbox;
    }
    private OnlineCharacter[string] online;

    this(LocalRealm realm, LocalMap world, DbConfig database, string creationTable)
    {
        this.realm = realm;
        this.world = world;
        catalog = CreationCatalog.load(creationTable);
        stderr.writefln("Loaded %s character creation templates from %s", catalog.offered.length,
            creationTable.length ? creationTable : "the development preset");
        this.database = database;
    }

    // Serialize the character snapshot and reservation against the previous
    // session releasing the unit. All its location commits precede that release.
    private WorldUnit enter(CharacterStore characters, string account, ulong id)
    {
        synchronized (this)
        {
            foreach (character; characters.list(account, realm.id))
                if (character.id == id && character.option.canSpawn)
                    return world.enter(character);
            return null;
        }
    }

    private void arrive(WorldUnit unit, WorldOutbox outbox)
    {
        synchronized (this)
        {
            if (outbox.send(entryComplete()))
                online[unit.character.choices.name.toLower] = OnlineCharacter(unit, outbox);
        }
    }

    private void whisper(WorldUnit speaker, Whisper request)
    {
        if (!request.line.text.length)
            return;
        synchronized (this)
        {
            auto sender = speaker.character.choices.name.toLower in online;
            if (!sender || sender.unit !is speaker)
                return;
            bool localRealm = !request.targetRealm.length || request.targetRealm.toLower == realm.name.toLower;
            auto recipient = request.targetName.toLower in online;
            if (localRealm && !request.accountWhisper && recipient && recipient.unit !is speaker)
            {
                auto message = chatReceived(ChatChannel.whisper, speaker, request.line.text);
                if (recipient.outbox.send(message))
                {
                    // The client labels its outgoing whisper with the recipient's name.
                    sender.outbox.send(chatAccepted(request.line.chatId, recipient.unit.character.choices.name,
                        "", speaker.id));
                    return;
                }
            }
            sender.outbox.send(whisperFailed(request));
        }
    }

    private void leave(WorldUnit unit)
    {
        synchronized (this)
        {
            online.remove(unit.character.choices.name.toLower);
            world.leave(unit);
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
private struct UserSession
{
    RealmUser user;
    CharacterStore characters;
    Socket peer;
    string account;
    ulong key;
    WorldOutbox outbox;
    WorldUnit unit;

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
            if (unit is null)
                pregame(readPregame(packet, user.realm));
            else
                inWorld(packet);
        }
    }

    private void observe(PeerAction action, WorldUnit other, MovementBatch movement, bool reset)
    {
        final switch (action)
        {
            case PeerAction.appeared:
                outbox.send(playerUnitCreate(other, user.realm.id));
                outbox.send(unitPathType(other));
                break;
            case PeerAction.moved:
                foreach (frame; unitMovement(other.id, movement, reset))
                    outbox.send(frame);
                break;
            case PeerAction.disappeared:
                outbox.send(unitDestroyed(other.id));
                break;
        }
    }

    private void inWorld(Packet packet)
    {
        if (packet.opcode != 0x038c)
            return;
        ubyte tag;
        auto inner = openTagged(packet.body, tag);
        if (tag == 3)
            onWorldEvent(unit.update(readMapRequest(inner), &saveLocation));
        else if (tag == realmTag && inner.opcode == chatWhisper)
            user.whisper(unit, readWhisper(inner.body));
        else if (tag == realmTag && inner.opcode == chatSend)
        {
            auto line = readSay(inner.body);
            if (line.text.length)
                user.world.say(unit, line);
        }
    }

    private void hear(WorldUnit speaker, ChatLine line)
    {
        if (speaker is unit)
            outbox.send(chatAccepted(line.chatId, speaker.character.choices.name, user.realm.name, speaker.id));
        else
            outbox.send(chatReceived(ChatChannel.say, speaker, line.text));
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
        unit = user.enter(characters, account, id);
        if (unit is null)
        {
            outbox.send(selectionUnavailable());
            return;
        }
        foreach (reply; arrivalPackets(unit, user.realm.id))
            outbox.send(reply);
    }

    private void saveLocation(CharacterLocation location)
    {
        characters.saveLocation(account, user.realm.id, unit.character.id, location);
    }

    private void onWorldEvent(MapEvent event)
    {
        final switch (event)
        {
            case MapEvent.entered:
                user.arrive(unit, outbox);
                user.world.show(unit, &observe, &hear);
                break;
            case MapEvent.logoutStarted:
                outbox.send(logoutCountdown());
                break;
            case MapEvent.left:
                leaveWorld();
                outbox.send(returnToRoster());
                break;
            case MapEvent.none:
                break;
        }
    }

    private void leaveWorld()
    {
        if (unit !is null)
        {
            user.leave(unit);
            unit = null;
        }
    }
}
