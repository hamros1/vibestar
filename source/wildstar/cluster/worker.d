module wildstar.cluster.worker;

import wildstar.world.bag : BagRequest, BagResult;
import core.time : seconds;
import std.exception : enforce;
import std.socket : Socket, SocketShutdown;
import std.stdio : writefln, stdout;
import wildstar.cluster.link;
import wildstar.cluster.wire;
import wildstar.net.server : acceptLoop;
import wildstar.net.transport : readFrame;
import wildstar.protocol.frame : Packet, decodeHeader, headerSize;
import wildstar.world.character : CharacterLocation;
import wildstar.world.quest;
import wildstar.world.combat : ActionSet;
import wildstar.world.experience;
import wildstar.world.loot : GroundLoot, Pickup;
import wildstar.world.instances : InstanceMaps;
import wildstar.world.port;
import wildstar.world.gm : GmRequest;
import wildstar.world.visit : SimulationVisit;

/// Simulation callbacks can originate on another visit's thread or the map clock.
/// Writes on this ordered channel never compete with the inbound command reader.
private final class RemoteHost : VisitHost
{
    Socket events, commands;
    this(Socket events, Socket commands) { this.events = events; this.commands = commands; }

    private ubyte[] exchange(Message kind, ubyte[] body = null)
    {
        synchronized (this)
        {
            scope (failure) commands.shutdown(SocketShutdown.BOTH);
            sendMessage(events, kind, body);
            return reply(events);
        }
    }

    private void publish(Message kind, ubyte[] frame)
    {
        synchronized (this)
        {
            try { sendMessage(events, kind, frame); }
            catch (Exception) { commands.shutdown(SocketShutdown.BOTH); }
        }
    }
    override void send(ubyte[] frame) { publish(Message.frame, frame); }
    override void visiblePlayer(ulong characterId, uint unitId)
    {
        publish(Message.visiblePlayer, pack(VisiblePlayer(characterId, unitId)));
    }
    override void arrived() { exchange(Message.arrived); }
    override void saveLocation(CharacterLocation l) { exchange(Message.location, pack(l)); }
    override void revive(CharacterLocation l) { exchange(Message.revive, pack(l)); }
    override bool saveDeath()
    {
        try { return unpack!bool(exchange(Message.death)); }
        catch (Exception) { return false; }
    }
    override ulong[] partyCharacters() { return unpack!(ulong[])(exchange(Message.partyCharacters)); }
    override BagResult editBag(BagRequest request) { return unpack!BagResult(exchange(Message.bag, pack(request))); }
    override void saveActionSet(ActionSet set) { exchange(Message.actionSet, pack(set)); }
    override LevelChange[] requestQuest(QuestCommand q) { return unpack!(LevelChange[])(exchange(Message.quest, pack(q))); }
    override LevelChange[] reportKill(CreatureKill k) { return unpack!(LevelChange[])(exchange(Message.kill, pack(k))); }
    override Pickup collect(GroundLoot d) { return unpack!Pickup(exchange(Message.loot, pack(d))); }
}

void listenWorker(InstanceMaps maps, string name, bool privateInstance)
{
    auto server = listener("world", name);
    scope (exit) server.close();
    writefln("World worker listening on local socket %s", name);
    stdout.flush();
    acceptLoop(server, (commands) {
        auto pid = peerPid(commands);
        auto p = readFrame(commands, 5.seconds);
        enforce(p.opcode == Message.reserve && unpack!uint(p.body) == protocolVersion,
            "Expected compatible visit reservation");
        sendMessage(commands, Message.reply, pack(privateInstance));
        p = readFrame(commands, 15.seconds);
        enforce(p.opcode == Message.open, "Expected worker visit");
        auto hello = unpack!VisitHello(p.body);
        enforce(hello.versionNumber == protocolVersion, "Worker protocol version mismatch");
        enforce(privateInstance == (hello.arrival.instanceId != 0), "Instance belongs to a different worker role");
        auto events = connect("events", hello.eventChannel);
        scope (exit) events.close();
        enforce(peerPid(events) == pid, "Visit channels belong to different processes");
        auto host = new RemoteHost(events, commands);
        auto map = maps.acquire(hello.arrival.instanceId);
        scope (exit) maps.release(hello.arrival.instanceId);
        auto visit = SimulationVisit.open(map, hello.arrival, host);
        scope (exit) if (visit !is null) visit.close();
        if (visit is null)
        {
            host.exchange(Message.end);
            sendMessage(commands, Message.reply, pack(0u));
            return;
        }
        sendMessage(commands, Message.reply, pack(visit.id));
        while (true)
        {
            p = nextMessage(commands);
            if (p.opcode == Message.gmCommand)
            {
                auto result = visit.gmCommand(unpack!GmRequest(p.body));
                host.exchange(Message.flush); // Deliver client updates before User posts the result.
                sendMessage(commands, Message.reply, pack(result));
                continue;
            }
            if (p.opcode == Message.depart)
            {
                sendMessage(commands, Message.reply, pack(visit.depart()));
                continue;
            }
            if (p.opcode == Message.leave)
            {
                visit.close();
                host.exchange(Message.end);
                sendMessage(commands, Message.reply);
                return;
            }
            enforce(p.opcode == Message.input && p.body.length >= headerSize, "Invalid visit command");
            auto h = decodeHeader(p.body[0 .. headerSize]);
            enforce(h.bodySize == p.body.length - headerSize, "Invalid forwarded frame");
            auto result = visit.input(Packet(h.opcode, p.body[headerSize .. $]));
            sendMessage(commands, Message.reply, pack(result));
        }
    });
}
