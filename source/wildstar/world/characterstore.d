module wildstar.world.characterstore;

import std.bitmanip : littleEndianToNative, nativeToLittleEndian;
import std.conv : to;
import std.exception : enforce;
import std.uni : toLower;
import wildstar.world.character;
import wildstar.world.bag;
import wildstar.world.loot;
import wildstar.world.quest;
import wildstar.world.combat : ActionSet, defaultSet, abilityFor, slotLevels;
import wildstar.world.experience;
import wildstar.mysql : MySql, DbError;

final class CharacterStore
{
    private MySql db;
    this(MySql db) { this.db = db; }

    private static ubyte[] blob(const(uint)[] values)
    {
        ubyte[] data;
        foreach (value; values)
            data ~= nativeToLittleEndian(value);
        return data;
    }

    CreateResult create(string owner, ushort realm, const ref NewCharacter draft, const ref CreationCatalog catalog)
    {
        if (!validName(draft.name))
            return CreateResult(CreateStatus.invalidName);
        auto option = catalog.find(draft.creationId);
        if (!option)
        {
            import std.stdio : stderr;
            stderr.writefln("Character creation rejected: template %s is unavailable (%s offered)",
                draft.creationId, catalog.offered.length);
            return CreateResult(CreateStatus.invalid);
        }
        if (draft.path > 3)
            return CreateResult(CreateStatus.invalid);
        bool[uint] seen;
        foreach (label; draft.lookIds)
        {
            if (label in seen)
                return CreateResult(CreateStatus.invalid);
            seen[label] = true;
        }
        foreach (bits; draft.boneBits)
            if ((bits & 0x7f800000) == 0x7f800000) // non-finite float
                return CreateResult(CreateStatus.invalid);

        db.execute!"START TRANSACTION"();
        scope (failure) db.execute!"ROLLBACK"();
        // The exclusive roster row lock serializes slot checks across connections.
        db.execute!(`INSERT INTO character_rosters (realm, owner) VALUES (?, ?)
            ON DUPLICATE KEY UPDATE realm=VALUES(realm)`)(realm, owner);
        auto count = db.query!"SELECT COUNT(*) FROM characters WHERE realm=? AND owner=?"(realm, owner);
        if (count[0][0].to!uint >= characterSlots)
        {
            db.execute!"ROLLBACK"();
            return CreateResult(CreateStatus.full);
        }
        try
        {
            db.execute!(`INSERT INTO characters
                (realm,owner,name,name_key,creation_id,race,sex,class,faction,path,look_ids,look_values,bones)
                VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)`)(realm, owner, draft.name, draft.name.toLower,
                option.id, option.race, option.sex, option.classId, option.faction, draft.path,
                blob(draft.lookIds), blob(draft.lookValues), blob(draft.boneBits));
        }
        catch (DbError e)
        {
            if (e.code != 1062) throw e;
            db.execute!"ROLLBACK"();
            return CreateResult(CreateStatus.nameTaken);
        }
        auto id = db.lastId;
        db.execute!"COMMIT"();
        return CreateResult(CreateStatus.created, id);
    }

    void saveLocation(string owner, ushort realm, ulong id, CharacterLocation location)
    {
        auto matched = db.execute!(`INSERT INTO character_locations (character_id,world,zone,x,y,z,yaw)
            SELECT id,?,?,?,?,?,? FROM characters WHERE id=? AND realm=? AND owner=?
            ON DUPLICATE KEY UPDATE world=VALUES(world),zone=VALUES(zone),x=VALUES(x),
                y=VALUES(y),z=VALUES(z),yaw=VALUES(yaw)`)(location.world, location.zone,
            location.position[0], location.position[1], location.position[2], location.yaw, id, realm, owner);
        enforce(matched > 0, "Character location has no matching owner and realm");
    }

    InstanceRoute practiceInstance(ulong characterId)
    {
        auto rows = db.query!"SELECT id,worker FROM practice_instance WHERE character_id=?"(characterId);
        if (!rows.length) return InstanceRoute.init;
        auto id = rows[0][0].to!ulong;
        enforce(id > 0 && id < partyInstanceBit, "Invalid personal instance ID");
        return InstanceRoute(id, rows[0][1]);
    }

