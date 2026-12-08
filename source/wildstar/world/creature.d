module wildstar.world.creature;

import std.conv : to;
import core.time : MonoTime;
import std.math : atan2, cos, sin, sqrt, PI;
import std.random : uniform;
import wildstar.mysql : MySql;
import wildstar.world.character : CharacterLocation;

/// The database owns home. Only World advances location and the current walk.
struct CreatureSpawn
{
    uint spawnId, unitId;
    uint creatureId, displayId, faction, level, health;
    uint maxHealth;
    bool trainingTarget;
    MonoTime recoverAt;
    CharacterLocation home, location;
    float wanderRadius = 0;
    private float[3] origin;
    float[3] destination;
    ulong walkEnd;
    private ulong walkStart, nextWalk = 1_000;
    ulong sampleTime;
    bool walking() const @safe { return walkEnd != 0; }

    /// Return true on a start or stop, when observers need new movement commands.
    bool advance(ulong now)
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
        if (now < nextWalk || !wanderRadius) return false;

        origin = location.position;
        // Pick a point in the opposite half of the home circle for a visible walk.
        auto towardHome = atan2(home.position[2] - origin[2], home.position[0] - origin[0]);
        auto angle = origin == home.position ? uniform(0.0, 2 * PI)
            : towardHome + uniform(-PI / 2, PI / 2);
        auto radius = wanderRadius * uniform(0.5, 1.0);
        destination = home.position;
        destination[0] += cast(float)(radius * cos(angle));
        destination[2] += cast(float)(radius * sin(angle));
        auto dx = destination[0] - origin[0];
        auto dz = destination[2] - origin[2];
        location.yaw = atan2(-dx, -dz);
        walkStart = now;
        walkEnd = now + 1 + cast(ulong)(sqrt(dx*dx + dz*dz) * 500); // 2 units/second
        return true;
    }
}

CreatureSpawn[] loadCreatureSpawns(MySql db, ushort realm)
{
    auto rows = db.query!(`SELECT s.id,t.creature_id,t.display_id,t.faction,t.level,t.health,
        s.world,s.zone,s.x,s.y,s.z,s.yaw,COALESCE(w.radius,0),training.template_id IS NOT NULL
        FROM creature_spawn s JOIN creature_template t ON t.id=s.template_id
        LEFT JOIN creature_spawn_wander w ON w.spawn_id=s.id
        LEFT JOIN creature_training_target training ON training.template_id=t.id
        WHERE s.realm=? ORDER BY s.id`)(realm);
    CreatureSpawn[] spawns;
    foreach (row; rows)
    {
        CreatureSpawn spawn;
        spawn.spawnId = row[0].to!uint;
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
        spawns ~= spawn;
    }
    return spawns;
}
