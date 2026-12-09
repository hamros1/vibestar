module wildstar.world.user;

import core.time : minutes, seconds;
import std.exception : enforce;
import std.socket : Socket;
import std.stdio : stderr;
import std.uni : toLower;
import wildstar.world.character : CharacterLocation, CreationCatalog, CreateResult, CreateStatus;
import wildstar.world.characterstore : CharacterStore;
import wildstar.world.creature : CreatureSpawn;
import wildstar.world.combat : CastResult, CombatHit, stalkerClass;
import wildstar.protocol.combat;
import wildstar.world.map : LocalMap, MapEvent, WorldUnit, MovementBatch, PeerAction, ChatLine;
import wildstar.world.outbox : WorldOutbox;
import wildstar.protocol.movement : creatureMovement, unitMovement, playerPose;
import wildstar.protocol.characters : characterList, creationResult, selectionUnavailable, slotEntitlement;
import wildstar.protocol.chat : ChatChannel, Whisper, chatAccepted, chatReceived, chatSend,
    chatWhisper, readSay, readWhisper, realmTag, whisperFailed;
import wildstar.protocol.entry : movementGrant, endMovementControl, arrivalPackets, creatureUnitCreate, entryComplete, playerUnitCreate, unitPathType, unitDestroyed, logoutCountdown, readMapRequest, returnToRoster;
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

    // Lethal swings run on the simulation thread, outside the session's DB connection.
    static bool saveDeath(DbConfig database, ulong id)
    {
        try
        {
            auto db = new MySql(database);
            scope (exit) db.close();
            new CharacterStore(db).markDead(id);
            return true;
        }
        catch (Exception e)
        {
            stderr.writefln("Could not save death for character %s: %s", id, e.msg);
            return false;
        }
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
    debug (CombatTrace) private bool[ushort] seenOpcodes;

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
                if (!other.health) outbox.send(unitDeathState(other.id));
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

    private void observeLife(WorldUnit player)
    {
        if (!player.health)
        {
            outbox.send(unitDeathState(player.id));
            if (player is unit)
            {
                outbox.send(resurrectDialog(player.id, true));
                outbox.send(endMovementControl());
            }
            outbox.send(playerPose(player));
            return;
        }

        // The client accepts server movement until we grant movement control again.
        outbox.send(playerPose(player));
        observeHealth(player.id, player.health);
        outbox.send(unitDeathState(player.id, player.health));
        if (player is unit)
        {
            outbox.send(resurrectDialog(player.id, false));
            outbox.send(movementGrant(player));
        }
    }

    private void inWorld(Packet packet)
    {
        // Selection and casts can arrive directly or inside the tagged frame.
        ubyte tag;
        bool tagged = packet.opcode == 0x038c;
        auto inner = tagged ? openTagged(packet.body, tag) : packet;
        debug (CombatTrace)
        {
            if (inner.opcode !in seenOpcodes)
            {
                seenOpcodes[inner.opcode] = true;
                stderr.writefln("World input unit=%s opcode=%04x tag=%s length=%s",
                    unit.id, inner.opcode, tag, inner.body.length);
            }
        }
        if (inner.opcode == targetSelect)
        {
            auto target = readTarget(inner);
            debug (CombatTrace) stderr.writefln("Select unit=%s target=%s", unit.id, target);
            user.world.selectTarget(unit, target);
        }
        else if (inner.opcode == castAtUnit || inner.opcode == castButton)
            handleCast(inner);
        else if (inner.opcode == 0x015a)
        {
            if (requestsHolocrypt(inner, unit.id))
                unit.revive((where) => characters.revive(account, user.realm.id, unit.character.id, where));
        }
        else if (!tagged)
            return;
        else if (tag == 3)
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

    private void handleCast(Packet packet)
    {
        auto request = readCast(packet);
        if (request.released) return;
        auto result = user.world.castShred(unit, request);
        debug (CombatTrace) stderr.writefln("Cast unit=%s opcode=%04x slot=%s target=%s result=%s",
            unit.id, packet.opcode, request.slot, request.target, result);
        if (result != CastResult.ok)
            outbox.send(castFailed(request.clientId, result));
    }

    private void observeHit(const ref CombatHit hit, bool showCast)
    {
        if (showCast)
        {
            if (unit.id == hit.caster && hit.request.hasClientId)
                outbox.send(castConfirmed(hit));
            foreach (frame; shredHit(hit)) outbox.send(frame);
        }
        else observeHealth(hit.target, hit.health);
        if (!hit.health) outbox.send(unitDeathState(hit.target));
        if (unit.id == hit.caster) outbox.send(shredCooldown());
    }

    private void observeHealth(uint id, uint health)
    {
        outbox.send(id == unit.id ? playerHealthChanged(id, health) : healthChanged(id, health));
    }

    private void observeCreature(const ref CreatureSpawn creature, PeerAction action)
    {
        final switch (action)
        {
            case PeerAction.appeared:
                outbox.send(creatureUnitCreate(creature));
                if (creature.life == CreatureSpawn.Life.corpse)
                    outbox.send(unitDeathState(creature.unitId));
                else if (creature.walking) outbox.send(creatureMovement(creature));
                break;
            case PeerAction.moved:
                outbox.send(creatureMovement(creature));
                break;
            case PeerAction.disappeared:
                outbox.send(unitDestroyed(creature.unitId));
                break;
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
        if (unit.character.option.classId == stalkerClass)
            foreach (reply; starterActionBar(unit.id)) outbox.send(reply);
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
                user.world.show(unit, &observe, &hear, &observeCreature, &observeHit, &observeHealth, &observeLife);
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