    InstanceRoute assignInstance(ulong characterId, string worker)
    {
        db.execute!(`INSERT INTO practice_instance (character_id,worker) VALUES (?,?)
            ON DUPLICATE KEY UPDATE character_id=VALUES(character_id)`)(characterId, worker);
        auto route = practiceInstance(characterId);
        enforce(route.worker == worker, "Instance already assigned to another worker");
        return route;
    }

    bool inPrivateInstance(ulong id)
    {
        return db.query!"SELECT character_id FROM character_private_instance WHERE character_id=?"(id).length != 0;
    }

    void setPrivateInstance(ulong id, bool isPrivate)
    {
        if (isPrivate)
            db.execute!"INSERT INTO character_private_instance (character_id) VALUES (?)"(id);
        else
            db.execute!"DELETE FROM character_private_instance WHERE character_id=?"(id);
    }

    BagItem[] inventory(ulong characterId)
    {
        BagItem[] items;
        auto rows = db.query!(`SELECT guid,item_id,bag_slot,stack_count,location FROM character_inventory
            WHERE character_id=? ORDER BY location,bag_slot`)(characterId);
        foreach (row; rows)
            items ~= BagItem(row[0].to!ulong, row[1].to!uint, row[2].to!uint, row[3].to!uint, row[4].to!uint);
        return items;
    }

    Pickup collectLoot(const ref GroundLoot drop)
    {
        db.execute!"START TRANSACTION"();
        scope (failure) db.execute!"ROLLBACK"();
        // One slot allocator per character, including when two connections contend.
        enforce(db.query!"SELECT id FROM characters WHERE id=? FOR UPDATE"(drop.characterId).length == 1,
            "Missing inventory owner");
        if (db.query!"SELECT character_id FROM character_loot_receipt WHERE claim_key=?"(drop.claimKey[]).length)
        {
            db.execute!"COMMIT"();
            return Pickup(PickupResult.alreadySaved);
        }
        auto pickup = grantItem(drop.characterId, drop.item.itemId, drop.item.stackLimit);
        if (pickup.result != PickupResult.full)
            db.execute!"INSERT INTO character_loot_receipt (claim_key,character_id) VALUES (?,?)"(
                drop.claimKey[], drop.characterId);
        db.execute!"COMMIT"();
        return pickup;
    }

    // The calling transaction holds the character row lock.
    private Pickup grantItem(ulong id, uint itemId, uint stackLimit)
    {
        bool[bagSlots] occupied;
        Pickup pickup;
        foreach (item; inventory(id))
        {
            if (item.location != inventoryBag) continue;
            occupied[item.slot] = true;
            if (item.itemId == itemId && item.count < stackLimit)
            {
                ++item.count;
                setCount(item);
                pickup = Pickup(PickupResult.stacked, item);
                break;
            }
        }
        if (pickup.result != PickupResult.stacked)
        {
            foreach (slot, used; occupied)
                if (!used)
                {
                    db.execute!(`INSERT INTO character_inventory (character_id,bag_slot,item_id,stack_count)
                        VALUES (?,?,?,1)`)(id, slot, itemId);
                    pickup = Pickup(PickupResult.added, BagItem(db.lastId, itemId, cast(uint)slot, 1));
                    break;
                }
        }
        return pickup;
    }

    BagResult editBag(ulong owner, BagRequest request)
    {
        db.execute!"START TRANSACTION"();
        scope (failure) db.execute!"ROLLBACK"();
        enforce(db.query!"SELECT id FROM characters WHERE id=? FOR UPDATE"(owner).length == 1, "Missing bag owner");
        auto result = applyBagEdit(owner, request);
        if (result.changedEquipment(request))
            result.power = equippedPower(inventory(owner));
        db.execute!"COMMIT"();
        return result;
    }

