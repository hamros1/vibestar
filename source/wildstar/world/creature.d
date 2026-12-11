module wildstar.world.creature;

import std.conv : to;
import core.time : MonoTime;
import std.math : atan2, cos, sin, sqrt, PI;
import std.random : uniform;
import wildstar.world.combat : ControlEffect, InnateBuff;
import wildstar.world.loot : LootTemplate;
import std.exception : enforce;
import wildstar.mysql : MySql, DbConfig;
import wildstar.world.character : CharacterLocation;

/// The database owns home. Only World advances location and the current walk.
struct CreatureSpawn
{
    enum Life { alive, corpse, absent }
    enum corpseDurationMs = 4_000;
    enum absentDurationMs = 6_000;
    Life life;
    ulong lifeDeadline;
    uint spawnId, templateId, unitId, ownerUnitId;
    ulong exposedUntil;
    uint creatureId, displayId, faction, level, health;
    uint maxHealth, killXp;
    bool trainingTarget;
    uint meleeDamage;
    float[uint] detectionRadius; // keyed by the player faction
    ulong nextDetection;
    LootTemplate[] loot;
    ulong opponentCharacter, nextSwing, intimidatedUntil;
    uint opponentUnit;
    double[ulong] threat; // character ID to accumulated threat in this encounter
    double[ulong] guardianThreat; // Geist threat, keyed by its owner
    ControlEffect control, snare, tether;
    uint blindSwings, tauntingBot;
    ulong[uint] pacifiedUntil;
    float[3] tetherAnchor;
    InnateBuff diskExpose;
    ulong diskExposeUntil;
    bool returningHome;
    MonoTime recoverAt;
    CharacterLocation home, location;
    float wanderRadius = 0;
    private float[3] origin;
    float[3] destination;
    ulong walkEnd;
    private ulong walkStart, nextWalk = 1_000;
    ulong sampleTime;
    bool walking() const @safe { return walkEnd != 0; }

    void die(ulong now)
    {
        life = Life.corpse;
        recoverAt = MonoTime.init;
        lifeDeadline = now + corpseDurationMs;
        sampleTime = now;
        walkEnd = 0;
        opponentCharacter = nextSwing = intimidatedUntil = 0;
        opponentUnit = 0;
        threat = null;
        guardianThreat = null;
        control = snare = tether = ControlEffect.init;
        blindSwings = tauntingBot = 0;
        pacifiedUntil = null;
        diskExpose = InnateBuff.init;
        exposedUntil = 0;
        returningHome = false;
    }

    void stopWalk(ulong now)
    {
        walkEnd = 0;
        sampleTime = now;
        nextWalk = now + 1_000;
    }

    void respawn(uint newUnitId, ulong now)
    {
        unitId = newUnitId;
        life = Life.alive;
        lifeDeadline = 0;
        health = maxHealth;
        location = home;
        stopWalk(now);
    }

    bool sampleWalk(ulong now)
    {
        sampleTime = now;
        if (walking)
        {
            if (now >= walkEnd)
            {
                location.position = destination;
                walkEnd = 0;
                nextWalk = now + 1_500;
                return true;
            }
            float t = cast(float)(now - walkStart) / (walkEnd - walkStart);
            foreach (i; 0 .. 3)
                location.position[i] = origin[i] + (destination[i] - origin[i]) * t;
            return false;
        }
        return false;
    }

    void walkTo(float[3] point, float speed)
    {
        if (tether.id)
        {
            auto dx = point[0] - tetherAnchor[0], dz = point[2] - tetherAnchor[2];
            auto distance = sqrt(dx * dx + dz * dz);
            if (distance > 3)
            {
                point[0] = tetherAnchor[0] + dx * 3 / distance;
                point[2] = tetherAnchor[2] + dz * 3 / distance;
            }
        }
        origin = location.position;
        destination = point;
        auto dx = point[0] - origin[0], dz = point[2] - origin[2];
        location.yaw = atan2(-dx, -dz);
        walkStart = sampleTime;
        walkEnd = walkStart + 1 + cast(ulong)(sqrt(dx*dx + dz*dz) * 1000 / speed);
    }

    /// Return true on a start or stop, when observers need new movement commands.
    bool advance(ulong now)
    {
        if (sampleWalk(now)) return true;
        if (walking || now < nextWalk || !wanderRadius) return false;

        auto position = location.position;
        // Pick a point in the opposite half of the home circle for a visible walk.
        auto towardHome = atan2(home.position[2] - position[2], home.position[0] - position[0]);
        auto angle = position == home.position ? uniform(0.0, 2 * PI)
            : towardHome + uniform(-PI / 2, PI / 2);
        auto radius = wanderRadius * uniform(0.5, 1.0);
        auto point = home.position;
        point[0] += cast(float)(radius * cos(angle));
        point[2] += cast(float)(radius * sin(angle));
        walkTo(point, 2);
        return true;
    }
}

