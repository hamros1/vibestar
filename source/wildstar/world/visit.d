module wildstar.world.visit;

import std.algorithm : min;

import std.exception : enforce;
import std.stdio : stderr;
import wildstar.protocol.bag;
import wildstar.protocol.bits : BitReader;
import wildstar.protocol.chat;
import wildstar.protocol.combat;
import wildstar.protocol.entry;
import wildstar.protocol.envelope : openTagged;
import wildstar.protocol.frame : Packet, encodeFrame;
import wildstar.protocol.loot;
import wildstar.protocol.movement;
import wildstar.world.combat;
import wildstar.protocol.quest;
import wildstar.protocol.experience;
import wildstar.world.quest;
import wildstar.world.creature : CreatureSpawn;
import wildstar.world.loot;
import wildstar.world.map;
import wildstar.world.port;
import wildstar.world.gm : GmRequest, GmAction;
import wildstar.realm : LocalRealm;

/// The simulation end of one character visit. Client frames leave through User.
final class SimulationVisit : WorldVisit
{
    private LocalMap world;
    private WorldUnit unit;
    private VisitHost host;
    private string realmName;
    private ulong instanceId;
    private bool portalEnabled;
    private QuestTemplate[] quests;
    private uint dialogUnit;
    private ActionSet actionSet;
    debug (CombatTrace) private bool[ushort] seenOpcodes;

    static WorldVisit open(LocalMap world, Arrival arrival, VisitHost host)
    {
        auto unit = world.enter(arrival.character, arrival.health, equippedPower(arrival.bag));
        if (!unit) return null;
        scope (failure) world.leave(unit);
        auto visit = new SimulationVisit;
        visit.world = world;
        visit.unit = unit;
        visit.host = host;
        visit.quests = arrival.quests;
        visit.actionSet = arrival.actionSet;
        visit.realmName = arrival.realmName;
        visit.instanceId = arrival.instanceId;
        visit.portalEnabled = arrival.portalEnabled;
        foreach (frame; arrivalPackets(unit, LocalRealm.id, arrival.bag)) host.send(frame);
        if (kitFor(unit.character.option.classId) !is null)
            foreach (frame; starterActionBar(unit.id, unit.character.option.classId, unit.level, visit.actionSet)) host.send(frame);
        return visit;
    }

    override string gmCommand(GmRequest request)
    {
        if (request.action == GmAction.level)
        {
            import wildstar.world.experience : LevelChange;
            world.applyLevels([LevelChange(unit.character.id, request.level, unit.id)]);
            return "Character level updated.";
        }
        return world.gmCommand(unit, request, instanceId);
    }

    override uint id() { return unit.id; }

    override uint depart()
    {
        auto health = world.departAtPortal(unit, &host.saveLocation,
            (id) => host.send(unitDestroyed(id)));
        if (health)
        {
            host.send(endMovementControl());
            unit = null;
        }
        return health;
    }

    override void close()
    {
        if (unit !is null) world.leave(unit);
        unit = null;
    }

    private void observe(PeerAction action, WorldUnit other, MovementBatch movement, bool reset)
    {
        final switch (action)
        {
            case PeerAction.exposeApplied: case PeerAction.exposeRemoved: case PeerAction.creatureDied: case PeerAction.controlApplied: case PeerAction.controlRemoved: case PeerAction.opponentChanged: case PeerAction.deflected: assert(false);
            case PeerAction.innateApplied: case PeerAction.innateRemoved:
                foreach (frame; innateBuffState(other.id, other.location, other.innateBuff,
                    action == PeerAction.innateApplied)) host.send(frame);
                break;
            case PeerAction.shieldGearChanged:
                host.send(propertyChanged(other.id, 41, other.gear.shieldCapacity, other.gear.shieldCapacity));
                break;
            case PeerAction.gearChanged:
                host.send(gearProperties(other.id, other.gear));
                break;
            case PeerAction.combatChanged:
                host.send(combatState(other.id, other.fighting));
                break;
            case PeerAction.relocated:
                if (other is unit) host.send(endMovementControl());
                host.send(playerPose(other));
                if (other is unit) host.send(movementGrant(other));
                break;
            case PeerAction.appeared:
                host.send(playerUnitCreate(other, LocalRealm.id));
                host.send(unitPathType(other));
                if (other.innateBuff.castId)
                    foreach (frame; innateBuffState(other.id, other.location, other.innateBuff, true)) host.send(frame);
                other.showTimedBuffs(&observeBuff);
                if (other.fighting) host.send(combatState(other.id, true));
                host.visiblePlayer(other.character.id, other.id);
                if (!other.health) host.send(unitDeathState(other.id));
                break;
            case PeerAction.moved:
                foreach (frame; unitMovement(other.id, movement, reset))
                    host.send(frame);
                break;
            case PeerAction.disappeared:
                host.visiblePlayer(other.character.id, 0);
                host.send(unitDestroyed(other.id));
                break;
        }
    }