    private BagResult applyBagEdit(ulong owner, BagRequest request)
    {
        BagItem src, dst;
        foreach (item; inventory(owner))
        {
            if (request.action == BagAction.split ? item.guid == request.guid :
                item.slot == request.from && item.location == request.fromLocation)
                src = item;
            if (item.slot == request.to && item.location == request.toLocation) dst = item;
        }
        if (!src.guid) return BagResult.init;
        if (src.location == inventoryEquipped || request.toLocation == inventoryEquipped)
        {
            if (request.action != BagAction.move) return BagResult(BagChange.invalid, src);
            auto rows = db.query!"SELECT total_xp FROM character_experience WHERE character_id=?"(owner);
            uint level = rows.length ? levelForXp(rows[0][0].to!uint) : 1;
            bool fits(BagItem item, uint location, uint slot)
            {
                if (!item.guid || location == inventoryBag) return true;
                auto gear = equipmentFor(item.itemId);
                return gear && gear.slot == slot && item.count == 1 && level >= gear.minLevel;
            }
            if (!fits(src, request.toLocation, request.to) || !fits(dst, src.location, src.slot))
                return BagResult(BagChange.invalid, src);
        }
        if (request.action == BagAction.discard)
        {
            db.execute!"DELETE FROM character_inventory WHERE guid=?"(src.guid);
            return BagResult(BagChange.removed, src);
        }
        if (request.to >= bagSlots) return BagResult(BagChange.invalid, src);
        if (request.action == BagAction.split)
        {
            if (dst.guid || !request.count || request.count >= src.count)
                return BagResult(BagChange.invalid, src);
            db.execute!(`INSERT INTO character_inventory (character_id,bag_slot,item_id,stack_count)
                VALUES (?,?,?,?)`)(owner, request.to, src.itemId, request.count);
            dst = BagItem(db.lastId, src.itemId, request.to, request.count);
            src.count -= request.count;
            setCount(src);
            return BagResult(BagChange.split, src, dst);
        }
        if (src.slot == request.to && src.location == request.toLocation) return BagResult(BagChange.unchanged);
        if (!dst.guid)
        {
            src.slot = request.to;
            src.location = request.toLocation;
            db.execute!"UPDATE character_inventory SET bag_slot=?,location=? WHERE guid=?"(src.slot, src.location, src.guid);
            return BagResult(BagChange.moved, src);
        }
        if (src.location == inventoryBag && dst.location == inventoryBag && src.itemId == dst.itemId)
        {
            // Loot and quest awards currently supply the item definitions on the realm.
            auto limit = db.query!(`SELECT COALESCE(MIN(capacity),1) FROM
                (SELECT stack_limit AS capacity FROM creature_loot_template WHERE item_id=?
                 UNION ALL SELECT reward_stack_limit FROM quest_template WHERE reward_item=?) limits`)(
                src.itemId, src.itemId)[0][0].to!uint;
            if (limit > 1)
            {
                import std.algorithm : min;
                if (dst.count >= limit) return BagResult(BagChange.unchanged);
                uint amount = min(src.count, limit - dst.count);
                src.count -= amount;
                dst.count += amount;
                setCount(dst);
                if (src.count) setCount(src);
                else db.execute!"DELETE FROM character_inventory WHERE guid=?"(src.guid);
                return BagResult(BagChange.merged, src, dst);
            }
        }
        // Free one slot inside the transaction so the unique slot constraint also holds
        // in a full bag. Reinsert the same GUID. Loot receipts have character lifetime.
        import std.algorithm : swap;
        swap(src.slot, dst.slot);
        swap(src.location, dst.location);
        db.execute!"DELETE FROM character_inventory WHERE guid=?"(dst.guid);
        db.execute!"UPDATE character_inventory SET bag_slot=?,location=? WHERE guid=?"(src.slot, src.location, src.guid);
        db.execute!(`INSERT INTO character_inventory (guid,character_id,bag_slot,item_id,stack_count,location)
            VALUES (?,?,?,?,?,?)`)(dst.guid, owner, dst.slot, dst.itemId, dst.count, dst.location);
        return BagResult(BagChange.swapped, src, dst);
    }

    private void setCount(BagItem item)
    {
        db.execute!"UPDATE character_inventory SET stack_count=? WHERE guid=?"(item.count, item.guid);
    }

    ActionSet actionSet(ulong id, uint classId, uint level)
    {
        ActionSet set;
        auto rows = db.query!"SELECT slots FROM character_action_set WHERE character_id=?"(id);
        if (!rows.length) return defaultSet(classId);
        auto bytes = cast(const(ubyte)[])rows[0][0];
        enforce(bytes.length == set.slots.length * uint.sizeof, "Invalid stored action set");
        foreach (i, ref slot; set.slots)
        {
            slot = littleEndianToNative!uint(bytes[0 .. 4]);
            if (slot && (level < slotLevels[i] || !abilityFor(classId, slot, level))) slot = 0;
            bytes = bytes[4 .. $];
        }
        return set;
    }

