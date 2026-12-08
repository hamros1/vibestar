module wildstar.auth.sts.crypto;

import std.algorithm : reverse, countUntil;
import std.bigint : BigInt, powmod;
import std.digest.sha : sha256Of;
import std.exception : enforce;

// OpenSSL 3's Linux ABI. RC4 is the stream cipher specified by STS.
private struct RC4Key
{
    uint x, y;
    uint[256] table;
}
private extern(C) nothrow @nogc
{
    int RAND_bytes(ubyte* data, int length);
    int CRYPTO_memcmp(const(void)* a, const(void)* b, size_t count);
    void RC4_set_key(RC4Key* state, int length, const(ubyte)* key);
    void RC4(RC4Key* state, size_t length, const(ubyte)* input, ubyte* output);
}

void fillRandom(ubyte[] bytes)
{
    enforce(bytes.length <= int.max && RAND_bytes(bytes.ptr, cast(int)bytes.length) == 1,
            "System randomness unavailable");
}

bool sameSecret(const(ubyte)[] a, const(ubyte)[] b)
{
    return a.length == b.length && CRYPTO_memcmp(a.ptr, b.ptr, a.length) == 0;
}

final class StreamCipher
{
    private RC4Key state;

    this(const(ubyte)[] key)
    {
        enforce(key.length == 64, "Invalid STS key");
        RC4_set_key(&state, cast(int)key.length, key.ptr);
    }

    void apply(ubyte[] data)
    {
        RC4(&state, data.length, data.ptr, data.ptr);
    }
}

private BigInt fromLE(const(ubyte)[] data)
{
    BigInt n = 0;
    foreach_reverse (b; data)
        n = (n << 8) + b;
    return n;
}

private ubyte[] toLE(BigInt n)
{
    ubyte[] bytes;
    do
    {
        bytes ~= cast(ubyte)(n & 255).toInt;
        n >>= 8;
    } while (n != 0);
    return bytes;
}

private BigInt modulus()
{
    return BigInt("0xeeaf0ab9adb38dd69c33f80afa8fc5e86072618775ff3c0b9ea2314c9c256576d674df7496ea81d3383b4813d692c6e0e0d5d8e250b98be48e495c1d6089dad15dc7d7b46154d6b6ce8ef4ad69b15d4982559b297bcf1885c529f566660e57ec68edbc3c05726cc02fd4cbf4976eaa9afd5138fe8376435b9fc61d2fc0eb06e3");
}

private void reverseWords(ubyte[] bytes)
{
    for (size_t lo = 0, hi = bytes.length; lo < hi; lo += 4)
    {
        hi -= 4;
        auto word = bytes[lo .. lo + 4].dup;
        bytes[lo .. lo + 4] = bytes[hi .. hi + 4];
        bytes[hi .. hi + 4] = word[];
    }
}

// STS hashes each unsigned little-endian integer padded to whole 32-bit words.
private BigInt hashInts(bool reorder, BigInt[] fields...)
{
    ubyte[] input;
    foreach (field; fields)
    {
        input ~= toLE(field);
        input.length = (input.length + 3) & ~size_t(3);
    }
    auto digest = sha256Of(input);
    if (reorder)
        reverseWords(digest[]);
    return fromLE(digest[]);
}

private ubyte[] sessionKey(BigInt secret)
{
    auto bytes = toLE(secret);
    enforce(bytes.length >= 4, "Invalid STS secret");
    auto zero = bytes.countUntil(cast(ubyte)0);
    size_t pairs = 2;
    if (zero >= 0 && zero < cast(ptrdiff_t)bytes.length - 4)
        pairs = (bytes.length - zero) / 2;

    ubyte[] even, odd;
    foreach (i; 0 .. pairs)
    {
        even ~= bytes[$ - 1 - 2*i];
        odd ~= bytes[$ - 2 - 2*i];
    }
    auto left = sha256Of(even);
    auto right = sha256Of(odd);
    ubyte[] key;
    foreach (i; 0 .. left.length)
        key ~= [left[i], right[i]];
    return key;
}

struct Credentials
{
    uint accountId;
    string login;
    ubyte[16] salt;
    ubyte[128] verifier; // unsigned little-endian SRP group element

    static Credentials create(string login, string password)
    {
        enforce(login.length && password.length, "Both account and password are required");
        Credentials account;
        account.login = login;
        fillRandom(account.salt[]);
        auto digest = sha256Of(login, ":", password);
        auto x = hashInts(true, fromLE(account.salt[]), fromLE(digest[]));
        auto bytes = toLE(powmod(BigInt(2), x, modulus()));
        account.verifier[0 .. bytes.length] = bytes;
        return account;
    }
}

struct Proof
{
    ubyte[] key;
    ubyte[] evidence;
}

final class Challenge
{
    private Credentials account;
    private BigInt b, publicB, verifier;

    this(Credentials account)
    {
        this.account = account;
        ubyte[32] entropy;
        fillRandom(entropy[]);
        b = fromLE(entropy[]);
        auto n = modulus();
        auto g = BigInt(2);
        verifier = fromLE(account.verifier[]);
        enforce(verifier > 0 && verifier < n, "Invalid stored SRP verifier");
        publicB = (hashInts(true, n, g) * verifier + powmod(g, b, n)) % n;
        enforce(b != 0 && publicB != 0, "Invalid server ephemeral");
    }

    ubyte[] serverPublic() { return toLE(publicB); }

    Proof verify(const(ubyte)[] publicBytes, const(ubyte)[] evidence)
    {
        enforce(publicBytes.length > 0 && publicBytes.length <= 128, "Invalid client public value");
        auto a = fromLE(publicBytes);
        auto n = modulus();
        enforce(a > 0 && a < n, "Invalid client public value");
        auto u = hashInts(true, a, publicB);
        enforce(u != 0, "Invalid SRP scrambler");
        auto secret = powmod(a * powmod(verifier, u, n) % n, b, n);
        auto key = sessionKey(secret);
        auto k = fromLE(key);
        auto identity = sha256Of(account.login);
        auto group = hashInts(false, n) ^ hashInts(false, BigInt(2));
        auto m1 = hashInts(false, group, fromLE(identity[]), fromLE(account.salt[]), a, publicB, k);
        enforce(sameSecret(toLE(m1), evidence), "Invalid login proof");
        // Reversing the digest words twice gives the server's SHA-256 proof.
        auto m2 = toLE(hashInts(false, a, m1, k));
        m2.length = 32;
        return Proof(key, m2);
    }
}
