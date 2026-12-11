module wildstar.cluster.remote;

import wildstar.world.bag : BagRequest, BagResult;
import core.thread : Thread;
import core.time : seconds;
import std.exception : enforce;
import std.socket;
import std.stdio : stderr;
import std.uuid : randomUUID;
import wildstar.cluster.link;
import wildstar.cluster.wire;
import wildstar.protocol.frame : encodeFrame, Packet;
import wildstar.world.character : CharacterLocation;
import wildstar.world.quest;
import wildstar.world.combat : ActionSet;
import wildstar.world.loot : GroundLoot;
import wildstar.world.map : MapEvent;
import wildstar.world.port;
import wildstar.world.gm : GmRequest;

/// One ordered command stream and one callback stream per visit. A blocked client
/// command cannot prevent a simulation tick from delivering a frame or saving death.
final class RemoteVisit : WorldVisit
{
    private Socket commands, events;
    private Thread reader;
    private UserEndpoint host;
    private uint unitId;

    static Admission reserve(string name, bool privateInstance)
    {
        Socket held;
        try
        {
            held = connect("world", name);
            sendMessage(held, Message.reserve, pack(protocolVersion));
            enforce(unpack!bool(reply(held)) == privateInstance, "Worker serves a different instance");
        }
        catch (Exception e)
        {
            if (held !is null) held.close();
            stderr.writefln("World worker %s unavailable: %s", name, e.msg);
            return Admission.init;
        }

        WorldVisit enter(Arrival arrival, UserEndpoint host)
        {
            auto commands = held;
            held = null;
            return open(commands, arrival, host);
        }
        void cancel() { if (held !is null) held.close(); }
        return Admission(&enter, &cancel);
    }

    private static WorldVisit open(Socket commands, Arrival arrival, UserEndpoint host)
    {
        auto visit = new RemoteVisit;
        visit.host = host;
        visit.commands = commands;
        scope (failure) visit.finish();
        auto token = randomUUID().toString;
        auto incoming = listener("events", token);
        scope (exit) incoming.close();
        sendMessage(visit.commands, Message.open, pack(VisitHello(protocolVersion, token, arrival)));
        incoming.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, 5.seconds);
        visit.events = incoming.accept();
        enforce(peerPid(visit.events) == peerPid(visit.commands), "Unexpected callback process");
        visit.reader = new Thread(&visit.readEvents);
        visit.reader.start();
        visit.unitId = unpack!uint(reply(visit.commands));
        if (visit.unitId) return visit;
        visit.finish();
        return null;
    }

    override uint id() { return unitId; }

    override MapEvent input(Packet packet)
    {
        sendMessage(commands, Message.input, encodeFrame(packet.opcode, packet.body));
        return unpack!MapEvent(reply(commands));
    }

    override string gmCommand(GmRequest request)
    {
        sendMessage(commands, Message.gmCommand, pack(request));
        return unpack!string(reply(commands));
    }

    private void readEvents()
    {
        try { host.serviceEvents(&dispatchEvents); }
        catch (Exception e)
        {
            stderr.writefln("World visit interrupted: %s", e.msg);
            commands.shutdown(SocketShutdown.BOTH);
            events.shutdown(SocketShutdown.BOTH);
            host.workerLost();
        }
    }

    private void dispatchEvents()
    {
        while (true)
        {
            auto event = nextMessage(events);
            ubyte[] result;
            switch (event.opcode)
            {
                case Message.frame: host.send(event.body); continue;
                case Message.visiblePlayer:
                    auto player = unpack!VisiblePlayer(event.body);
                    host.visiblePlayer(player.characterId, player.unitId);
                    continue;
                case Message.arrived: host.arrived(); break;
                case Message.location: host.saveLocation(unpack!CharacterLocation(event.body)); break;
                case Message.revive: host.revive(unpack!CharacterLocation(event.body)); break;
                case Message.death: result = pack(host.saveDeath()); break;
                case Message.partyCharacters: result = pack(host.partyCharacters()); break;
                case Message.bag: result = pack(host.editBag(unpack!BagRequest(event.body))); break;
                case Message.actionSet: host.saveActionSet(unpack!ActionSet(event.body)); break;
                case Message.quest: result = pack(host.requestQuest(unpack!QuestCommand(event.body))); break;
                case Message.kill: result = pack(host.reportKill(unpack!CreatureKill(event.body))); break;
                case Message.loot: result = pack(host.collect(unpack!GroundLoot(event.body))); break;
                case Message.flush: break;
                case Message.end:
                    sendMessage(events, Message.reply);
                    return;
                default: throw new Exception("Invalid World event");
            }
            sendMessage(events, Message.reply, result);
        }
    }

    private void finish()
    {
        commands.shutdown(SocketShutdown.BOTH);
        if (events !is null) events.shutdown(SocketShutdown.BOTH);
        if (reader !is null) reader.join();
        commands.close();
        if (events !is null) events.close();
    }

    override uint depart()
    {
        sendMessage(commands, Message.depart);
        return unpack!uint(reply(commands));
    }

    override void close()
    {
        scope (exit) finish();
        try
        {
            sendMessage(commands, Message.leave);
            reply(commands); // World released the unit; all User effects have been drained.
        }
        catch (Exception e) { stderr.writefln("World visit ended: %s", e.msg); }
    }
}