    void saveActionSet(ulong id, ActionSet set)
    {
        db.execute!(`INSERT INTO character_action_set (character_id,slots) VALUES (?,?)
            ON DUPLICATE KEY UPDATE slots=VALUES(slots)`)(id, blob(set.slots[]));
    }

    QuestTemplate[] quests(uint faction)
    {
        QuestTemplate[] found;
        foreach (row; db.query!(`SELECT id,giver_creature,target_creature,alternate_target,
                required_kills,reward_item,reward_stack_limit,COALESCE(x.amount,0) FROM quest_template q
                LEFT JOIN quest_reward_xp x ON x.quest_id=q.id WHERE q.faction=? ORDER BY q.id`)(faction))
            found ~= QuestTemplate(row[0].to!ushort, row[1].to!uint, row[2].to!uint, row[3].to!uint,
                row[4].to!uint, row[5].to!uint, row[6].to!uint, row[7].to!uint);
        return found;
    }

    JournalEntry journalEntry(ulong owner, QuestTemplate quest)
    {
        auto rows = db.query!"SELECT progress,tracked,rewarded FROM character_quest WHERE character_id=? AND quest_id=?"(
            owner, quest.id);
        if (!rows.length) return JournalEntry(quest.id, QuestState.mentioned);
        auto progress = rows[0][0].to!uint;
        auto state = rows[0][2] == "1" ? QuestState.completed :
            progress >= quest.required ? QuestState.achieved : QuestState.accepted;
        return JournalEntry(quest.id, state, progress, rows[0][1] == "1");
    }

    bool acceptQuest(ulong owner, ushort quest)
    {
        return db.execute!"INSERT IGNORE INTO character_quest (character_id,quest_id) VALUES (?,?)"(owner, quest) == 1;
    }

    bool abandonQuest(ulong owner, ushort quest)
    {
        return db.execute!"DELETE FROM character_quest WHERE character_id=? AND quest_id=? AND rewarded=0"(owner, quest) == 1;
    }

    void trackQuest(ulong owner, ushort quest, bool tracked)
    {
        db.execute!"UPDATE character_quest SET tracked=? WHERE character_id=? AND quest_id=? AND rewarded=0"(
            cast(uint)tracked, owner, quest);
    }

    void setLevel(const ref Character character, uint level)
    {
        enforce(level >= 1 && level <= levelThresholds.length, "Invalid character level");
        db.execute!"START TRANSACTION"();
        scope (failure) db.execute!"ROLLBACK"();
        if (level < character.level)
            saveActionSet(character.id, actionSet(character.id, character.option.classId, level));
        db.execute!(`INSERT INTO character_experience (character_id,total_xp) VALUES (?,?)
            ON DUPLICATE KEY UPDATE total_xp=VALUES(total_xp)`)(character.id, levelThresholds[level-1]);
        db.execute!"COMMIT"();
    }

    // Called inside the transaction that consumes the kill or quest reward.
    private XpAward awardXp(ulong owner, uint requested)
    {
        if (!requested) return XpAward.init;
        db.execute!(`INSERT INTO character_experience (character_id) VALUES (?)
            ON DUPLICATE KEY UPDATE character_id=VALUES(character_id)`)(owner);
        auto previous = db.query!"SELECT total_xp FROM character_experience WHERE character_id=? FOR UPDATE"(owner)[0][0].to!uint;
        auto cap = levelThresholds[$-1];
        if (previous >= cap) return XpAward.init;
        import std.algorithm : min;
        auto amount = min(requested, cap - previous);
        auto total = previous + amount;
        db.execute!"UPDATE character_experience SET total_xp=? WHERE character_id=?"(total, owner);
        return XpAward(owner, amount, total);
    }