    private void observeLife(WorldUnit player)
    {
        if (!player.health)
        {
            host.send(unitDeathState(player.id));
            if (player is unit)
            {
                host.send(resurrectDialog(player.id, true));
                host.send(endMovementControl());
            }
            host.send(playerPose(player));
            return;
        }

        // The client accepts server movement until we grant movement control again.
        host.send(playerPose(player));
        observeHealth(player.id, player.health);
        host.send(unitDeathState(player.id, player.health));
        if (player is unit)
        {
            host.send(resurrectDialog(player.id, false));
            host.send(movementGrant(player));
        }
    }

    override MapEvent input(Packet packet)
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
        if (inner.opcode == itemMove || inner.opcode == itemSplit || inner.opcode == itemDiscard)
        {
            auto request = readBagRequest(inner);
            auto result = host.editBag(request);
            foreach (frame; bagUpdates(result)) host.send(frame);
            if (result.changedEquipment(request))
                world.updateGear(unit, result.power);
        }
        else if (inner.opcode == targetSelect)
        {
            auto target = readTarget(inner);
            debug (CombatTrace) stderr.writefln("Select unit=%s target=%s", unit.id, target);
            world.selectTarget(unit, target);
        }
        else if (inner.opcode == castAtUnit || inner.opcode == castButton)
            handleCast(inner);
        else if (inner.opcode == 0x16f)
        {
            enforce(inner.body.length == 1, "Invalid stance selection");
            if (kitFor(unit.character.option.classId)) host.send(startingStance());
        }
        else if (inner.opcode == 0x801)
        {
            enforce(inner.body.length == 6, "Invalid stop cast");
            auto r = BitReader(inner.body);
            auto castId = r.get!32();
            r.skip(9);
            world.stopCast(unit, castId, r.get!1() != 0);
        }
        else if (inner.opcode == actionSetRequest)
        {
            ActionSet proposed;
            auto result = readActionSet(inner, unit.character.option.classId, unit.level, proposed);
            if (result == 1) result = world.actionSetStatus(unit);
            if (result == 1)
            {
                host.saveActionSet(proposed);
                host.send(encodeFrame(0xb2, [ubyte(1)]));
                foreach (frame; abilityItems(unit.id, unit.character.option.classId, actionSet, proposed)) host.send(frame);
                actionSet = proposed;
            }
            host.send(actionBar(actionSet, result));
        }
        else if (inner.opcode == 0x015a)
        {
            if (requestsHolocrypt(inner, unit.id))
                unit.revive(&host.revive);
        }
        else if (inner.opcode == lootItemRequest || inner.opcode == lootVacuum)
            collectLoot(inner);
        else if (inner.opcode == interact)
        {
            dialogUnit = 0;
            auto target = dialogTarget(inner);
            auto creature = world.dialogCreature(unit, target);
            foreach (quest; quests)
                if (quest.giver == creature)
                {
                    dialogUnit = target;
                    host.send(dialogStart(target));
                    break;
                }
        }
        else if (inner.opcode == acceptQuest || inner.opcode == completeQuest ||
            inner.opcode == abandonQuest || inner.opcode == trackQuest)
        {
            auto command = readQuestCommand(inner);
            foreach (quest; quests)
                if (quest.id == command.id)
                {
                    if (command.action == QuestAction.track || command.action == QuestAction.abandon ||
                        world.dialogCreature(unit, dialogUnit) == quest.giver)
                        world.applyLevels(host.requestQuest(command));
                    break;
                }
        }
        else if (!tagged)
            return MapEvent.none;
        else if (tag == 3)
        {
            auto event = unit.update(readMapRequest(inner), &host.saveLocation);
            if (event == MapEvent.entered)
            {
                host.arrived();
                world.show(unit, &observe, &hear, &observeCreature, &observeHit, &observeHealth,
                    &observeLife, &observeLoot, &host.saveDeath,
                    (id, previous, level) {
                        host.send(levelChanged(id, level));
                        if (id == unit.id)
                            foreach (frame; learnedAbilities(unit.character.option.classId, previous, level))
                                host.send(frame);
                    },
                    (id, stat, power) => host.send(resourceChanged(id, stat, power)), &observeBuff,
                    (spell, charges) => host.send(abilityCharges(spell, charges)), &host.revive);
            }
            else if (event == MapEvent.logoutStarted)
                host.send(logoutCountdown());
            return event;
        }
        else if (tag == realmTag && inner.opcode == chatSend)
        {
            auto line = readSay(inner.body);
            if (line.text == "!stealth")
            {
                if (unit.character.option.classId != stalkerClass || world.actionSetStatus(unit) != 1 ||
                    world.castInnate(unit, CastRequest.init) != CastResult.ok)
                    host.send(chatReceived(ChatChannel.system, 0, "", 0, "Stealth requires a living Stalker out of combat with the innate ready."));
                host.send(chatAccepted(line.chatId, unit.character.choices.name, realmName, unit.id));
                return MapEvent.none;
            }
            if (portalEnabled && line.text == "!portal")
            {
                host.send(chatAccepted(line.chatId, unit.character.choices.name, realmName, unit.id));
                return MapEvent.portal;
            }
            if (line.text.length)
                world.say(unit, line);
        }
        return MapEvent.none;
    }

    private void collectLoot(Packet request)
    {
        bool vacuum = request.opcode == lootVacuum;
        enforce(request.body.length == (vacuum ? 0 : 9), "Malformed loot request");
        uint source, item;
        if (!vacuum)
        {
            auto r = BitReader(request.body);
            source = r.get!32();
            item = r.get!32();
            r.skip(1); // either pickup path can collect this unbound item
        }
        bool full = false;
        foreach (drop; world.nearbyLoot(unit, source, item, vacuum))
        {
            auto result = host.collect(drop);
            if (result.result == PickupResult.full)
            {
                full = true;
                continue; // another drop may fit an existing stack
            }
            if (result.result != PickupResult.alreadySaved) host.send(bagChanged(result));
            world.removeLoot(drop.sourceId, true);
        }
        if (full) host.send(inventoryFull());
    }

    private void observeLoot(const ref GroundLoot drop, LootEvent event)
    {
        if (event == LootEvent.appeared)
        {
            host.send(groundLootCreate(drop));
            host.send(availableLoot(drop));
        }
        else
        {
            if (event == LootEvent.taken) host.send(lootTaken(drop, unit.id));
            host.send(lootRemoved(drop.sourceId));
            host.send(unitDestroyed(drop.sourceId));
        }
    }

    private void handleCast(Packet packet)
    {
        auto request = readCast(packet);

        auto base = request.slot < actionSet.slots.length ? actionSet.slots[request.slot] : 0;
        if (request.released)
        {
            world.releaseCharge(unit, base);
            return;
        }
        if (request.slot == innateSlot)
        {
            auto result = world.castInnate(unit, request);
            debug (CombatTrace) stderr.writefln("Innate unit=%s class=%s result=%s", unit.id, unit.character.option.classId, result);
            if (result != CastResult.ok)
            {
                auto kit = kitFor(unit.character.option.classId);
                host.send(castFailed(request.clientId, result, kit ? kit.innate.spell : 0));
            }
            return;
        }
        auto abilityToCast = abilityFor(unit.character.option.classId, base, unit.level);
        auto allies = abilityToCast && (abilityToCast.mechanic == Mechanic.injection ||
            abilityToCast.support != Support.none || abilityToCast.mixed || abilityToCast.spell == ClassSpell.pyrokineticFlame) ? host.partyCharacters() : null;
        auto result = world.castAbility(unit, request, base, &host.reportKill, &host.saveLocation, allies);
        debug (CombatTrace) stderr.writefln("Cast unit=%s opcode=%04x slot=%s target=%s result=%s",
            unit.id, packet.opcode, request.slot, request.target, result);
        if (result != CastResult.ok)
        {
            auto ability = abilityFor(unit.character.option.classId, base, unit.level);
            host.send(castFailed(request.clientId, result, ability is null ? 0 : ability.spell));
        }
    }

    private void observeHit(const ref CombatHit hit, bool showCast)
    {
        if (showCast)
        {
            if (hit.begin && (unit.id == hit.caster || unit.id == hit.controller) && hit.request.hasClientId)
                host.send(castConfirmed(hit));
            if (!hit.buffCast) foreach (frame; abilityHit(hit)) host.send(frame);
            if (unit.id == hit.caster && (hit.spell == 34718 || hit.spell == 34719 || hit.spell == 39132 || hit.spell == 39133 || hit.spell == ClassSpell.soothe))
                foreach (frame; chargeThreshold(hit)) host.send(frame);
        }
        foreach (impact; hit.impacts)
        {
            if (!showCast || hit.beneficial || impact.friendly) observeHealth(impact.target, impact.health);
            if (!impact.health) host.send(unitDeathState(impact.target));
        }
        if (hit.resetCooldown && unit.id == hit.caster) host.send(abilityCooldown(hit.resetCooldown, 0));
        if (hit.finish && hit.cooldown && (unit.id == hit.caster || unit.id == hit.controller))
            host.send(abilityCooldown(hit.cooldownSpell ? hit.cooldownSpell : hit.controller ? 42814 : hit.spell, hit.cooldown));
    }

    private void observeBuff(WorldUnit target, InnateBuff buff, bool applied)
    {
        foreach (frame; innateBuffState(target.id, target.location, buff, applied)) host.send(frame);
        if (buff.spell == 41551 || buff.spell == 75208)
            host.send(propertyChanged(target.id, 100, 1, applied ? (buff.spell == 41551 ? 1.2f : 1.15f) : 1f));
        if (buff.spell == 87860)
            host.send(propertyChanged(target.id, 101, 0, applied ? buff.stacks * 0.1f : 0f));
    }

    private void observeHealth(uint id, uint health)
    {
        host.send(id == unit.id ? playerHealthChanged(id, health) : healthChanged(id, health));
    }

    private void observeCreature(const ref CreatureSpawn creature, PeerAction action)
    {
        final switch (action)
        {
            case PeerAction.exposeApplied:
            case PeerAction.exposeRemoved:
                foreach (frame; innateBuffState(creature.unitId, creature.location, creature.diskExpose,
                    action == PeerAction.exposeApplied)) host.send(frame);
                host.send(propertyChanged(creature.unitId, 101, 0, action == PeerAction.exposeApplied ? -0.05f : 0));
                break;
            case PeerAction.creatureDied:
                observeHealth(creature.unitId, 0);
                host.send(unitDeathState(creature.unitId));
                break;
            case PeerAction.controlApplied:
            case PeerAction.controlRemoved:
                host.send(creatureControl(creature.unitId, creature.control, action == PeerAction.controlApplied));
                break;
            case PeerAction.innateApplied: case PeerAction.innateRemoved: case PeerAction.combatChanged:
            case PeerAction.relocated: case PeerAction.gearChanged: case PeerAction.shieldGearChanged: assert(false);
            case PeerAction.deflected:
                if (unit.seesPlayer(creature.opponentUnit))
                    host.send(deflectLog(creature.unitId, creature.opponentUnit));
                break;
            case PeerAction.opponentChanged:
                sendOpponent(creature);
                break;
            case PeerAction.appeared:
                host.send(creatureUnitCreate(creature));
                if (creature.diskExpose.effectId) observeCreature(creature, PeerAction.exposeApplied);
                if (creature.opponentUnit) sendOpponent(creature);
                if (creature.control.id) host.send(creatureControl(creature.unitId, creature.control, true));
                if (creature.tether.id) host.send(creatureControl(creature.unitId, creature.tether, true));
                if (creature.snare.id) host.send(creatureControl(creature.unitId, creature.snare, true));
                if (creature.life == CreatureSpawn.Life.corpse)
                    host.send(unitDeathState(creature.unitId));
                else if (creature.walking) host.send(creatureMovement(creature));
                break;
            case PeerAction.moved:
                host.send(creatureMovement(creature));
                break;
            case PeerAction.disappeared:
                host.send(unitDestroyed(creature.unitId));
                break;
        }
    }

    private void sendOpponent(const ref CreatureSpawn creature)
    {
        auto guardian = unit.seesCreature(creature.opponentUnit);
        auto target = guardian || unit.seesPlayer(creature.opponentUnit) ? creature.opponentUnit : 0;
        auto threat = target ? cast(uint)min(guardian ? creature.guardianThreat.get(creature.opponentCharacter, 0) :
            creature.threat.get(creature.opponentCharacter, 0), uint.max) : 0;
        host.send(creatureTarget(creature.unitId, target, threat));
    }

    private void hear(WorldUnit speaker, ChatLine line)
    {
        if (speaker is unit)
            host.send(chatAccepted(line.chatId, speaker.character.choices.name, realmName, speaker.id));
        else
            host.send(chatReceived(ChatChannel.say, speaker, line.text));
    }

}