private enum spawnSelect = `SELECT s.id,t.creature_id,t.display_id,t.faction,t.level,t.health,
        s.world,s.zone,s.x,s.y,s.z,s.yaw,COALESCE(w.radius,0),training.template_id IS NOT NULL,
        COALESCE(melee.damage,0),COALESCE(loot.item_id,0),COALESCE(loot.stack_limit,0),COALESCE(loot.quality,0),COALESCE(xp.amount,0),s.template_id
        FROM creature_spawn s JOIN creature_template t ON t.id=s.template_id
        LEFT JOIN creature_spawn_wander w ON w.spawn_id=s.id
        LEFT JOIN creature_training_target training ON training.template_id=t.id
        LEFT JOIN creature_melee melee ON melee.template_id=t.id
        LEFT JOIN creature_loot_template loot ON loot.template_id=t.id
        LEFT JOIN creature_kill_xp xp ON xp.template_id=t.id
        WHERE s.realm=?`;

CreatureSpawn[] loadCreatureSpawns(MySql db, ushort realm)
{
    auto spawns = decodeSpawns(db.query!(spawnSelect ~ " ORDER BY s.id,loot.item_id")(realm));
    size_t[uint] indexBySpawn;
    foreach (i, ref spawn; spawns) indexBySpawn[spawn.spawnId] = i;
    foreach (row; db.query!(`SELECT a.spawn_id,a.player_faction,a.radius FROM creature_spawn_aggro a
        JOIN creature_spawn s ON s.id=a.spawn_id WHERE s.realm=?`)(realm))
        if (auto i = row[0].to!uint in indexBySpawn)
            spawns[*i].detectionRadius[row[1].to!uint] = row[2].to!float;
    return spawns;
}

private CreatureSpawn[] decodeSpawns(string[][] rows)
{
    CreatureSpawn[] spawns;
    foreach (row; rows)
    {
        auto drop = LootTemplate(row[15].to!uint, row[16].to!uint, row[17].to!uint);
        auto id = row[0].to!uint;
        if (spawns.length && spawns[$-1].spawnId == id)
        {
            spawns[$-1].loot ~= drop;
            continue;
        }
        CreatureSpawn spawn;
        spawn.spawnId = id;
        spawn.templateId = row[19].to!uint;
        spawn.creatureId = row[1].to!uint;
        spawn.displayId = row[2].to!uint;
        spawn.faction = row[3].to!uint;
        spawn.level = row[4].to!uint;
        spawn.health = row[5].to!uint;
        spawn.maxHealth = spawn.health;
        spawn.home.world = row[6].to!ushort;
        spawn.home.zone = row[7].to!ushort;
        foreach (i, ref value; spawn.home.position)
            value = row[8+i].to!float;
        spawn.home.yaw = row[11].to!float;
        spawn.location = spawn.home;
        spawn.wanderRadius = row[12].to!float;
        spawn.trainingTarget = row[13] == "1";
        spawn.meleeDamage = row[14].to!uint;
        if (drop.itemId) spawn.loot ~= drop;
        spawn.killXp = row[18].to!uint;
        spawns ~= spawn;
    }
    return spawns;
}

// World opens a thread-local connection for each infrequent edit. The public map
// serializes the commit and the corresponding visibility change.
final class CreatureSpawnStore
{
    private DbConfig database;
    private ushort realm;

    this(DbConfig database, ushort realm)
    {
        this.database = database;
        this.realm = realm;
    }

    CreatureSpawn create(uint templateId, CharacterLocation home)
    {
        auto db = new MySql(database);
        scope (exit) db.close();
        db.execute!"START TRANSACTION"();
        scope (failure) db.execute!"ROLLBACK"();
        auto inserted = db.execute!(`INSERT INTO creature_spawn (template_id,realm,world,zone,x,y,z,yaw)
            SELECT id,?,?,?,?,?,?,? FROM creature_template WHERE id=?`)(realm, home.world, home.zone,
            home.position[0], home.position[1], home.position[2], home.yaw, templateId);
        if (!inserted)
        {
            db.execute!"ROLLBACK"();
            return CreatureSpawn.init;
        }
        auto spawns = decodeSpawns(db.query!(spawnSelect ~ " AND s.id=? ORDER BY loot.item_id")(realm, db.lastId));
        enforce(spawns.length == 1, "Could not load the new spawn");
        db.execute!"COMMIT"();
        return spawns[0];
    }

    bool move(uint spawnId, CharacterLocation home)
    {
        auto db = new MySql(database);
        scope (exit) db.close();
        return db.execute!(`UPDATE creature_spawn SET world=?,zone=?,x=?,y=?,z=?,yaw=? WHERE realm=? AND id=?`)(
            home.world, home.zone, home.position[0], home.position[1], home.position[2], home.yaw, realm, spawnId) == 1;
    }

    bool setWander(uint spawnId, double radius)
    {
        auto db = new MySql(database);
        scope (exit) db.close();
        db.execute!"START TRANSACTION"();
        scope (failure) db.execute!"ROLLBACK"();
        if (!db.query!"SELECT id FROM creature_spawn WHERE realm=? AND id=? FOR UPDATE"(realm, spawnId).length)
        {
            db.execute!"ROLLBACK"();
            return false;
        }
        if (radius)
            db.execute!(`INSERT INTO creature_spawn_wander (spawn_id,radius) VALUES (?,?)
                ON DUPLICATE KEY UPDATE radius=VALUES(radius)`)(spawnId, radius);
        else db.execute!"DELETE FROM creature_spawn_wander WHERE spawn_id=?"(spawnId);
        db.execute!"COMMIT"();
        return true;
    }
}
