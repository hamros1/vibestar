module wildstar.auth.sts.session;

import std.base64 : Base64;
import std.bitmanip : littleEndianToNative, nativeToLittleEndian;
import std.exception : enforce;
import std.array : replace;
import std.socket : Socket;
import std.format : format;
import wildstar.auth.accounts : loadAccount;
import wildstar.mysql : DbConfig, MySql;
import wildstar.auth.sts.crypto;
import wildstar.auth.sts.message;
import wildstar.auth.tokens : GameTokens;

private enum Stage { fresh, connected, challenged, proved, loggedIn }

private void appendBlob(ref ubyte[] output, const(ubyte)[] bytes)
{
    output ~= nativeToLittleEndian(cast(uint)bytes.length)[];
    output ~= bytes;
}

private ubyte[] takeBlob(ref ubyte[] data, size_t limit)
{
    enforce(data.length >= 4, "Missing STS field length");
    auto count = littleEndianToNative!uint(data[0 .. 4]);
    enforce(count > 0 && count <= limit && count <= data.length - 4, "Invalid STS field length");
    auto bytes = data[4 .. 4+count];
    data = data[4+count .. $];
    return bytes;
}

private string keyReply(const(ubyte)[] data)
{
    return "<Reply><KeyData>" ~ Base64.encode(data).idup ~ "</KeyData></Reply>";
}

void handleSts(Socket peer, DbConfig database, GameTokens tokens)
{
    Credentials account;
    string name;
    auto reader = RequestReader(peer);
    Stage stage;
    StreamCipher receiveCipher, sendCipher;
    Challenge challenge;
    while (true)
    {
        auto request = reader.next(receiveCipher);
        try
        {
            string response;
            Proof proof;
            switch (request.path)
            {
                case "/Sts/Connect":
                    enforce(stage == Stage.fresh, "Unexpected Connect");
                    xmlField(request.body, "Connect", "ConnType");
                    stage = Stage.connected;
                    continue;
                case "/Sts/Ping":
                    continue;
                case "/Auth/LoginStart":
                    enforce(stage == Stage.connected, "Unexpected LoginStart");
                    auto login = xmlField(request.body, "Request", "LoginName");
                    {
                        auto db = new MySql(database);
                        scope (exit) db.close();
                        account = loadAccount(db, login);
                    }
                    name = account.login.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;");
                    challenge = new Challenge(account);
                    ubyte[] fields;
                    appendBlob(fields, account.salt[]);
                    appendBlob(fields, challenge.serverPublic());
                    response = keyReply(fields);
                    stage = Stage.challenged;
                    break;
                case "/Auth/KeyData":
                    enforce(stage == Stage.challenged, "Unexpected KeyData");
                    auto fields = Base64.decode(xmlField(request.body, "Request", "KeyData"));
                    auto publicA = takeBlob(fields, 128);
                    auto m1 = takeBlob(fields, 32);
                    enforce(!fields.length, "Trailing STS proof data");
                    proof = challenge.verify(publicA, m1);
                    challenge = null;
                    ubyte[] evidence;
                    appendBlob(evidence, proof.evidence);
                    response = keyReply(evidence);
                    stage = Stage.proved;
                    break;
                case "/Auth/LoginFinish":
                    enforce(stage == Stage.proved, "Unexpected LoginFinish");
                    response = format!"<Reply><LocationId/><UserId>%08x-0000-0000-0000-000000000000</UserId>"(account.accountId) ~
                        "<UserCenter>0</UserCenter><UserName>" ~ name ~ "</UserName><AccessMask>1</AccessMask></Reply>";
                    stage = Stage.loggedIn;
                    break;
                case "/GameAccount/ListMyAccounts":
                    enforce(stage == Stage.loggedIn, "Login required");
                    response = "<Reply type=\"array\"><GameAccount><Alias>" ~ name ~ "</Alias>" ~
                        format!"<Created/><GameAccountId>%u</GameAccountId></GameAccount></Reply>"(account.accountId);
                    break;
                case "/Auth/PageVerifiedIps":
                    enforce(stage == Stage.loggedIn, "Login required");
                    response = "<Reply><Items/></Reply>";
                    break;
                case "/Auth/RequestGameToken":
                    enforce(stage == Stage.loggedIn, "Login required");
                    response = "<Reply><Token>" ~ tokens.issue(account.login, account.accountId).toString ~ "</Token></Reply>";
                    break;
                default:
                    throw new Exception("Unknown STS request");
            }
            reply(peer, sendCipher, request.sequence, response);
            if (proof.key.length)
            {
                receiveCipher = new StreamCipher(proof.key);
                sendCipher = new StreamCipher(proof.key);
            }
        }
        catch (Exception e)
        {
            reply(peer, sendCipher, request.sequence,
                "<Error code=\"3002\" server=\"0\" module=\"0\" line=\"0\" text=\"0\"/>", false);
            return;
        }
    }
}
