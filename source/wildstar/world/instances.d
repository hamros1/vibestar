module wildstar.world.instances;

import core.thread : Thread;
import core.time : MonoTime, msecs, seconds;
import wildstar.world.creature : CreatureSpawn, CreatureSpawnStore;
import wildstar.world.map : LocalMap;

/// Each resident instance has its own live units, spawns, drops and simulation clock.
final class InstanceMaps
{
    private struct Resident
    {
        LocalMap map;
        MonoTime created, lastDeparture;
        size_t visits;
    }
    private CreatureSpawn[] spawns;
    private Resident[ulong] residents;

    private CreatureSpawnStore publicStore;

    this(CreatureSpawn[] spawns, CreatureSpawnStore publicStore = null)
    {
        this.spawns = spawns;
        this.publicStore = publicStore;
    }

    LocalMap acquire(ulong id)
    {
        synchronized (this)
        {
            auto r = id in residents;
            if (!r)
            {
                residents[id] = Resident(new LocalMap(spawns, id != 0, id ? null : publicStore), MonoTime.currTime);
                r = id in residents;
            }
            ++r.visits;
            return r.map;
        }
    }

    void release(ulong id)
    {
        synchronized (this)
        {
            auto r = id in residents;
            assert(r && r.visits);
            if (--r.visits == 0) r.lastDeparture = MonoTime.currTime;
        }
    }

    private void tick(MonoTime now)
    {
        Resident[] active;
        synchronized (this)
        {
            ulong[] expired;
            foreach (id, ref r; residents)
            {
                if (id && !r.visits && now - r.lastDeparture >= 120.seconds)
                    expired ~= id;
                else if (now >= r.created)
                    active ~= r;
            }
            foreach (id; expired) residents.remove(id);
        }
        foreach (r; active)
            r.map.tick((now - r.created).total!"msecs");
    }

    void start(bool privateWorker)
    {
        // Keep the public world's simulation running from startup.
        if (!privateWorker)
        {
            acquire(0);
            release(0);
            // A GM can add the first wandering creature after startup.
        }
        auto clock = new Thread({
            while (true)
            {
                tick(MonoTime.currTime);
                Thread.sleep(100.msecs);
            }
        });
        clock.isDaemon = true;
        clock.start();
    }
}

unittest
{
    auto maps = new InstanceMaps(null);
    auto a = maps.acquire(9);
    auto b = maps.acquire(10);
    assert(a !is b);
    maps.release(9);
    maps.tick(MonoTime.currTime);
    assert(maps.acquire(9) is a);
    maps.release(9);
    maps.tick(MonoTime.currTime + 121.seconds);
    assert(maps.acquire(9) !is a);
    assert(maps.acquire(10) is b);
}
