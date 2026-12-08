module wildstar.mysql;

import core.stdc.config : c_ulong;
import core.sys.posix.dlfcn : dlopen, dlsym, RTLD_NOW;
import std.conv : to;
import std.exception : enforce;
import std.format : format;
import std.process : environment;
import std.string : fromStringz, toStringz;
import std.traits : isIntegral, isFloatingPoint;

private struct MYSQL;
private struct Result;

// MySQL and MariaDB Connector/C both expose this API through opaque handles.
private struct Client
{
    extern(C) nothrow @nogc
    {
        MYSQL* function(MYSQL*) mysql_init;
        MYSQL* function(MYSQL*, const(char)*, const(char)*, const(char)*, const(char)*, uint, const(char)*, c_ulong) mysql_real_connect;
        int function(MYSQL*, const(char)*) mysql_set_character_set;
        void function(MYSQL*) mysql_close;
        void function() mysql_thread_end;
        uint function(MYSQL*) mysql_errno;
        const(char)* function(MYSQL*) mysql_error;
        int function(MYSQL*, const(char)*, c_ulong) mysql_real_query;
        Result* function(MYSQL*) mysql_store_result;
        uint function(Result*) mysql_num_fields;
        char** function(Result*) mysql_fetch_row;
        c_ulong* function(Result*) mysql_fetch_lengths;
        void function(Result*) mysql_free_result;
        ulong function(MYSQL*) mysql_affected_rows;
        ulong function(MYSQL*) mysql_insert_id;
    }
}

private __gshared Client api;

/// Called on the main thread before any worker opens a connection.
void loadMySql()
{
    void* library;
    foreach (name; ["libmysqlclient.so.24", "libmysqlclient.so.21", "libmariadb.so.3"])
    {
        library = dlopen(name.toStringz, RTLD_NOW);
        if (library) break;
    }
    enforce(library !is null, "Install the MySQL client library or MariaDB Connector/C");
    static foreach (i; 0 .. Client.tupleof.length)
    {{
        enum name = __traits(identifier, Client.tupleof[i]);
        api.tupleof[i] = cast(typeof(api.tupleof[i]))dlsym(library, name.toStringz);
        enforce(api.tupleof[i] !is null, "Missing MySQL client function " ~ name);
    }}
}

struct DbConfig
{
    string host, user, password, database, socket;
    ushort port;

    static DbConfig fromEnvironment()
    {
        return DbConfig(environment.get("WILDSTAR_DB_HOST", "127.0.0.1"),
            environment.get("WILDSTAR_DB_USER", "wildstar"), environment.get("WILDSTAR_DB_PASSWORD", ""),
            environment.get("WILDSTAR_DB_NAME", "wildstar"), environment.get("WILDSTAR_DB_SOCKET", ""),
            environment.get("WILDSTAR_DB_PORT", "3306").to!ushort);
    }
}

class DbError : Exception
{
    uint code;
    this(uint code, string message)
    {
        super("MySQL: " ~ message);
        this.code = code;
    }
}

// Hex literals preserve UTF-8 bytes and binary data under every SQL quoting mode.
private string literal(T)(T value)
{
    static if (isIntegral!T)
        return value.to!string;
    else static if (isFloatingPoint!T)
        return format!"%.17g"(cast(double)value);
    else static if (is(T : const(ubyte)[]) || is(T : const(char)[]))
    {
        import std.digest : toHexString;
        return "X'" ~ toHexString(cast(const(ubyte)[])value) ~ "'";
    }
    else static assert(false, "Unsupported SQL value " ~ T.stringof);
}

private string statement(string sql, Args...)(Args args)
{
    import std.array : split, appender;
    enum parts = sql.split("?");
    static assert(parts.length == Args.length + 1);
    auto result = appender!string();
    static foreach (i; 0 .. Args.length)
    {
        result.put(parts[i]);
        result.put(literal(args[i]));
    }
    result.put(parts[$ - 1]);
    return result.data;
}

/// One connection per session. A lost connection aborts the operation and its transaction.
final class MySql
{
    private MYSQL* handle;

    this(DbConfig config)
    {
        handle = api.mysql_init(null);
        enforce(handle !is null, "Could not initialize MySQL client");
        scope (failure) close();
        auto host = config.socket.length ? "localhost" : config.host;
        enum clientFoundRows = 2;
        if (!api.mysql_real_connect(handle, host.toStringz, config.user.toStringz, config.password.toStringz,
                config.database.toStringz, config.port, config.socket.length ? config.socket.toStringz : null, clientFoundRows))
            fail(); // CLIENT_FOUND_ROWS reports matched updates, including unchanged values
        if (api.mysql_set_character_set(handle, "utf8mb4"))
            fail();
    }

    void close()
    {
        if (handle)
        {
            api.mysql_close(handle);
            handle = null;
            api.mysql_thread_end();
        }
    }

    private void fail()
    {
        throw new DbError(api.mysql_errno(handle), api.mysql_error(handle).fromStringz.idup);
    }

    private void run(string sql)
    {
        if (api.mysql_real_query(handle, sql.ptr, sql.length))
            fail();
    }

    ulong execute(string sql, Args...)(Args args)
    {
        run(statement!sql(args));
        return api.mysql_affected_rows(handle);
    }

    ulong lastId() { return api.mysql_insert_id(handle); }

    string[][] query(string sql, Args...)(Args args)
    {
        run(statement!sql(args));
        auto res = api.mysql_store_result(handle);
        if (!res) fail();
        scope (exit) api.mysql_free_result(res);
        auto count = api.mysql_num_fields(res);
        string[][] rows;
        while (auto row = api.mysql_fetch_row(res))
        {
            auto sizes = api.mysql_fetch_lengths(res);
            auto copy = new string[count];
            foreach (i; 0 .. count)
                if (row[i]) copy[i] = row[i][0 .. sizes[i]].idup;
            rows ~= copy;
        }
        if (api.mysql_errno(handle)) fail();
        return rows;
    }
}