    QuestCredit[] creditKill(CreatureKill kill, CreditTarget[] targets, ulong[] xpOwners, out XpAward[] awards)
    {
        QuestCredit[] changes;
        if (!targets.length && !xpOwners.length) return changes;
        db.execute!"START TRANSACTION"();
        scope (failure) db.execute!"ROLLBACK"();
        foreach (owner; xpOwners)
            if (db.execute!(`INSERT IGNORE INTO character_kill_xp_receipt (character_id,kill_key)
                VALUES (?,?)`)(owner, kill.key[]))
            {
                auto award = awardXp(owner, kill.xp);
                if (award.amount) awards ~= award;
            }
        foreach (target; targets)
        {
            auto owner = target.character;
            auto quest = target.quest;
            auto rows = db.query!(`SELECT progress FROM character_quest WHERE character_id=? AND quest_id=?
                AND rewarded=0 AND progress<? FOR UPDATE`)(owner, quest.id, quest.required);
            if (!rows.length) continue;
            if (!db.execute!(`INSERT IGNORE INTO character_quest_credit (character_id,quest_id,kill_key)
                VALUES (?,?,?)`)(owner, quest.id, kill.key[])) continue;
            auto progress = rows[0][0].to!uint + 1;
            db.execute!"UPDATE character_quest SET progress=? WHERE character_id=? AND quest_id=?"(progress, owner, quest.id);
            changes ~= QuestCredit(owner, quest.id, progress, progress == quest.required);
        }
        db.execute!"COMMIT"();
        return changes;
    }

    Pickup turnInQuest(ulong owner, QuestTemplate quest, out XpAward award)
    {
        db.execute!"START TRANSACTION"();
        scope (failure) db.execute!"ROLLBACK"();
        enforce(db.query!"SELECT id FROM characters WHERE id=? FOR UPDATE"(owner).length == 1, "Missing reward owner");
        auto eligible = db.query!(`SELECT quest_id FROM character_quest WHERE character_id=? AND quest_id=?
            AND progress>=? AND rewarded=0 FOR UPDATE`)(owner, quest.id, quest.required);
        Pickup pickup = Pickup(PickupResult.alreadySaved);
        if (eligible.length)
        {
            pickup = grantItem(owner, quest.rewardItem, quest.stackLimit);
            if (pickup.result != PickupResult.full)
            {
                db.execute!"UPDATE character_quest SET rewarded=1 WHERE character_id=? AND quest_id=?"(owner, quest.id);
                award = awardXp(owner, quest.rewardXp);
            }
        }
        db.execute!"COMMIT"();
        return pickup;
    }

    void markDead(ulong id)
    {
        db.execute!("INSERT INTO character_deaths (character_id) VALUES (?) "
            ~ "ON DUPLICATE KEY UPDATE character_id=VALUES(character_id)")(id);
    }

    void revive(string owner, ushort realm, ulong id, CharacterLocation location)
    {
        db.execute!"START TRANSACTION"();
        scope (failure) db.execute!"ROLLBACK"();
        saveLocation(owner, realm, id, location);
        enforce(db.execute!"DELETE FROM character_deaths WHERE character_id=?"(id) == 1,
            "Missing saved death at revival");
        db.execute!"COMMIT"();
    }

    Character[] list(string owner, ushort realm)
    {
        auto rows = db.query!(`SELECT c.id,name,creation_id,race,sex,class,faction,path,bones,
                l.world,l.zone,l.x,l.y,l.z,l.yaw,d.character_id IS NOT NULL,COALESCE(x.total_xp,0)
            FROM characters c LEFT JOIN character_locations l ON l.character_id=c.id
            LEFT JOIN character_experience x ON x.character_id=c.id
            LEFT JOIN character_deaths d ON d.character_id=c.id
            WHERE c.owner=? AND c.realm=? ORDER BY c.id`)(owner, realm);
        Character[] roster;
        foreach (row; rows)
        {
            Character c;
            c.id = row[0].to!ulong;
            c.choices.name = row[1];
            c.option = CreationOption(row[2].to!uint, row[3].to!uint, row[4].to!uint,
                row[5].to!uint, row[6].to!uint);
            c.choices.creationId = c.option.id;
            c.choices.path = row[7].to!uint;
            auto bones = cast(const(ubyte)[])row[8];
            enforce(bones.length % 4 == 0 && bones.length <= 1024, "Invalid stored character bones");
            while (bones.length)
            {
                c.choices.boneBits ~= littleEndianToNative!uint(bones[0 .. 4]);
                bones = bones[4 .. $];
            }
            if (row[9].length)
            {
                c.location.world = row[9].to!ushort;
                c.location.zone = row[10].to!ushort;
                foreach (i, ref component; c.location.position)
                    component = row[11 + i].to!float;
                c.location.yaw = row[14].to!float;
            }
            c.dead = row[15] == "1";
            c.totalXp = row[16].to!uint;
            roster ~= c;
        }
        return roster;
    }
}
