"""Exercise the split servers using MySQL and an independent Python socket client."""

from contextlib import contextmanager
from tempfile import TemporaryDirectory
from xml.sax.saxutils import escape
import sqlite3
import math
from concurrent.futures import ThreadPoolExecutor
import os
from uuid import UUID, uuid4
from sts_client import StsClient, answer, rc4, unpack_blobs
from io import BytesIO
from pathlib import Path
import re
import select
import socket
import struct
import subprocess
import sys
import time
import unittest


ROOT = Path(__file__).resolve().parents[1]
AUTH = ROOT / "bin" / "wildstar-auth"
WORLD = ROOT / "bin" / "wildstar-world"


def mysql(sql, database=None):
    cmd = ["mysql", "--no-defaults", "--batch", "--skip-column-names", "--default-character-set=utf8mb4",
           "--user", os.environ.get("WILDSTAR_DB_USER", "wildstar")]
    if os.environ.get("WILDSTAR_DB_SOCKET"):
        cmd += ["--protocol=socket", "--socket", os.environ["WILDSTAR_DB_SOCKET"]]
    else:
        cmd += ["--protocol=tcp", "--host", os.environ.get("WILDSTAR_DB_HOST", "127.0.0.1"),
                "--port", os.environ.get("WILDSTAR_DB_PORT", "3306")]
    if database:
        cmd += ["--database", database]
    return subprocess.run(cmd, input=sql, text=True, stdout=subprocess.PIPE, check=True,
                          env={**os.environ, "MYSQL_PWD": os.environ.get("WILDSTAR_DB_PASSWORD", "")}).stdout


# Hand-encoded from the build 16042 layout. The five-bit connection type
# shares a byte with the low bits of the auth message.
GREETING = bytes.fromhex("""
    35 00 00 00 03 00 aa 3e 00 00 00 00 00 00 00 00
    00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00
    03 14 33 2f 01 00 00 00 00 00 00 00 00 00 00 00
    00 00 00 00 00
""")


ACCOUNT = "pilot@example.test"
PASSWORD = "local-test-password"


BUILD_KEY = 0xd283f5b34a8dc685
REALM_NAME = "Local Näxus"
START_POSITION = (29.1286, -853.8716, -560.188)
START_YAW = -2.751458


# Exile/Dominion weapons, proficiency mask, resource stat/maximum/start, tier-one bases.
KITS = {
    1: (81346, 81352, 18, 3, 1000, 0, (18309, 37968, 38017)),
    2: (81347, 81353, 66, 3, 100, 0, (26468, 25473, 25635)),
    3: (81351, 81357, 262152, 3, 5, 0, (19102, 19019, 19022)),
    4: (81348, 81354, 260, 3, 4, 4, (38201, 16322, 26543)),
    5: (81349, 81355, 1048580, 5, 100, 100, (23148, 23161, 23173)),
    7: (81350, 81356, 4104, 6, 100, 100, (27638, 20684, 20325)),
}


INNATES = {1: (30828, 46867), 2: (31779, 47866), 3: (38012, 58586),
           4: (46615, 69450), 5: (30075, 46073), 7: (31213, 47273)}
LEVEL_FOUR = {1: 18359, 2: 27002, 3: 28756, 4: 26038, 5: 23183, 7: 20718}
LEVEL_FIVE = {1:(19778,33802), 2:(25951,41756), 3:(19136,32936),
              4:(25692,41496), 5:(32336,48584), 7:(30666,46690)}
LEVEL_SIX = {1:(37245,39339,18578), 2:(20628,25472,25623), 3:(19030,19033,19218),
             4:(25530,25579,38210), 5:(23500,23699,23892), 7:(23441,23479,23012)}

LEVEL_SEVEN = {1:(18363,35468), 2:(20492,25680), 3:(19031,21743),
               4:(25747,47807), 5:(26865,31976), 7:(20323,23418)}

LEVEL_EIGHT_TO_TEN = {
    1: (23328, 18580, 36860, 23169, 35526),
    2: (20763, 25673, 26059, 28614, 34176),
    3: (19024, 21812, 22282, 19355, 21613),
    4: (47675, 25666, 16336, 26529, 26120),
    5: (23218, 23221, 31937, 23587, 23694),
    7: (20734, 21490, 27774, 23468, 30160),
}

LEVEL_TWELVE = {
    1: ((18360, 32129), (18585, 32358)),
    2: ((25739, 41543), (27082, 42894)),
    3: ((19190, 33081), (19207, 33140)),
    4: ((22861, 38279), (26061, 41866)),
    5: ((23236, 38860), (23608, 39268)),
    7: ((21056, 35356), (37920, 58428)),
}

DEFAULT_TEMPLATES = [1, 467, 468, 469, 470, 471, 472, 479, 480, 484, 485, 486, 487]


def float_bits(*values):
    return int.from_bytes(struct.pack(f"<{len(values)}f", *values), "little")


def envelope(data, encrypt=True, key=BUILD_KEY):
    # The binary login cipher restarts with each inner frame.
    multiplier = 0xaa7f8ea9
    mask = (1 << 64) - 1
    seed = 0x718da9074f2deb91
    word = (seed + key) * multiplier & mask
    table = bytearray()
    for _ in range(16):
        table.extend(struct.pack("<Q", word))
        seed = (seed + word) * multiplier & mask
        word = (key + word) * multiplier & mask
    state = bytearray(struct.pack("<Q", seed))
    result = bytearray()
    for i, plain in enumerate(data):
        lane = i % 8
        block = (0xaa7f8eaa * len(data) + i // 8) % 16
        result.append(plain ^ state[lane] ^ table[8 * block + lane])
        state[lane] = result[-1] if encrypt else plain
    return bytes(result)


def login_packet(name, token, build):
    wide = (name + "\0").encode("utf-16le")
    body = struct.pack("<IQH", build, 0, len(wide) // 2) + wide + bytes(16) + token.bytes_le
    body += bytes(16 + 3 + 24 + 1 + 40)  # Empty hardware strings, all numeric fields zero.
    return client_frame(0x592, body)


def client_frame(opcode, body=b"", key=BUILD_KEY):
    inner = struct.pack("<I", len(body) + 6) + envelope(struct.pack("<H", opcode) + body, key=key)
    return struct.pack("<IH", len(inner) + 6, 0x244) + inner


def read_envelope(stream, outer_opcode, key=BUILD_KEY):
    size, outer, inner = struct.unpack("<IHI", stream.read(10))
    if outer != outer_opcode or size != inner + 6 or not 6 <= inner <= 65530:
        raise ValueError("invalid server envelope")
    data = envelope(stream.read(inner - 4), False, key)
    return struct.unpack_from("<H", data)[0], data[2:]


def world_key(ticket):
    value = 0x718da9074f2deb91
    for b in ticket:
        value = (value + b) * 0xaa7f8ea9 % (1 << 64)
    return (value + BUILD_KEY) * 0xaa7f8ea9 % (1 << 64)


def wide(name):
    data = name.encode("utf-16le")
    if len(data) < 256:
        return bytes([len(data)]) + data
    return struct.pack("<H", len(data) | 1) + data


def world_hello(account_id, ticket, name):
    return client_frame(0x58f, struct.pack("<I16sQ", account_id, ticket, 0)
                        + wide(name) + struct.pack("<I", 3))


class BitFields:
    def __init__(self, data=b""):
        self.value = int.from_bytes(data, "little")
        self.offset = 0
        self.size = len(data) * 8

    def read(self, width):
        if self.offset + width > self.size:
            raise EOFError("truncated bit field")
        result = (self.value >> self.offset) & ((1 << width) - 1)
        self.offset += width
        return result

    def write(self, value, width):
        self.value |= value << self.offset
        self.offset += width

    def bytes(self):
        return self.value.to_bytes((self.offset + 7) // 8, "little")

    def read_wide(self):
        size = 2 * self.read(15 if self.read(1) else 7)
        return self.read(8 * size).to_bytes(size, "little").decode("utf-16le")


def movement(*commands, clock=1000):
    # Each tuple contains a five-bit command type, its payload bits, and their width.
    batch = BitFields()
    batch.write(clock, 32)
    batch.write(len(commands) + 1, 32)
    batch.write(0, 5)  # SetTime
    batch.write((clock + 200) & 0xffffffff, 32)
    for kind, value, width in commands:
        batch.write(kind, 5)
        batch.write(value, width)
    return batch.bytes()


def send_say(client, slot, text, channel=4, tag=0x0b, channel_id=0):
    bits = BitFields()
    bits.write(channel, 14)
    bits.write(channel_id, 64)
    encoded = wide(text)
    bits.write(int.from_bytes(encoded, "little"), 8 * len(encoded))
    bits.write(0, 5)  # plain text
    bits.write(slot, 16)
    body = bits.bytes()
    client.send(0x38c, struct.pack("<BIH", tag, len(body) + 6, 0x1c3) + body)


def send_whisper(client, slot, target, text, realm="", account=False, tag=0x0b):
    tail = BitFields()
    tail.write(0, 5)  # plain text
    tail.write(slot, 16)
    tail.write(account, 1)
    body = wide(target) + wide(realm) + wide(text) + tail.bytes()
    client.send(0x38c, struct.pack("<BIH", tag, len(body) + 6, 0x1d4) + body)


class WorldClient:
    def __init__(self, peer, stream, key):
        self.peer, self.stream, self.key = peer, stream, key
        self.combat = {}
        self.opponents = {}

    def send(self, opcode, body=b"", *, nested=False, map_message=False):
        if nested or map_message:
            body = struct.pack("<IH", len(body) + 6, opcode) + body
            opcode = 0x25c
            if map_message:
                body = b"\x03" + body
                opcode = 0x38c
        self.peer.sendall(client_frame(opcode, body, self.key))

    def receive(self):
        # Combat notifications can interleave with a solicited reply.
        while True:
            op, body = read_envelope(self.stream, 0x3dc, self.key)
            if op == 0x908:
                unit, target, threat = struct.unpack("<III", body)
                assert unit and (target or not threat)
                self.opponents[unit] = target
                continue
            if op != 0x89a:
                return op, body
            unit, enabled = struct.unpack("<IB", body)
            assert unit and enabled in (0, 1)
            self.combat[unit] = bool(enabled)

    def __call__(self, opcode, body=b"", **options):
        self.send(opcode, body, **options)
        return self.receive()


class AuthSmokeTest(unittest.TestCase):
    def setUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.directory = Path(directory.name)
        self.database = "wildstar_test_" + uuid4().hex
        mysql(f"CREATE DATABASE {self.database} CHARACTER SET utf8mb4")
        self.addCleanup(mysql, f"DROP DATABASE {self.database}")
        mysql((ROOT / "sql/schema.sql").read_text(), self.database)
        self.processes = []
        self.addCleanup(self.stop)
        self.start()
        self.ids = {}
        self.create_account(ACCOUNT, PASSWORD)

    def provision(self, account, password):
        return subprocess.run([AUTH, "--create-account", account], text=True, capture_output=True,
                              env={**os.environ, "WILDSTAR_DB_NAME": self.database, "WILDSTAR_PASSWORD": password})

    def create_account(self, account, password):
        result = self.provision(account, password)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.ids[account.lower()] = int(result.stdout.split()[-1])

    def launch(self, args, fields, **env):
        process = subprocess.Popen(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                                   env={**os.environ, "WILDSTAR_DB_NAME": self.database, **env})
        self.processes.append(process)
        if not select.select([process.stdout], [], [], 5)[0]:
            raise TimeoutError("startup timed out")
        for field in fields:
            line = process.stdout.readline()
            match = re.search(r"127\.0\.0\.1:(\d+)", line)
            if not match:
                raise RuntimeError(f"{args[0]} startup failed: {line} {process.stderr.readline()}")
            setattr(self, field, ("127.0.0.1", int(match[1])))
        return process

    def start(self, creation_table=None, private_workers=()):
        args = [WORLD, "--world-port", "0", "--realm-name", REALM_NAME]
        if not os.environ.get("WILDSTAR_TEST_STANDALONE"):
            self.worker_name = self.database
            self.start_worker()
            args.extend(["--connect-worker", self.worker_name])
            for suffix in private_workers:
                self.private_worker = self.start_private_worker(suffix)
                args.extend(["--private-worker", self.worker_name + suffix])
        if creation_table:
            args.extend(["--creation-table", creation_table])
        self.launch(args, ["world"])
        self.start_auth()

    def start_worker(self):
        self.worker_process = self.launch([WORLD, "--worker", self.worker_name], [])
        self.assertIn("World worker listening", self.worker_process.stdout.readline())

    def start_private_worker(self, suffix="_private"):
        process = self.launch([WORLD, "--worker", self.worker_name + suffix, "--private-instance"], [])
        self.assertIn("World worker listening", process.stdout.readline())
        return process

    def start_auth(self):
        self.auth_process = self.launch([AUTH, "--port", "0", "--sts-port", "0",
                                         "--world-port", str(self.world[1]), "--realm-name", REALM_NAME],
                                        ["auth", "sts"])

    def stop(self):
        while self.processes:
            process = self.processes.pop()
            process.terminate()
            process.communicate(timeout=5)

    def binary_exchange(self, parts):
        with socket.create_connection(self.auth, timeout=3) as peer, peer.makefile("rb") as stream:
            self.assertEqual(stream.read(len(GREETING)), GREETING)
            for part in parts:
                peer.sendall(part)
            peer.shutdown(socket.SHUT_WR)
            return stream.read()

    def redeem(self, token, name=ACCOUNT, build=16042):
        packet = login_packet(name, token, build)
        response = self.binary_exchange([packet[:2], packet[2:7], packet[7:]])
        stream = BytesIO(response)
        opcode, body = read_envelope(stream, 0x76)
        if opcode == 0x591:
            self.assertEqual(body, bytes(4))
            self.read_handoff(stream, name)
            self.assertEqual(stream.read(), b"")
            return 0
        self.assertEqual(opcode, 0x63d)
        self.assertEqual(stream.read(), b"")
        self.assertEqual(body[4:], bytes(8))
        return struct.unpack_from("<I", body)[0]

    def read_handoff(self, stream, account=ACCOUNT):
        self.assertEqual(read_envelope(stream, 0x76), (0x763, bytes(4)))
        opcode, body = read_envelope(stream, 0x76)
        self.assertEqual(opcode, 0x3db)
        ip, port, ticket, account_id = struct.unpack_from("<IH16sI", body)
        self.assertEqual(body[26:], wide(REALM_NAME) + bytes(7))
        endpoint = socket.inet_ntoa(ip.to_bytes(4, "big")), port
        self.assertEqual(endpoint, self.world)
        self.assertEqual(account_id, self.ids[account.lower()])
        return endpoint, account_id, ticket

    def start_login(self, client, account=ACCOUNT, expected_status=200):
        connect = client.request("/Sts/Connect", "<Connect><ConnType>400</ConnType></Connect>")
        start = client.request("/Auth/LoginStart", f"<Request><LoginName>{escape(account)}</LoginName></Request>")
        client.socket.sendall(connect[:7])
        client.socket.sendall(connect[7:] + start)
        status, reply = client.reply(2)
        self.assertEqual(status, expected_status)
        if status == 200:
            return unpack_blobs(reply)
        self.assertEqual(reply.get("code"), "3002")

    def test_bad_frames(self):
        for packet in [struct.pack("<IH", 5, 0x592), struct.pack("<IH", 65537, 0x592),
                       struct.pack("<IH", 12, 0x592) + bytes(1), struct.pack("<IHI", 10, 0, 16042)]:
            self.assertEqual(self.binary_exchange([packet]), b"")

    def test_login_required(self):
        with socket.create_connection(self.sts, timeout=3) as peer:
            client = StsClient(peer)
            client.send("/Auth/RequestGameToken")
            status, error = client.reply(1)
            self.assertEqual((status, error.get("code")), (400, "3002"))

    def test_wrong_password(self):
        with socket.create_connection(self.sts, timeout=5) as peer:
            client = StsClient(peer)
            salt, server = self.start_login(client)
            proof, _, _ = answer(ACCOUNT, "wrong", salt, server)
            client.send("/Auth/KeyData", f"<Request><KeyData>{proof}</KeyData></Request>")
            self.assertEqual(client.reply(3)[0], 400)

    def login_token(self, account=ACCOUNT, password=PASSWORD):
        with socket.create_connection(self.sts, timeout=5) as peer:
            client = StsClient(peer)
            salt, server = self.start_login(client, account)
            proof, expected, key = answer(account.lower(), password, salt, server)
            message = client.request("/Auth/KeyData", f"<Request><KeyData>{proof}</KeyData></Request>")
            client.send_key = rc4(key)
            peer.sendall(message + client.request("/Auth/LoginFinish"))
            status, reply = client.reply(3)
            self.assertEqual(status, 200)
            self.assertEqual(unpack_blobs(reply), [expected])
            client.receive_key = rc4(key)
            status, finish = client.reply(4)
            self.assertEqual((status, finish.findtext("UserName")), (200, account.lower()))
            account_id = self.ids[account.lower()]
            self.assertEqual(finish.findtext("UserId"), f"{account_id:08x}-0000-0000-0000-000000000000")
            client.send("/GameAccount/ListMyAccounts")
            game_account = client.reply(5)[1].find("GameAccount")
            self.assertEqual(game_account.findtext("Alias"), account.lower())
            self.assertEqual(game_account.findtext("GameAccountId"), str(account_id))
            client.send("/Auth/RequestGameToken")
            token = UUID(client.reply(6)[1].findtext("Token"))

            return token

    def test_concurrent_player_accounts(self):
        other, password = "Copilot&Nav@example.test", "another password"
        self.create_account(other, password)
        self.assertNotEqual(self.ids[ACCOUNT], self.ids[other.lower()])
        self.assertNotEqual(self.provision(other.upper(), PASSWORD).returncode, 0)
        with socket.create_connection(self.sts, timeout=5) as peer:
            self.start_login(StsClient(peer), "missing@example.test", expected_status=400)
        with socket.create_connection(self.sts, timeout=5) as peer:
            client = StsClient(peer)
            salt, server = self.start_login(client, other)
            proof, _, _ = answer(other.lower(), PASSWORD, salt, server)
            client.send("/Auth/KeyData", f"<Request><KeyData>{proof}</KeyData></Request>")
            self.assertEqual(client.reply(3)[0], 400)

        with ThreadPoolExecutor(2) as pool:
            pilot = pool.submit(self.login_token, ACCOUNT.upper(), PASSWORD)
            copilot = pool.submit(self.login_token, other, password)
            first, second = pilot.result(), copilot.result()
        self.assertEqual(self.redeem(first, name=other), 16)
        with self.world_session(token=first) as a, self.world_session(other, token=second) as b:
            result, pilot_id = self.create(a, "First Pilot")
            self.assertEqual(result, 3)
            self.assertEqual(self.roster(b)[0], [])
            self.assertEqual(b(0x7dd, struct.pack("<Q", pilot_id)), (0x162, bytes([2])))
            self.assertEqual(self.create(b, "Other Pilot")[0], 3)
            self.assertEqual([row[1] for row in self.roster(a)[0]], ["First Pilot"])

    def test_token_handoff(self):
        token = self.login_token()
        self.assertEqual(self.redeem(uuid4()), 16)
        self.assertEqual(self.redeem(token, "someone@example.test"), 16)
        self.assertEqual(self.redeem(token, build=16041), 19)
        with ThreadPoolExecutor(2) as pool:
            self.assertEqual(sorted(pool.map(self.redeem, [token, token])), [0, 16])
        self.assertEqual(self.redeem(token), 16)


    def world_greeting(self, stream):
        opcode, body = read_envelope(stream, 0x3dc)
        self.assertEqual(opcode, 3)
        expected = bytearray(GREETING[6:])
        struct.pack_into("<II", expected, 4, 1, 21)
        expected[26] |= 8  # world connection type 11
        self.assertEqual(body, expected)

    def test_realm_selection(self):
        token = self.login_token()
        ping = struct.pack("<IHB", 7, 0, 13)
        pong = struct.pack("<IHB", 7, 1, 13)
        with socket.create_connection(self.auth, timeout=3) as auth, auth.makefile("rb") as login:
            self.assertEqual(login.read(len(GREETING)), GREETING)
            auth.sendall(ping + login_packet(ACCOUNT, token, 16042))
            self.assertEqual(login.read(7), pong)
            self.assertEqual(read_envelope(login, 0x76), (0x591, bytes(4)))
            endpoint, account_id, ticket = self.read_handoff(login)
            auth.sendall(ping)
            self.assertEqual(login.read(7), pong)
            key = world_key(ticket)

            def refused(frame):
                with socket.create_connection(endpoint, timeout=3) as peer, peer.makefile("rb") as stream:
                    self.world_greeting(stream)
                    peer.sendall(frame)
                    self.assertEqual(stream.read(1), b"")

            refused(client_frame(0x7a4))
            refused(struct.pack("<IH", 6, 0))  # transport ping missing its index
            refused(world_hello(account_id, token.bytes_le, ACCOUNT))
            refused(world_hello(account_id, ticket, "other@example.test"))
            refused(world_hello(account_id + 1, ticket, ACCOUNT))
            hello = world_hello(account_id, ticket, ACCOUNT.upper())
            with socket.create_connection(endpoint, timeout=3) as peer, peer.makefile("rb") as stream:
                self.world_greeting(stream)
                # The next frame is already encrypted with the world-session key.
                peer.sendall(ping + hello[:5])
                self.assertEqual(stream.read(7), pong)
                peer.sendall(hello[5:] + ping + client_frame(0x7a4, key=key))
                self.assert_slots(stream, key)
                self.assertEqual(stream.read(7), pong)
                opcode, realms = read_envelope(stream, 0x3dc, key)
                self.assertEqual(opcode, 0x761)
                self.assertEqual(struct.unpack_from("<QII", realms), (0, 1, 1))
                name = wide(REALM_NAME)
                self.assertEqual(realms[16:16+len(name)], name)
                details = realms[16+len(name):]
                # Flags, PvE/up/low bit fields, reserved fields, realm summary.
                self.assertEqual(details[:29], bytes(8) + b"\x10" + bytes(20))
                self.assertEqual(details[29:], b"\x01" + bytes(26))
                refused(hello)  # consumed even while the original world socket is live

                peer.sendall(client_frame(0x25c, struct.pack("<IH", 6, 0x241), key)
                             + client_frame(0x7df, struct.pack("<I", 1), key)
                             + client_frame(0x7e0, key=key))
                opcode, roster = read_envelope(stream, 0x3dc, key)
                self.assertEqual(opcode, 0x117)
                self.assertGreater(struct.unpack_from("<Q", roster)[0], 116444736000000000)
                self.assertEqual(self.parse_roster(roster), ([], DEFAULT_TEMPLATES, 2))
                peer.sendall(client_frame(0x7df, struct.pack("<I", 2), key))
                self.assertEqual(stream.read(1), b"")


    def assert_slots(self, stream, key):
        self.assertEqual(read_envelope(stream, 0x3dc, key), (0x968, struct.pack("<III", 1, 12, 2)))

    def world_ticket(self, account=ACCOUNT, password=PASSWORD, token=None):
        token = token or self.login_token(account, password)
        frames = self.binary_exchange([login_packet(account, token, 16042)])
        login = BytesIO(frames)
        self.assertEqual(read_envelope(login, 0x76), (0x591, bytes(4)))
        return self.read_handoff(login, account)

    @contextmanager
    def world_session(self, account=ACCOUNT, password=PASSWORD, token=None):
        endpoint, account_id, ticket = self.world_ticket(account, password, token)
        key = world_key(ticket)
        with socket.create_connection(endpoint, timeout=3) as peer, peer.makefile("rb") as stream:
            self.world_greeting(stream)
            peer.sendall(world_hello(account_id, ticket, account))
            self.assert_slots(stream, key)

            yield WorldClient(peer, stream, key)

    def parse_roster(self, data, locations=None):
        read = BitFields(data).read
        self.assertGreater(read(64), 116444736000000000)
        records = []
        for _ in range(read(32)):
            char_id = read(64)
            name_len = read(15 if read(1) else 7)
            name = b"".join(struct.pack("<H", read(16)) for _ in range(name_len)).decode("utf-16le")
            sex, race, cls, faction, level = [read(n) for n in (2, 5, 5, 32, 32)]
            self.assertEqual((read(32), read(32)), (0, 0))  # item visual lists
            pos, yaw, zone = (locations or {}).get(char_id, (START_POSITION, START_YAW, 0))
            self.assertEqual((read(15), read(15), read(14)), (3460, zone, 1))
            self.assertEqual(read(160), float_bits(*pos, yaw, 0))
            path = read(3)
            self.assertEqual(read(2 + 32 + 4), 0)  # status flags, costume mask, costume count
            bones = [read(32) for _ in range(read(32))]
            self.assertEqual(read(32), 0)
            records.append((char_id, name, sex, race, cls, faction, level, path, bones))
        offered = [read(32) for _ in range(read(32))]
        self.assertEqual(read(32), 0)
        self.assertEqual(read(14), 1)
        self.assertEqual(read(14 + 64 + 32 + 32), 0)
        slots = read(32)
        self.assertEqual(read(32), len(records))
        self.assertEqual(read(15), 0)
        return records, offered, slots

    def roster(self, exchange, locations=None):
        opcode, body = exchange(0x7e0)
        self.assertEqual(opcode, 0x117)
        return self.parse_roster(body, locations)

    def create(self, exchange, name, creation_id=1, path=2, bones=()):
        payload = bytearray(struct.pack("<I", creation_id) + wide(name))
        tail = BitFields()
        tail.write(path, 3)
        tail.write(2, 32)
        for value in (8, 10, 5, 9):  # look IDs, then their values
            tail.write(value, 32)
        tail.write(len(bones), 32)
        for bits in bones:
            tail.write(bits, 32)
        payload += tail.bytes()
        opcode, body = exchange(0x25b, payload, nested=True)
        self.assertEqual(opcode, 0xdc)
        char_id, world, result = struct.unpack("<QIB", body)
        self.assertEqual(world, 0)
        if result != 3:
            self.assertEqual(char_id, 0)
        return result, char_id

    def test_creation_catalog_and_concurrency(self):
        # A synthetic build-16042 header and records, with one option requiring
        # currency. Only the free level-one row should be accepted and advertised.
        table = self.directory / "CharacterCreation.tbl"
        row = [0] * 28
        row[:5] = [41, 4, 3, 1, 167]
        row[22] = 1
        paid = row.copy()
        paid[0], paid[26] = 42, 100
        fields = bytes(28 * 24)
        header = struct.pack("<II11Q", 0x4454424c, 1, 0, 0, 112, 28, 0, 2, 224, len(fields), 0, 0, 0)
        table.write_bytes(header + fields + struct.pack("<56I", *(row + paid)))
        self.stop()
        self.start(creation_table=table)
        with self.world_session() as first, self.world_session() as second:
            self.assertEqual(self.roster(first), ([], [41], 2))
            self.assertEqual(self.create(first, "Racer One", creation_id=42), (1, 0))
            with ThreadPoolExecutor(2) as pool:
                results = list(pool.map(lambda session: self.create(session, "Racer One", creation_id=41),
                                        (first, second)))
            self.assertEqual(sorted(status for status, _ in results), [3, 6])
            char_id = next(char_id for status, char_id in results if status == 3)
            expected = (char_id, "Racer One", 1, 3, 4, 167, 1, 2, [])
            self.assertEqual(self.roster(first), ([expected], [41], 1))
            self.assertEqual(self.roster(second), ([expected], [41], 1))
        self.stop()
        self.start()  # The roster uses the saved template even after a catalog change.
        with self.world_session() as session:
            self.assertEqual(self.roster(session), ([expected], DEFAULT_TEMPLATES, 1))

    def assert_unit_create(self, entity, record, position, yaw, sender_time=0, motion=(), health=1000, ratings=(), shield=None):
        char_id, name, sex, race, cls, faction, level, path, bones = record
        unit = entity(32)
        self.assertGreater(unit, 0)
        self.assertEqual((entity(6), entity(64), entity(14)), (20, char_id, 1))
        self.assertEqual(entity(8), len(name) * 2)
        self.assertEqual(entity(len(name) * 16), int.from_bytes(name.encode("utf-16le"), "little"))
        self.assertEqual((entity(5), entity(5), entity(2)), (race, cls, sex))
        self.assertEqual(entity(64 + 8 + 8 + 4 + 5), 0)  # no group or guilds
        self.assertEqual([entity(32) for _ in range(entity(6))], bones[:63])
        self.assertEqual(entity(3 + 8 + 14 + 8), 0)
        has_focus = cls in (3, 4, 7)
        self.assertEqual(entity(5), (3 if cls in KITS else 2) + has_focus + (shield is not None))
        self.assertEqual((entity(5), entity(2), entity(32)), (0, 0, health))
        self.assertEqual((entity(5), entity(2), entity(32)), (10, 0, level))
        if cls in KITS:
            self.assertEqual((entity(5), entity(2), entity(32)), (KITS[cls][3], 1, float_bits(KITS[cls][5])))
        if has_focus:
            self.assertEqual((entity(5), entity(2), entity(32)), (1, 1, float_bits(1000)))
        if shield is not None:
            self.assertEqual((entity(5), entity(2), entity(32)), (20, 0, shield))
        self.assertEqual((entity(32), entity(5)), (sender_time, 2 + len(motion)))
        self.assertEqual((entity(5), entity(96), entity(1)), (2, float_bits(*position), 0))
        self.assertEqual((entity(5), entity(96), entity(1)), (14, float_bits(yaw, 0, 0), 0))
        for kind, value, width in motion:
            self.assertEqual((entity(5), entity(width)), (kind, value))
        self.assertEqual((entity(8), entity(8), entity(32), entity(32)),
                         ((2 if cls in KITS else 1) + has_focus + len(ratings), 7, float_bits(1000), float_bits(1000)))
        if cls in KITS:
            self.assertEqual((entity(8), entity(32), entity(32)), (KITS[cls][3] + 7, float_bits(KITS[cls][4]), float_bits(KITS[cls][4])))
        if has_focus:
            self.assertEqual((entity(8), entity(32), entity(32)), (5, float_bits(1000), float_bits(1000)))
        for prop, value in ratings:
            self.assertEqual((entity(8), entity(32), entity(32)), (prop, float_bits(value), float_bits(value)))
        self.assertEqual(entity(7 + 9 + 32), 0)
        self.assertEqual((entity(14), entity(14)), (faction, faction))
        return unit

    def assert_arrival(self, client, record, *, nested=False, position=START_POSITION, yaw=START_YAW, world=3460, health=1000, bag=(), transfer=False, xp=0, bindings=None, equipped=(), ratings=(), shield=None):
        char_id, name, sex, race, cls, faction, level, path, bones = record
        if not transfer:
            client.send(0x7dd, struct.pack("<Q", char_id), nested=nested)
        opcodes, bodies = zip(*(client.receive() for _ in range(8)))
        self.assertEqual(opcodes, (0xad, 0x262, 0x19b, 0x8b8, 0xf1, 0x636, 0x25e, 0x6bc))
        enter, entity, owner, unit_path, settings, control, state, paths = [BitFields(b).read for b in bodies]
        self.assertEqual((enter(15), enter(96), enter(64)), (world, float_bits(*position), 0))
        unit = self.assert_unit_create(entity, record, position, yaw, health=health, ratings=ratings, shield=shield)
        self.assertEqual((owner(32), owner(32)), (unit, 0))
        self.assertEqual((unit_path(32), unit_path(3)), (unit, path))
        self.assertEqual((settings(42), settings(32)), (0, 100))
        self.assertEqual((control(32), control(1), control(32)), (unit, 1, unit))
        self.assertEqual(state(32), int(cls in KITS) + len(equipped) + len(bag))
        if cls in KITS:
            self.assertEqual((state(64), state(64), state(18), state(9), state(32), state(32)),
                             ((1 << 32) | unit, 0, KITS[cls][0 if faction == 167 else 1], 0, 16, 1))
            self.assertEqual(state(32+64+32+64+32+32+8+96+2*67+18+3+4+6+32), 0)
            self.assertEqual(state(6), 0x31)
        for guid, item_id, slot, count in equipped:
            self.assert_bag_item(state, guid, item_id, slot, count, 0x31, location=0)
        for guid, item_id, slot, count in bag:
            self.assert_bag_item(state, guid, item_id, slot, count, 0x31)
        self.assertEqual((state(16 * 64), state(32), state(32)), (0, xp, 0))
        self.assertEqual(state(32), KITS[cls][2] if cls in KITS else 0)
        self.assertEqual(state(2 * 32 + 3 + 16 + 32 + 14 + 16 + 32), 0)
        self.assertEqual((state(32), state(16), state(32)), (3, 0, 0xffffffff))
        self.assertEqual(state(2 * 32 + 6 + 512 * 16 + 32 + 1 + 2 * 32), 0)
        self.assertEqual((paths(3), paths(128), paths(4), paths(32)), (path, 0, 1 << path, 0))
        if cls in KITS:
            learned = KITS[cls][-1]
            bound = list(learned if bindings is None else bindings)
            if level >= 4:
                learned += (LEVEL_FOUR[cls],)
            if level >= 5:
                learned += (LEVEL_FIVE[cls][0],)
            if level >= 6:
                learned += LEVEL_SIX[cls]
            if level >= 7:
                learned += LEVEL_SEVEN[cls]
            if level >= 8:
                learned += LEVEL_EIGHT_TO_TEN[cls][:1 if level == 8 else 3 if level == 9 else 5]
            if level >= 12:
                learned += tuple(base for base, _ in LEVEL_TWELVE[cls])
            for slot, base in enumerate(bound):
                if base:
                    op, body = client.receive()
                    r = BitFields(body).read
                    self.assertEqual((op, r(64), r(64), r(18), r(9), r(32)),
                                     (0x111, ((learned.index(base) + (learned.index(base) >= 12)) << 48) | unit, 0, base, 4, slot))
            op, body = client.receive()
            r = BitFields(body).read
            self.assertEqual((op, r(64), r(64), r(18), r(9), r(32)),
                             (0x111, (12 << 48) | unit, 0, INNATES[cls][0], 4, 12))
            op, body = client.receive()
            r = BitFields(body).read
            self.assertEqual((op, r(32)), (0x1a0, len(learned)))
            for base in learned:
                self.assertEqual((r(18), r(4), r(3)), (base, 1, 0))
            if (cls == 3 and level >= 4) or (cls == 5 and level >= 5):
                op, body = client.receive()
                r = BitFields(body).read
                self.assertEqual((op, r(18), r(32)), (0x914, 44641 if cls == 3 else 48584, 2))
            if level >= 7 and cls in (2,5):
                op, body = client.receive()
                r = BitFields(body).read
                self.assertEqual((op, r(18), r(32)), (0x914, 34522 if cls == 2 else 48117, 2))
            if cls == 4 and level >= 9:
                op, body = client.receive()
                r = BitFields(body).read
                self.assertEqual((op, r(18), r(32)), (0x914, 29888, 2))
            if cls == 5 and level >= 12:
                op, body = client.receive()
                r = BitFields(body).read
                self.assertEqual((op, r(18), r(32)), (0x914, 38860, 2))
            op, body = client.receive()
            r = BitFields(body).read
            self.assertEqual((op, r(3), r(2), r(6), r(6)), (0x19d, 0, 1, 1, 8))
            for slot, base in enumerate(bound + [0] * (8 - len(bound))):
                self.assertEqual((r(4), r(9), r(32), r(32)), (4 if base else 0, 4 if base else 300, slot, base))
            self.assertEqual(client.receive(), (0x19f, b"\0"))
        return unit

    def assert_peer_appears(self, client, unit, record, position=START_POSITION, yaw=START_YAW,
                            sender_time=0, motion=(), health=1000):
        opcode, body = client.receive()
        self.assertEqual(opcode, 0x262)
        self.assertEqual(self.assert_unit_create(BitFields(body).read, record, position, yaw,
                                                 sender_time, motion, health), unit)
        self.assertEqual(client.receive(), (0x8b8, struct.pack("<IB", unit, record[7])))

    def assert_peer_moves(self, client, unit, clock, reset, commands):
        opcode, body = client.receive()
        self.assertEqual(opcode, 0x638)
        bits = BitFields(body)
        self.assertEqual((bits.read(32), bits.read(32), bits.read(1), bits.read(1), bits.read(5)),
                         (unit, clock, reset, 0, len(commands)))
        for kind, value, width in commands:
            self.assertEqual((bits.read(5), bits.read(width)), (kind, value))
        self.assertLess(bits.size - bits.offset, 8)

    def test_multiplayer_visibility(self):
        other, password = "observer@example.test", "observer password"
        self.create_account(other, password)
        with self.world_session() as a, self.world_session(other, password) as b:
            self.assertEqual(self.create(a, "Alpha Pilot", path=3)[0], 3)
            self.assertEqual(self.create(b, "Bravo Pilot", path=1, bones=[0x3f800000])[0], 3)
            alpha = self.roster(a)[0][0]
            bravo = self.roster(b)[0][0]
            aid = self.assert_arrival(a, alpha)
            bid = self.assert_arrival(b, bravo)
            self.assertEqual(a(0xf2, bytes(2), map_message=True), (0x61, b""))
            a.send(0x635, struct.pack("<I", aid), map_message=True)
            position, yaw = (31.25, -850.5, -550), 0.875
            velocity = (8, 0x1234, 49)
            commands = [(2, float_bits(*position), 97), (14, float_bits(yaw, 0, 0), 97), velocity]
            a.send(0x637, movement(*commands), map_message=True)
            # Fence Alpha's movement before Bravo finishes loading. Cancel keeps Alpha visible.
            self.assertEqual(a(0xbf, b"\x01", map_message=True)[0], 0x92)
            a.send(0xbf, b"\x00", map_message=True)
            self.assertEqual(b(0xf2, bytes(2), map_message=True), (0x61, b""))
            self.assert_peer_appears(b, aid, alpha, position, yaw, 1000, [velocity])
            self.assert_peer_appears(a, bid, bravo)

            # Bravo is visible but has not acknowledged movement control.
            b.send(0x637, movement((24, 8, 32)), map_message=True)
            b.send(0x635, struct.pack("<I", bid), map_message=True)
            b.send(0xf2, bytes(2), map_message=True)  # duplicate readiness
            walk = [(2, float_bits(32, -850, -551) | (1 << 96), 97), (11, 0x56, 49), (24, 1, 32)]
            # An unknown command discards its batch, and a nonfinite rotation
            # never reaches the viewer. Valid commands keep their blend bits.
            b.send(0x637, movement((24, 9, 32), (31, 0, 0)), map_message=True)
            invalid_turn = (14, float_bits(float("nan"), 0, 0), 97)
            b.send(0x637, movement(invalid_turn, *walk, clock=1300), map_message=True)
            self.assert_peer_moves(a, bid, 1300, True, [(0, 1500, 32), *walk])
            b.send(0x637, movement((24, 0, 32), clock=1100), map_message=True)  # older batch
            # A larger batch crosses the server's five-bit command count.
            turns = [(14, float_bits(-1.25, 0, 0), 97)] + [(24, i, 32) for i in range(31)]
            b.send(0x637, movement(*turns, clock=1400), map_message=True)
            all_commands = [(0, 1600, 32), *turns]
            self.assert_peer_moves(a, bid, 1400, False, all_commands[:31])
            self.assert_peer_moves(a, bid, 1400, False, [all_commands[0], *all_commands[31:]])
            stop = (10, 0, 1)
            a.send(0x637, movement(stop, clock=1500), map_message=True)
            self.assert_peer_moves(b, aid, 1500, True, [(0, 1700, 32), stop])

            self.assertEqual(b(0xbf, b"\x01", map_message=True)[0], 0x92)
            self.assertEqual(b(0xc0, map_message=True), (0x594, b"\x01"))
            self.assertEqual(a.receive(), (0x355, struct.pack("<IB", bid, 0)))
            self.roster(b, {bravo[0]: ((32, -850, -551), -1.25, 0)})
            new_bid = self.assert_arrival(b, bravo, position=(32, -850, -551), yaw=-1.25)
            self.assertNotEqual(bid, new_bid)
            self.assertEqual(b(0xf2, bytes(2), map_message=True), (0x61, b""))
            self.assert_peer_appears(a, new_bid, bravo, (32, -850, -551), -1.25)
            self.assert_peer_appears(b, aid, alpha, position, yaw, 1500, [stop])
            # Each direction has its own clock and first-relay reset after re-entry.
            b.send(0x635, struct.pack("<I", new_bid), map_message=True)
            with ThreadPoolExecutor(2) as pool:
                forwards = pool.submit(a.send, 0x637, movement(stop, clock=1600), map_message=True)
                backwards = pool.submit(b.send, 0x637, movement(stop, clock=20), map_message=True)
                forwards.result()
                backwards.result()
            self.assert_peer_moves(b, aid, 1600, True, [(0, 1800, 32), stop])
            self.assert_peer_moves(a, new_bid, 20, True, [(0, 220, 32), stop])
            b.peer.shutdown(socket.SHUT_RDWR)
            self.assertEqual(a.receive(), (0x355, struct.pack("<IB", new_bid, 0)))

    def test_distance_based_visibility(self):
        def move(client, position, clock):
            command = (2, float_bits(*position), 97)
            client.send(0x637, movement(command, clock=clock), map_message=True)
            return [(0, clock + 200, 32), command]

        def fence(client):
            # The reply follows any queued peer packets. Cancel keeps the unit in the world.
            self.assertEqual(client(0xbf, b"\x01", map_message=True), (0x92, bytes(285)))
            client.send(0xbf, b"\x00", map_message=True)

        other, password = "scout@example.test", "scout password"
        self.create_account(other, password)
        with self.world_session() as a, self.world_session(other, password) as b:
            self.assertEqual(self.create(a, "Alpha Scout")[0], 3)
            self.assertEqual(self.create(b, "Bravo Scout")[0], 3)
            alpha, bravo = self.roster(a)[0][0], self.roster(b)[0][0]
            aid = self.assert_arrival(a, alpha)
            self.assertEqual(a(0xf2, bytes(2), map_message=True), (0x61, b""))
            a.send(0x635, struct.pack("<I", aid), map_message=True)
            move(a, (0, 0, 0), 100)
            fence(a)

            bid = self.assert_arrival(b, bravo)
            self.assertEqual(b(0xf2, bytes(2), map_message=True), (0x61, b""))
            b.send(0x635, struct.pack("<I", bid), map_message=True)
            # Distant entry and a diagonal approach outside the entry sphere stay silent.
            move(b, (100, 0, 100), 200)
            fence(b)
            fence(a)

            move(b, (0, 0, 128), 300)
            self.assert_peer_appears(a, bid, bravo, (0, 0, 128), sender_time=300)
            self.assert_peer_appears(b, aid, alpha, (0, 0, 0), sender_time=100)
            commands = move(b, (0, 0, 160), 400)
            self.assert_peer_moves(a, bid, 400, True, commands)
            commands = move(b, (0, 0, 145), 500)
            self.assert_peer_moves(a, bid, 500, False, commands)

            def assert_pair_disappears():
                self.assertEqual(a.receive(), (0x355, struct.pack("<IB", bid, 0)))
                self.assertEqual(b.receive(), (0x355, struct.pack("<IB", aid, 0)))

            move(a, (0, 0, -16), 600)
            assert_pair_disappears()
            move(a, (0, 0, -10), 700)  # 155 units apart, still hidden
            fence(a)
            fence(b)

            move(a, (0, 0, 17), 800)
            self.assert_peer_appears(b, aid, alpha, (0, 0, 17), sender_time=800)
            self.assert_peer_appears(a, bid, bravo, (0, 0, 145), sender_time=500)
            commands = move(a, (0, 1, 17), 900)
            self.assert_peer_moves(b, aid, 900, True, commands)
            commands = move(b, (0, 1, 145), 1000)
            self.assert_peer_moves(a, bid, 1000, True, commands)

            move(b, (0, 1, 178), 1100)
            assert_pair_disappears()
            self.assertEqual(b(0xbf, b"\x01", map_message=True)[0], 0x92)
            self.assertEqual(b(0xc0, map_message=True), (0x594, b"\x01"))
            fence(a)  # Logging out while hidden sends no second removal.

    def test_persistent_creature_visibility(self):
        seed = (ROOT / "sql/local_rowsdower.sql").read_text()
        mysql(seed, self.database)
        mysql(seed, self.database)
        # Exercise visibility for a stationary spawn; the next test keeps wandering enabled.
        mysql("DELETE FROM creature_spawn_wander WHERE spawn_id=1", self.database)
        npc_position = (149.39694, -881.60797, -417.39142)
        nearby = (145, -882, -417)
        # Co-located spawns on another realm and in another world stay hidden.
        mysql("""INSERT INTO creature_spawn (template_id,realm,world,zone,x,y,z,yaw)
                 SELECT template_id,2,world,zone,x,y,z,yaw FROM creature_spawn WHERE id=1;
                 INSERT INTO creature_spawn (template_id,realm,world,zone,x,y,z,yaw)
                 SELECT template_id,realm,3461,zone,x,y,z,yaw FROM creature_spawn WHERE id=1;""",
              self.database)
        self.stop()
        self.start()

        def appeared(client, player_id):
            opcode, body = client.receive()
            self.assertEqual(opcode, 0x262)
            bits = BitFields(body)
            read = bits.read
            unit = read(32)
            self.assertNotIn(unit, (0, player_id))
            self.assertEqual((read(6), read(18), read(8)), (0, 27379, 0))
            self.assertEqual((read(8), read(5)), (0, 2))
            self.assertEqual((read(5), read(2), read(32)), (0, 0, 100))
            self.assertEqual((read(5), read(2), read(32)), (10, 0, 1))
            self.assertEqual((read(32), read(5)), (0, 2))
            self.assertEqual((read(5), read(96), read(1)), (2, float_bits(*npc_position), 0))
            self.assertEqual((read(5), read(96), read(1)), (14, float_bits(-1.5707963, 0, 0), 0))
            self.assertEqual((read(8+7+9+32), read(14), read(14)), (0, 368, 368))
            self.assertEqual((read(32+64+9+14), read(17), read(15)), (0, 21619, 0))
            self.assertLess(bits.size - bits.offset, 8)
            return unit

        def move(client, position, clock):
            cmd = (2, float_bits(*position), 97)
            client.send(0x637, movement(cmd, clock=clock), map_message=True)

        with self.world_session() as client:
            self.assertEqual(self.create(client, "Creature Scout")[0], 3)
            record, = self.roster(client)[0]
            player_id = self.assert_arrival(client, record)
            self.assertEqual(client(0xf2, bytes(2), map_message=True), (0x61, b""))
            client.send(0x635, struct.pack("<I", player_id), map_message=True)
            move(client, nearby, 100)
            npc_id = appeared(client, player_id)
            move(client, (299, -882, -417), 200)  # 150 units, remains visible
            move(client, (319, -882, -417), 300)
            self.assertEqual(client.receive(), (0x355, struct.pack("<IB", npc_id, 0)))
            move(client, (299, -882, -417), 400)  # still hidden
            self.assertEqual(client(0xbf, b"\x01", map_message=True)[0], 0x92)
            client.send(0xbf, b"\x00", map_message=True)
            move(client, nearby, 500)
            self.assertEqual(appeared(client, player_id), npc_id)
            self.assertEqual(client(0xbf, b"\x01", map_message=True)[0], 0x92)

        self.stop()
        self.start()
        with self.world_session() as client:
            player_id = self.assert_arrival(client, record, position=nearby)
            self.assertEqual(client(0xf2, bytes(2), map_message=True), (0x61, b""))
            appeared(client, player_id)
            self.assertEqual(client(0xbf, b"\x01", map_message=True)[0], 0x92)

    def test_rowsdower_wanders(self):
        mysql((ROOT / "sql/local_rowsdower.sql").read_text(), self.database)
        home_query = "SELECT x,y,z,yaw FROM creature_spawn WHERE id=1"
        saved = mysql(home_query, self.database)
        home = tuple(map(float, saved.split()[:3]))
        self.stop()
        self.start()

        def vector(bits):
            return struct.unpack("<3f", bits.read(96).to_bytes(12, "little"))

        def movement_header(client, npc):
            opcode, body = client.receive()
            self.assertEqual(opcode, 0x638)
            bits = BitFields(body)
            self.assertEqual(bits.read(32), npc)
            clock = bits.read(32)
            self.assertEqual((bits.read(1), bits.read(1), bits.read(5)), (0, 1, 4))
            self.assertEqual((bits.read(5), bits.read(32)), (0, clock))
            self.assertEqual(bits.read(5), 14)
            yaw, _, _ = vector(bits)
            self.assertEqual((bits.read(1), bits.read(5)), (0, 24))
            return bits, clock, yaw

        with self.world_session() as client:
            self.assertEqual(self.create(client, "Wander Scout")[0], 3)
            record, = self.roster(client)[0]
            player = self.assert_arrival(client, record)
            self.assertEqual(client(0xf2, bytes(2), map_message=True), (0x61, b""))
            client.send(0x635, struct.pack("<I", player), map_message=True)
            client.send(0x637, movement((2, float_bits(*home), 97)), map_message=True)
            opcode, body = client.receive()
            self.assertEqual(opcode, 0x262)
            npc = BitFields(body).read(32)
            self.assertNotEqual(npc, player)
            client.peer.settimeout(8)
            # The observer stands still for the entire walk and stop.
            bits, clock, yaw = movement_header(client, npc)
            self.assertEqual((bits.read(32), bits.read(5), bits.read(10)), (2, 3, 2))
            self.assertEqual(bits.read(32), clock)
            end = bits.read(32)
            start_pos, destination = vector(bits), vector(bits)
            self.assertEqual(bits.read(2+32+1), 0)
            for point in (start_pos, destination):
                self.assertAlmostEqual(point[1], home[1], places=3)
                self.assertLessEqual(math.dist(point, home), 5.001)
            distance = math.dist(start_pos, destination)
            self.assertGreater(distance, 0)
            self.assertAlmostEqual(end - clock, distance * 500, delta=2)
            self.assertAlmostEqual(yaw, math.atan2(start_pos[0]-destination[0],
                                                   start_pos[2]-destination[2]), places=3)
            bits, stopped, _ = movement_header(client, npc)
            self.assertGreaterEqual(stopped, end)
            self.assertEqual((bits.read(32), bits.read(5)), (0, 2))
            self.assertEqual(vector(bits), destination)
            self.assertEqual(bits.read(1), 0)
            bits, resumed, _ = movement_header(client, npc)
            self.assertGreaterEqual(resumed - stopped, 1500)
            self.assertEqual(bits.read(32), 2)
        self.assertEqual(mysql(home_query, self.database), saved)

    def assert_chat_accepted(self, client, slot, name, unit, realm=REALM_NAME):
        op, body = client.receive()
        self.assertEqual(op, 0x1c2)
        self.check_chat_ack(body, slot, name, unit, realm)

    def check_chat_ack(self, body, slot, name, unit, realm):
        b = BitFields(body)
        self.assertEqual((b.read(16), b.read(6)), (slot, 0))
        self.assertEqual((b.read_wide(), b.read_wide()), (name, realm))
        self.assertEqual((b.read(32), b.read(8)), (unit, 0))
        self.assertLess(b.size - b.offset, 8)

    def assert_chat_received(self, client, text, speaker, unit, channel=4):
        op, body = client.receive()
        self.assertEqual(op, 0x1c8)
        b = BitFields(body)
        self.assertEqual((b.read(14), b.read(64), b.read(3)), (channel, 0, 0))
        self.assertEqual((b.read(14), b.read(64), b.read_wide()), (1, speaker[0], speaker[1]))
        self.assertEqual((b.read_wide(), b.read(3), b.read_wide()), ("", 0, text))
        self.assertEqual((b.read(22), b.read(32), b.read(8)), (0, unit, 0))
        self.assertLess(b.size - b.offset, 8)

    def gm_command(self, client, record, unit, text):
        send_say(client, 1, text)
        frames = {}
        accepted = False
        for _ in range(32):
            op, body = client.receive()
            if op == 0x1c2:
                self.check_chat_ack(body, 1, record[1], unit, REALM_NAME)
                accepted = True
                continue
            if op == 0x1c8:
                self.assertTrue(accepted)
                b = BitFields(body)
                self.assertEqual((b.read(14), b.read(64), b.read(3), b.read(14), b.read(64)),
                                 (2, 0, 0, 1, 0))
                self.assertEqual((b.read_wide(), b.read_wide(), b.read(3)), ("", "", 0))
                return b.read_wide(), frames
            frames[op] = body
        self.fail("No private command reply")

    def test_gm_commands(self):
        mysql((ROOT / "sql/local_practice_bot.sql").read_text(), self.database)
        x, y, z = START_POSITION
        mysql(f"UPDATE creature_spawn SET x={x},y={y},z={z} WHERE id=3", self.database)
        self.stop()
        self.start()

        def role(option):
            subprocess.run([AUTH, option, ACCOUNT.upper()], check=True, capture_output=True,
                           env={**os.environ, "WILDSTAR_DB_NAME": self.database})

        with self.world_session() as client:
            status, char_id = self.create(client, "Command Pilot", creation_id=471)
            self.assertEqual(status, 3)
            record, = self.roster(client)[0]
            unit = self.assert_arrival(client, record)
            self.assertEqual(client(0xf2, bytes(2), map_message=True)[0], 0x61)
            op, body = client.receive()
            self.assertEqual(op, 0x262)
            npc = BitFields(body).read(32)

            def command(text):
                return self.gm_command(client, record, unit, text)

            self.assertEqual(command(".access whoami")[0], "Role: player.")
            self.assertNotIn(".kill", command(".help")[0])
            self.assertIn("permission", command(".kill self")[0])
            role("--grant-gm")
            self.assertIn("GM", command(".access whoami")[0])
            self.assertIn(".modify level", command(".help")[0])
            self.assertIn(f"Unit {unit}, instance 0, world 3460", command(".where")[0])
            self.assertIn("Select", command(".npc info")[0])
            client.send(0x185, struct.pack("<I", npc), map_message=True)
            self.assertIn(f"Unit {npc}, spawn 3, creature 39994", command(".npc info")[0])
            self.assertIn(f"Unit {npc},", command(".gps")[0])
            self.assertIn("Usage", command(".modify level 51")[0])
            self.assertIn("Usage", command(".modify level -1")[0])
            reply, frames = command(".modify level 7")
            self.assertIn("updated", reply)
            self.assertEqual(struct.unpack_from("<I", frames[0x1ac])[0], 8920)
            level = BitFields(frames[0x938]).read
            self.assertEqual((level(32), level(5), level(32)), (unit, 10, 7))
            self.assertEqual(BitFields(frames[0x1a0]).read(32), 10)
            self.assertEqual(mysql(f"SELECT total_xp FROM character_experience WHERE character_id={char_id}",
                                   self.database).strip(), "8920")
            self.assertIn("Already", command(".modify level 7")[0])
            self.bind(client, [*KITS[5][-1], LEVEL_FOUR[5], LEVEL_FIVE[5][0], LEVEL_SEVEN[5][0]])
            self.until(client, 0x19d)
            self.assertIn("roster", command(".modify level 1")[0])
            self.assertEqual(client.receive(), (0x594, b"\x01"))
            record, = self.roster(client)[0]
            self.assertEqual(record[6], 1)
            saved = mysql(f"SELECT HEX(slots) FROM character_action_set WHERE character_id={char_id}", self.database)
            self.assertEqual(struct.unpack("<8I", bytes.fromhex(saved)), (*KITS[5][-1], 0, 0, 0, 0, 0))
            unit = self.assert_arrival(client, record, xp=0)
            self.assertEqual(client(0xf2, bytes(2), map_message=True)[0], 0x61)
            self.assertEqual(client.receive()[0], 0x262)
            client.send(0x185, struct.pack("<I", npc), map_message=True)
            self.assertIn("killed", command(".kill")[0])
            self.assertIn("0/150, corpse", command(".npc info")[0])
            self.assertIn("Select a player", command(".revive")[0])

            self.assertIn("Player killed", command(".kill self")[0])
            death_count = f"SELECT COUNT(*) FROM character_deaths WHERE character_id={char_id}"
            self.assertEqual(mysql(death_count, self.database).strip(), "1")
            self.assertIn("revived", command(".revive self")[0])
            self.assertEqual(mysql(death_count, self.database).strip(), "0")
            role("--revoke-gm")
            self.assertIn("permission", command(".kill self")[0])

    def test_public_spawn_edits(self):
        # The worker is already running with no spawns. The template ID differs
        # from Creature2's ID, and there is no existing creature to clone.
        mysql("INSERT INTO creature_template VALUES (500,27379,21619,368,1,100)", self.database)
        self.create_account("observer@example.test", PASSWORD)
        with self.world_session() as gm, self.world_session("observer@example.test", PASSWORD) as observer:
            self.create(gm, "Spawn Editor")
            self.create(observer, "Nearby Pilot")
            record = self.roster(gm)[0][0]
            other = self.roster(observer)[0][0]
            me, peer = self.assert_arrival(gm, record), self.assert_arrival(observer, other)
            self.assertEqual(gm(0xf2, struct.pack("<H", 5966), map_message=True)[0], 0x61)
            self.assertEqual(observer(0xf2, struct.pack("<H", 5966), map_message=True)[0], 0x61)
            self.assert_peer_appears(gm, peer, other)
            self.assert_peer_appears(observer, me, record)

            def command(text):
                return self.gm_command(gm, record, me, text)

            self.assertIn("permission", command(".npc spawn 500")[0])
            subprocess.run([AUTH, "--grant-gm", ACCOUNT], check=True, capture_output=True,
                           env={**os.environ, "WILDSTAR_DB_NAME": self.database})
            self.assertIn("Unknown creature template", command(".npc spawn 27379")[0])
            self.assertIn("Select", command(".npc move")[0])
            self.assertIn("Usage", command(".npc spawn 4294967296")[0])
            for radius in ("-1", "nan", "10000", "1.234"):
                self.assertIn("Radius", command(".npc wander " + radius)[0])

            reply, frames = command(".npc spawn 500")
            saved = int(mysql("SELECT id FROM creature_spawn", self.database))
            unit = BitFields(frames[0x262]).read(32)
            self.assertIn(f"spawn {saved}, unit {unit}", reply)
            self.assertEqual(observer.receive(), (0x262, frames[0x262]))
            gm.send(0x185, struct.pack("<I", unit), map_message=True)
            self.assertIn("template 500", command(".npc info")[0])

            home = (40., -855., -550.)
            gm.send(0x635, struct.pack("<I", me), map_message=True)
            gm.send(0x637, movement((2, float_bits(*home), 97)), map_message=True)
            self.assertEqual(observer.receive()[0], 0x638)
            reply, frames = command(".npc move")
            self.assertIn(f"Moved spawn {saved}", reply)
            self.assertEqual(observer.receive(), (0x638, frames[0x638]))
            self.assertIn("XYZ (40.000, -855.000, -550.000)", command(".gps")[0])
            self.assertEqual(tuple(map(float, mysql(
                "SELECT x,y,z,world,zone FROM creature_spawn", self.database).split())), (*home, 3460, 5966))
            self.assertIn("3.25", command(".npc wander 3.25")[0])
            self.assertEqual(struct.unpack_from("<I", self.until(gm, 0x638))[0], unit)
            self.assertEqual(struct.unpack_from("<I", self.until(observer, 0x638))[0], unit)
            reply, frames = command(".npc wander 0")
            self.assertIn("0.00", reply)
            self.assertEqual(observer.receive(), (0x638, frames[0x638]))
            self.assertEqual(mysql("SELECT COUNT(*) FROM creature_spawn_wander", self.database).strip(), "0")
            self.assertIn("2.50", command(".npc wander 2.50")[0])

        if os.environ.get("WILDSTAR_TEST_STANDALONE"):
            self.stop()
            self.start()
        else:
            self.worker_process.kill()
            self.worker_process.communicate(timeout=5)
            self.processes.remove(self.worker_process)
            self.start_worker()
        with self.world_session() as gm:
            me = self.assert_arrival(gm, record, position=home)
            self.assertEqual(gm(0xf2, struct.pack("<H", 5966), map_message=True)[0], 0x61)
            unit = BitFields(self.until(gm, 0x262)).read(32)
            gm.send(0x185, struct.pack("<I", unit), map_message=True)
            info = self.gm_command(gm, record, me, ".npc info")[0]
            self.assertIn(f"spawn {saved}, creature 27379", info)
            self.assertIn("home (40.000, -855.000, -550.000), wander 2.50", info)
            self.assertEqual(struct.unpack_from("<I", self.until(gm, 0x638))[0], unit)

    def test_gm_selected_player(self):
        other, password = "observer@example.test", "observer password"
        self.create_account(other, password)
        subprocess.run([AUTH, "--grant-gm", ACCOUNT], check=True, capture_output=True,
                       env={**os.environ, "WILDSTAR_DB_NAME": self.database})
        with self.world_session() as gm, self.world_session(other, password) as player:
            self.create(gm, "Realm Guide")
            self.create(player, "Sector Pilot")
            guide, pilot = self.roster(gm)[0][0], self.roster(player)[0][0]
            aid, bid = self.assert_arrival(gm, guide), self.assert_arrival(player, pilot)
            self.assertEqual(gm(0xf2, bytes(2), map_message=True)[0], 0x61)
            self.assertEqual(player(0xf2, bytes(2), map_message=True)[0], 0x61)
            self.assert_peer_appears(player, aid, guide)
            self.assert_peer_appears(gm, bid, pilot)
            gm.send(0x185, struct.pack("<I", bid), map_message=True)
            send_say(gm, 1, ".kill")
            self.assert_chat_accepted(gm, 1, guide[1], aid)
            for _ in range(3):  # health, death state, pose
                self.assertNotEqual(gm.receive()[0], 0x1c8)
            self.assert_chat_received(gm, "Player killed.", (0, ""), 0, channel=2)
            query = "SELECT character_id FROM character_deaths"
            self.assertEqual(mysql(query, self.database).strip(), str(pilot[0]))
            # A regular player's next message synchronizes its stream. No GM command or
            # private reply may have been broadcast to it between the death frames.
            send_say(player, 1, ".access whoami")
            while True:
                op, _ = player.receive()
                if op == 0x1c2:
                    break
                self.assertNotEqual(op, 0x1c8)
            self.assert_chat_received(player, "Role: player.", (0, ""), 0, channel=2)
            send_say(gm, 2, ".revive")
            self.assert_chat_accepted(gm, 2, guide[1], aid)
            self.assertEqual(gm.receive()[0], 0x638)  # Holocrypt pose
            self.assertEqual(gm.receive(), (0x937, struct.pack("<IIB", bid, 1000, 0)))
            self.assertEqual(gm.receive()[0], 0x88c)
            self.assert_chat_received(gm, "Player revived.", (0, ""), 0, channel=2)
            self.assertEqual(mysql(query, self.database).strip(), "")

    def test_local_say(self):
        def ready(client, unit):
            self.assertEqual(client(0xf2, bytes(2), map_message=True), (0x61, b""))
            client.send(0x635, struct.pack("<I", unit), map_message=True)

        def move(client, xyz, clock):
            client.send(0x637, movement((2, float_bits(*xyz), 97), clock=clock), map_message=True)

        password = "chat test password"
        self.create_account("bravo@example.test", password)
        self.create_account("charlie@example.test", password)
        with (self.world_session() as a, self.world_session("bravo@example.test", password) as b,
              self.world_session("charlie@example.test", password) as c):
            send_say(a, 1, "from the roster")
            for client, name in [(a, "Alpha Pilot"), (b, "Bravo Pilot"), (c, "Charlie Pilot")]:
                self.assertEqual(self.create(client, name)[0], 3)
            alpha, bravo, charlie = (self.roster(client)[0][0] for client in (a, b, c))
            aid, bid, cid = (self.assert_arrival(client, record)
                             for client, record in [(a, alpha), (b, bravo), (c, charlie)])
            ready(a, aid)
            send_say(a, 2, "Anyone here?")  # both other clients are still loading
            self.assert_chat_accepted(a, 2, alpha[1], aid)
            move(a, (0, 0, 0), 100)
            send_say(a, 3, "At the origin")
            self.assert_chat_accepted(a, 3, alpha[1], aid)

            send_say(b, 4, "still loading")
            ready(b, bid)
            move(b, (0, 0, 155), 100)
            send_say(b, 5, "At the boundary")
            self.assert_chat_accepted(b, 5, bravo[1], bid)
            self.assert_chat_received(a, "At the boundary", bravo, bid)
            ready(c, cid)
            move(c, (0, 0, -155), 100)
            send_say(c, 6, "Other side")
            self.assert_chat_accepted(c, 6, charlie[1], cid)
            self.assert_chat_received(a, "Other side", charlie, cid)

            # Both listeners hear Alpha even though neither has entered visual range.
            send_say(a, 7, "other channel", channel=5)
            send_say(a, 7, "custom channel", channel_id=1)
            send_say(a, 7, "wrong tag", tag=3)
            for invalid in ("", "   ", "two\nlines", "a" * 498 + "🚀"):
                send_say(a, 7, invalid)
            line = "Å" * 497 + "🚀"  # 499 UTF-16 code units
            send_say(a, 0xbeef, line)
            self.assert_chat_accepted(a, 0xbeef, alpha[1], aid)
            self.assert_chat_received(b, line, alpha, aid)
            self.assert_chat_received(c, line, alpha, aid)

            move(c, (1, 0, -155), 200)  # just outside the 3D sphere
            send_say(c, 8, "Out of earshot")
            self.assert_chat_accepted(c, 8, charlie[1], cid)
            send_say(a, 9, "Still there?")
            self.assert_chat_accepted(a, 9, alpha[1], aid)
            self.assert_chat_received(b, "Still there?", alpha, aid)
            move(c, (0, 0, 0), 300)
            self.assert_peer_appears(c, aid, alpha, (0, 0, 0), sender_time=100)
            self.assert_peer_appears(a, cid, charlie, (0, 0, 0), sender_time=300)
            send_say(c, 10, "Back in range")
            self.assert_chat_accepted(c, 10, charlie[1], cid)
            self.assert_chat_received(a, "Back in range", charlie, cid)
            self.assert_chat_received(b, "Back in range", charlie, cid)
            self.assertEqual(c(0xbf, b"\x01", map_message=True)[0], 0x92)
            self.assertEqual(c(0xc0, map_message=True), (0x594, b"\x01"))
            self.assertEqual(a.receive(), (0x355, struct.pack("<IB", cid, 0)))
            send_say(c, 11, "back at roster")
            send_say(b, 11, "Still here")
            self.assert_chat_accepted(b, 11, bravo[1], bid)
            self.assert_chat_received(a, "Still here", bravo, bid)
            self.roster(c, {charlie[0]: ((0, 0, 0), START_YAW, 0)})

    def assert_party_profile(self, b, record):
        char_id, name, sex, race, cls, faction, level, path, bones = record
        self.assertEqual(b.read_wide(), name)
        self.assertEqual([b.read(w) for w in (14, 14, 14, 2, 7, 7, 3)],
                         [faction, race, cls, sex, level, level, path])
        b.read(17 + 16 + 5 * 24 + 78 + 32 + 12 * 16)
        self.assertEqual(b.read(14), 1)
        b.read(15)
        self.assertEqual((b.read(32), b.read(32), b.read(1)), (3460, 1, 1))
        self.assertEqual(b.read(96), 0)

    def party_invite(self, sender, target, members, target_name):
        sender.send(0x416, wide(target_name) + wide(""))
        op, body = target.receive()
        self.assertEqual(op, 0x41f)
        bits = BitFields(body)
        group = bits.read(64)
        self.assertGreater(group, 0)
        self.assertEqual((bits.read(64), bits.read(32)), (0, len(members)))
        for record in members:
            self.assert_party_profile(bits, record)
        self.assertLess(bits.size - bits.offset, 8)
        self.assert_invite_result(sender, group, target_name, 0)
        return group

    def assert_invite_result(self, client, group, name, result):
        op, body = client.receive()
        self.assertEqual(op, 0x41d)
        b = BitFields(body)
        self.assertEqual((b.read(64), b.read_wide(), b.read(5)), (group, name, result))

    def assert_party_roster(self, client, group, me, records):
        op, body = client.receive()
        self.assertEqual(op, 0x427)
        b = BitFields(body)
        self.assertEqual((b.read(14), b.read(64), b.read(64)), (1, me[0], group))
        self.assertEqual((b.read(32), b.read(32), b.read(32)), (1, len(records), 5))
        b.read(12)
        for i, record in enumerate(records, 1):
            self.assertEqual((b.read(14), b.read(64)), (1, record[0]))
            self.assertEqual(b.read(32), 2 if i == 1 else 0)
            self.assert_party_profile(b, record)
            self.assertEqual(b.read(32), i)
        self.assertEqual((b.read(14), b.read(64), b.read(14), b.read(32)), (1, records[0][0], 1, 0))
        self.assertLess(b.size - b.offset, 8)

    def assert_associations(self, client, group, units):
        frames = [client.receive() for _ in units]
        self.assertCountEqual(frames, [(0x936, struct.pack("<IQ", u, group)) for u in units])

    def test_party_invite_roster_and_leave(self):
        self.create_account("bravo@example.test", PASSWORD)
        with self.world_session() as a, self.world_session("bravo@example.test", PASSWORD) as b:
            self.create(a, "Alpha Pilot")
            self.create(b, "Bravo Pilot")
            alpha, = self.roster(a)[0]
            bravo, = self.roster(b)[0]
            aid = self.assert_arrival(a, alpha)
            bid = self.assert_arrival(b, bravo)
            for client in (a, b):
                self.assertEqual(client(0xf2, bytes(2), map_message=True), (0x61, b""))
            self.assert_peer_appears(a, bid, bravo)
            self.assert_peer_appears(b, aid, alpha)
            a.send(0x416, wide("Unknown Pilot") + wide(""))
            self.assert_invite_result(a, 0, "Unknown Pilot", 5)
            group = self.party_invite(a, b, [alpha], bravo[1])
            b.send(0x41a, struct.pack("<QB4x", group, 0), map_message=True)
            self.assert_invite_result(a, group, bravo[1], 1)
            new_group = self.party_invite(a, b, [alpha], bravo[1])
            self.assertNotEqual(group, new_group)
            b.send(0x41a, struct.pack("<QB4x", group, 1))  # stale response
            b.send(0x41a, struct.pack("<QB4x", new_group, 1))
            self.assert_invite_result(a, new_group, bravo[1], 2)
            for client, me in ((a, alpha), (b, bravo)):
                self.assert_party_roster(client, new_group, me, [alpha, bravo])
                self.assert_associations(client, new_group, [aid, bid])
            b.send(0x42b, struct.pack("<QB", new_group, 0))
            for client, reason in ((b, 3), (a, 4)):
                self.assertEqual(client.receive(), (0x42d, struct.pack("<QB", new_group, reason)))
                self.assert_associations(client, 0, [aid, bid])

    def test_realm_whisper(self):
        def fails(client, slot, name, **options):
            send_whisper(client, slot, name, "Private message", **options)
            op, body = client.receive()
            self.assertEqual(op, 0x1d9)
            bits = BitFields(body)
            self.assertEqual((bits.read_wide(), bits.read(1), bits.read(16)),
                             (name, options.get("account", False), slot))
            self.assertLess(bits.size - bits.offset, 8)

        def ready(client):
            self.assertEqual(client(0xf2, bytes(2), map_message=True), (0x61, b""))

        password = "whisper test password"
        self.create_account("bravo@example.test", password)
        self.create_account("observer@example.test", password)
        with (self.world_session() as a, self.world_session("bravo@example.test", password) as b,
              self.world_session("observer@example.test", password) as observer):
            send_whisper(a, 1, "Bravo Pilöt", "from roster")
            for client, name in [(a, "Alpha Pilot"), (b, "Bravo Pilöt"), (b, "Bravo Scout"),
                                 (observer, "Nearby Observer")]:
                self.assertEqual(self.create(client, name)[0], 3)
            alpha, = self.roster(a)[0]
            bravo, scout = self.roster(b)[0]
            witness, = self.roster(observer)[0]
            # Two saved destinations exercise both cross-world and distant same-world chat.
            far = (5000, 2000, -1000)
            mysql(f"INSERT INTO character_locations (character_id,world,zone,x,y,z,yaw) VALUES "
                  f"({bravo[0]},42,0,5000,2000,-1000,0),({scout[0]},3460,0,5000,2000,-1000,0)",
                  self.database)
            aid = self.assert_arrival(a, alpha)
            ready(a)
            oid = self.assert_arrival(observer, witness)
            ready(observer)
            self.assert_peer_appears(a, oid, witness)
            self.assert_peer_appears(observer, aid, alpha)

            bid = self.assert_arrival(b, bravo, world=42, position=far, yaw=0)
            send_whisper(b, 2, alpha[1], "from loading")
            fails(a, 3, bravo[1])
            ready(b)
            fails(a, 4, "Unknown Pilot")
            fails(a, 5, bravo[1], realm="Another Realm")
            fails(a, 6, bravo[1], account=True)
            fails(a, 7, alpha[1])
            send_whisper(a, 8, bravo[1], "wrong tag", tag=3)
            send_whisper(a, 8, bravo[1], "a" * 498 + "🚀")
            line = "Å" * 497 + "🚀"
            send_whisper(a, 0xbeef, "BRAVO PILÖT", line, realm=REALM_NAME.lower())
            self.assert_chat_accepted(a, 0xbeef, bravo[1], aid, realm="")
            self.assert_chat_received(b, line, alpha, aid, channel=6)
            send_whisper(b, 9, alpha[1], "Heard you")
            self.assert_chat_accepted(b, 9, alpha[1], bid, realm="")
            self.assert_chat_received(a, "Heard you", bravo, bid, channel=6)

            self.assertEqual(b(0xbf, b"\x01", map_message=True)[0], 0x92)
            self.assertEqual(b(0xc0, map_message=True), (0x594, b"\x01"))
            sid = self.assert_arrival(b, scout, position=far, yaw=0)
            ready(b)
            fails(a, 10, bravo[1])
            send_whisper(a, 11, scout[1], "Hello Scout")
            self.assert_chat_accepted(a, 11, scout[1], aid, realm="")
            self.assert_chat_received(b, "Hello Scout", alpha, aid, channel=6)
            b.peer.shutdown(socket.SHUT_WR)
            self.assertEqual(b.stream.read(1), b"")
            fails(a, 12, scout[1])
            # The observer shared Alpha's spawn. Its next frame must be its own reply.
            fails(observer, 13, scout[1])
            with self.world_session("bravo@example.test", password) as reconnected:
                new_sid = self.assert_arrival(reconnected, scout, position=far, yaw=0)
                self.assertNotEqual(sid, new_sid)
                ready(reconnected)
                send_whisper(reconnected, 14, alpha[1], "Back online")
                self.assert_chat_accepted(reconnected, 14, alpha[1], new_sid, realm="")
                self.assert_chat_received(a, "Back online", scout, new_sid, channel=6)

    def test_six_level_one_kits(self):
        # Use the built-in build-16042 templates on both factions.
        templates = {1: 467, 2: 479, 3: 469, 4: 484, 5: 471, 7: 486}
        mysql((ROOT / "sql/local_training_target.sql").read_text(), self.database)
        x, y, z = START_POSITION
        mysql(f"UPDATE creature_spawn SET x={x-3*math.sin(START_YAW)},y={y},z={z-3*math.cos(START_YAW)},yaw={START_YAW} WHERE id=2;"
              "UPDATE creature_template SET health=5000 WHERE id=75108", self.database)
        self.stop()
        self.start()
        role_names = {1: "Warrior", 2: "Engineer", 3: "Esper", 4: "Medic", 5: "Stalker", 7: "Spellslinger"}
        spells = {1: (32078,58524,58591), 2: (42276,41276,41438), 3: (32893,32809,32812),
                  4: (58832,29874,42352), 5: (38765,38779,38791), 7: (43468,34718,34355)}
        damage = {1: (8, 14, 5), 2: (12, 8, 10), 3: (18, 14, 9), 4: (5, 14, 9),
                  5: (25, 35, 3), 7: (6, 13, 0)}
        power_after = {(1, 0): 180, (2, 0): 15, (2, 1): 7, (3, 0): 1,
                       (3, 1): 0, (4, 0): 3, (4, 1): 2, (5, 1): 65}

        def ready(client):
            self.assertEqual(client(0xf2, struct.pack("<H", 5966), map_message=True), (0x61, b""))
            op, body = client.receive()
            self.assertEqual(op, 0x262)
            return struct.unpack_from("<I", body)[0]

        def submit(client, bases):
            bits = BitFields()
            bits.write(12, 4)
            for base in [*bases, *([0] * (12-len(bases)))]: bits.write(base, 32)
            bits.write(0, 15)
            client.send(0xb1, bits.bytes(), map_message=True)

        for cls, name in role_names.items():
            with self.subTest(role=name):
                account = f"{name}@example.test"
                self.create_account(account, PASSWORD)
                bases = KITS[cls][-1]
                bound = [bases[2], bases[0], bases[1]]
                with self.world_session(account) as client:
                    result, character = self.create(client, name + " Pilot", creation_id=templates[cls])
                    self.assertEqual(result, 3)
                    record, = self.roster(client)[0]
                    self.assertEqual((record[0], record[4], record[6]), (character, cls, 1))
                    self.assert_arrival(client, record)
                    ready(client)
                    submit(client, [KITS[1 if cls != 1 else 2][-1][0]])
                    op, body = client.receive()
                    r = BitFields(body).read
                    self.assertEqual((op, r(3), r(2), r(6)), (0x19d, 0, 1, 3))
                    submit(client, bound)
                    self.assertEqual([client.receive()[0] for _ in range(8)],
                                     [0xb2] + [0x148]*3 + [0x111]*3 + [0x19d])
                with self.world_session(account) as client:
                    me = self.assert_arrival(client, record, bindings=bound)
                    target = ready(client)
                    client.peer.settimeout(7)
                    cc_id = None
                    # Engineer gains 15 volatility and can afford one 8-point pulse.
                    # Medic spends first, then rebuilds an actuator with Discharge.
                    order = (1,0,2) if cls == 4 else (0,1,2)
                    for index in order:
                        slot = bound.index(bases[index])
                        client.send(0x9a, struct.pack("<IHIB", index+1, slot, target, 1), map_message=True)
                        hits, resources, starts, finished = [], [], [], False
                        while not finished:
                            op, body = client.receive()
                            r = BitFields(body).read
                            if op == 0x7ff:
                                cast = r(32)
                                starts.append(r(18))
                                if cls == 7 and index == 1:
                                    # Release the matching charged cast from its rebound slot.
                                    client.send(0x4db, struct.pack("<HIB", slot, me, 0), map_message=True)
                            elif op == 0x247:
                                self.assertEqual(r(6), 3)
                                hits.append(r(32))
                            elif op == 0x935:
                                self.assertEqual((r(32), r(5)), (me, KITS[cls][3]))
                                resources.append(struct.unpack("<f", r(32).to_bytes(4, "little"))[0])
                            elif op == 0x87f:
                                self.assertEqual((r(32), r(5)), (target, 8 if cls in (1, 3) else 0))
                                cc_id = r(32)
                            elif op == 0x7fe:
                                finished = True
                            else:
                                self.assertIn(op, (0x7fd, 0x7f4, 0x937, 0x804, 0x814, 0x816, 0x817))
                        self.assertEqual(starts, [spells[cls][index]])
                        if cls == 7 and index == 2:
                            # Gate has no damage. It sends authoritative movement and persists it.
                            seen = []
                            while 0x636 not in seen:
                                op, body = client.receive()
                                if op == 0x87f:
                                    r = BitFields(body).read
                                    self.assertEqual((r(32), r(5)), (target, 0))
                                    cc_id = r(32)
                                seen.append(op)
                            pos = mysql(f"SELECT x,z FROM character_locations WHERE character_id={character}", self.database)
                            expected = (x-20*math.sin(START_YAW), z-20*math.cos(START_YAW))
                            for actual, want in zip(map(float, pos.split()), expected):
                                self.assertAlmostEqual(actual, want, places=2)
                        else:
                            expected_pulses = {(4,0):3, (5,2):4, (7,0):4}.get((cls,index), 1)
                            self.assertEqual(hits, [damage[cls][index]] * expected_pulses)
                        if (cls, index) in power_after:
                            expected = power_after[cls, index]
                            while expected not in resources:
                                op, body = client.receive()
                                if op == 0x935:
                                    r = BitFields(body).read
                                    self.assertEqual((r(32), r(5)), (me, KITS[cls][3]))
                                    resources.append(struct.unpack("<f", r(32).to_bytes(4, "little"))[0])
                                else:
                                    self.assertEqual(op, 0x804)
                        if index != order[-1]: time.sleep(1.35)

                    while True:
                        op, body = client.receive()
                        if op == 0x87f:
                            r = BitFields(body).read
                            self.assertEqual((r(32), r(5)), (target, 8 if cls in (1, 3) else 0))
                            cc_id = r(32)
                        elif op == 0x880:
                            r = BitFields(body).read
                            self.assertEqual((r(32), r(5), r(32), r(32), r(1)),
                                             (target, 8 if cls in (1, 3) else 0, cast, cc_id, 1))
                            break
                        else:
                            self.assertIn(op, (0x804, 0x935, 0x937))

    def test_native_innates(self):
        templates = {1: 467, 2: 479, 3: 469, 4: 484, 5: 471, 7: 486}
        cooldown_ms = {1: 60000, 2: 60000, 3: 30000, 4: 30000, 5: 25000, 7: 500}
        mysql((ROOT / "sql/local_training_target.sql").read_text(), self.database)
        x, y, z = START_POSITION
        mysql(f"UPDATE creature_spawn SET x={x-3*math.sin(START_YAW)},y={y},z={z-3*math.cos(START_YAW)} WHERE id=2", self.database)
        self.stop()
        self.start()

        def wait_for(opcode):
            for _ in range(80):
                op, body = client.receive()
                if op == opcode:
                    return BitFields(body).read
                self.assertNotEqual(op, 0x7fc, f"unexpected cast failure: {body.hex()}")
            self.fail(f"missing opcode {opcode:x}")

        def cast(slot, sequence):
            client.send(0x9a, struct.pack("<IHIB", sequence, slot, target, 1), map_message=True)

        def power(expected):
            r = wait_for(0x935)
            self.assertEqual((r(32), r(5), r(32)), (me, KITS[cls][3], float_bits(expected)))

        for cls, (_base, spell) in INNATES.items():
            with self.subTest(cls=cls):
                account = f"innate{cls}@example.test"
                self.create_account(account, PASSWORD)
                with self.world_session(account) as client:
                    result, _ = self.create(client, "Innate " + ("One","Two","Three","Four","Five","Six","Seven")[cls-1],
                                            creation_id=templates[cls])
                    self.assertEqual(result, 3)
                    record, = self.roster(client)[0]
                    me = self.assert_arrival(client, record)
                    self.assertEqual(client(0xf2, struct.pack("<H", 5966), map_message=True), (0x61, b""))
                    target = wait_for(0x262)(32)
                    self.assertEqual(client(0x16f, b"\x02", map_message=True), (0x19f, b"\0"))
                    if cls == 3:
                        cast(12, 1)
                        r = wait_for(0x7fc)
                        self.assertEqual((r(32), r(18), r(9)), (1, spell, 0x3c))
                        cast(0, 2)
                        power(1)
                        self.assertTrue(client.combat[me])
                    elif cls == 4:
                        cast(1, 2)
                        power(2)

                    cast(12, 3)
                    self.assertEqual(wait_for(0x7fd)(32), 3)
                    seen_buff = seen_cooldown = False
                    while not (seen_buff and seen_cooldown):
                        op, body = client.receive()
                        self.assertNotEqual(op, 0x7fc)
                        r = BitFields(body).read
                        if op == 0x804:
                            self.assertEqual((r(3), r(18), r(32), r(32)), (1, spell, spell, cooldown_ms[cls]))
                            seen_cooldown = True
                        elif op == 0x80f:
                            self.assertEqual(r(32), 1)
                            self.assertGreater(r(32), 0)
                            self.assertEqual(r(32), me)
                            seen_buff = True

                    cast(12, 4)
                    # Energize may have replenished the actuators in this interval.
                    if cls == 4:
                        power(4)
                    r = wait_for(0x7fc)
                    self.assertEqual((r(32), r(18), r(9)), (4, spell, 15))
                    if cls == 2:
                        power(10)
                    elif cls == 3:
                        power(2)
                    elif cls in (1, 5, 7):
                        cast(0, 5)
                        if cls == 7:
                            power(75)
                        if cls == 5:
                            r = wait_for(0x8f5)
                            self.assertEqual((r(32), r(1)), (me, 0))
                        r = wait_for(0x247)
                        self.assertEqual((r(6), r(32)), (3, {1: 9, 5: 25, 7: 14}[cls]))

    def until(self, client, opcode):
        for _ in range(120):
            op, body = client.receive()
            if op == opcode:
                return body
            self.assertNotEqual(op, 0x7fc, f"cast failed: {body.hex()}")
        self.fail(f"missing opcode {opcode:x}")

    def bind(self, client, slots):
        fields = BitFields()
        fields.write(12, 4)
        for base in [*slots, *([0] * (12-len(slots)))]:
            fields.write(base, 32)
        fields.write(0, 15)
        client.send(0xb1, fields.bytes(), map_message=True)

    def spawn_practice_units(self, client):
        self.assertEqual(client(0xf2, struct.pack("<H", 5966), map_message=True), (0x61, b""))
        return [struct.unpack_from("<I", self.until(client, 0x262))[0] for _ in range(2)]

    def test_level_four_class_unlocks(self):
        for fixture in ("local_practice_bot", "local_training_target"):
            mysql((ROOT / f"sql/{fixture}.sql").read_text(), self.database)
        mysql("UPDATE creature_template SET health=1 WHERE id=50868;"
              "UPDATE creature_template SET health=5000 WHERE id=75108;"
              "INSERT INTO creature_kill_xp VALUES (50868,1);"
              "DELETE FROM creature_loot_template WHERE template_id=50868;"
              "UPDATE creature_spawn SET x=0,y=0,z=-3 WHERE id=3", self.database)
        templates = {1:467, 2:479, 3:469, 4:484, 5:471, 7:486}
        spells = {1:32128, 2:42814, 3:44641, 4:41843, 5:38803, 7:34756}

        for cls, base in LEVEL_FOUR.items():
            with self.subTest(cls=cls):
                self.stop()
                mysql(f"UPDATE creature_spawn SET x=0,y=0,z={-20 if cls == 1 else -5} WHERE id=2", self.database)
                self.start()
                account = f"four{cls}@example.test"
                self.create_account(account, PASSWORD)
                with self.world_session(account) as client:
                    result, character = self.create(client, "Level " + ("One","Two","Three","Four","Five","Six","Seven")[cls-1],
                                                    creation_id=templates[cls])
                    self.assertEqual(result, 3)
                    mysql(f"INSERT INTO character_experience VALUES ({character},2859);"
                          f"INSERT INTO character_locations VALUES ({character},3460,5966,0,0,0,0)", self.database)
                    pos = (0,0,0)
                    record, = self.roster(client, {character:(pos,0,5966)})[0]
                    self.assertEqual(record[6], 3)
                    self.assert_arrival(client, record, position=pos, yaw=0, xp=2859)
                    dummy, bot = self.spawn_practice_units(client)
                    self.bind(client, [base])  # fails even in an unlocked slot at level three
                    r = BitFields(self.until(client, 0x19d)).read
                    self.assertEqual((r(3), r(2), r(6)), (0,1,3))
                    client.send(0x9a, struct.pack("<IHIB", 1, 0, bot, 1), map_message=True)
                    r = BitFields(self.until(client, 0x1a0)).read
                    self.assertEqual(r(32), 4)
                    for learned in (*KITS[cls][-1], base):
                        self.assertEqual((r(18),r(4),r(3)), (learned,1,0))
                    time.sleep(1.4)
                    slots = [*KITS[cls][-1],base]
                    self.bind(client, slots)
                    self.until(client, 0xb2)
                    self.until(client, 0x19d)
                self.stop()
                self.start()
                with self.world_session(account) as client:
                    record, = self.roster(client, {character:(pos,0,5966)})[0]
                    self.assertEqual(record[6], 4)
                    me = self.assert_arrival(client, record, position=pos, yaw=0, xp=2860, bindings=slots)
                    dummy, bot = self.spawn_practice_units(client)
                    if cls == 5:
                        client.send(0x9a, struct.pack("<IHIB", 8, 3, dummy, 1), map_message=True)
                        r = BitFields(self.until(client, 0x7fc)).read
                        self.assertEqual((r(32),r(18),r(9)), (8,38803,0x42))
                        client.send(0x4db, struct.pack("<HIB", 12, me, 1), map_message=True)
                        self.assertEqual(self.until(client, 0x8f5), struct.pack("<IB", me, 1))
                        self.until(client, 0x80f)

                    client.send(0x9a, struct.pack("<IHIB", 9, 3, dummy, 1), map_message=True)
                    if cls == 2:
                        r = BitFields(self.until(client, 0x262)).read
                        pet = r(32)
                        self.assertEqual((r(6),r(18),r(32)), (24,42683,me))
                        client.send(0x185, struct.pack("<I", dummy), map_message=True)
                    r = BitFields(self.until(client, 0x7ff)).read
                    self.assertTrue(r(32))
                    self.assertEqual(r(18), spells[cls])
                    if cls == 2:
                        r = BitFields(self.until(client, 0x247)).read
                        self.assertEqual((r(6),r(32)), (3,20))
                    elif cls == 5:
                        self.until(client, 0x7fe)
                        time.sleep(.6)
                        client.send(0x9a, struct.pack("<IHIB", 10, 0, dummy, 1), map_message=True)
                        self.assertEqual(self.until(client, 0x8f5), struct.pack("<IB", me, 0))
                        r = BitFields(self.until(client, 0x247)).read
                        self.assertEqual((r(6),r(32)), (3,30))
                    else:
                        client.peer.settimeout(6)
                        r = BitFields(self.until(client, 0x247)).read
                        self.assertEqual(r(6), 3)
                        self.assertGreater(r(32), 0)

    def test_level_five_class_unlocks(self):
        for fixture in ("local_practice_bot", "local_training_target"):
            mysql((ROOT / f"sql/{fixture}.sql").read_text(), self.database)
        mysql("UPDATE creature_template SET health=1 WHERE id=50868;"
              "UPDATE creature_template SET health=5000 WHERE id=75108;"
              "INSERT INTO creature_kill_xp VALUES (50868,1);"
              "DELETE FROM creature_loot_template WHERE template_id=50868;"
              "UPDATE creature_spawn SET x=0,y=0,z=-4 WHERE id IN (2,3)", self.database)
        templates = {1:467, 2:479, 3:469, 4:484, 5:471, 7:486}

        for cls, (base, spell) in LEVEL_FIVE.items():
            with self.subTest(cls=cls):
                self.stop()
                mysql("UPDATE creature_spawn SET z=-4 WHERE id=3", self.database)
                self.start()
                account = f"five{cls}@example.test"
                self.create_account(account, PASSWORD)
                pos = (0, 0, 0)
                slots = [*KITS[cls][-1], LEVEL_FOUR[cls], base]
                with self.world_session(account) as client:
                    result, character = self.create(client, "Five " + ("One","Two","Three","Four","Five","Six","Seven")[cls-1],
                                                    creation_id=templates[cls])
                    self.assertEqual(result, 3)
                    mysql(f"INSERT INTO character_experience VALUES ({character},4319);"
                          f"INSERT INTO character_locations VALUES ({character},3460,5966,0,0,0,0)", self.database)
                    record, = self.roster(client, {character:(pos,0,5966)})[0]
                    self.assertEqual(record[6], 4)
                    self.assert_arrival(client, record, position=pos, yaw=0, xp=4319)
                    _, bot = self.spawn_practice_units(client)
                    self.bind(client, [base])
                    r = BitFields(self.until(client, 0x19d)).read
                    self.assertEqual((r(3), r(2), r(6)), (0,1,3))
                    client.send(0x9a, struct.pack("<IHIB", 1, 0, bot, 1), map_message=True)
                    r = BitFields(self.until(client, 0x1a0)).read
                    self.assertEqual(r(32), 5)
                    for learned in slots:
                        self.assertEqual((r(18),r(4),r(3)), (learned,1,0))
                    time.sleep(1.4)
                    self.bind(client, slots)
                    self.until(client, 0xb2)
                    self.until(client, 0x19d)

                self.stop()
                mysql("UPDATE creature_spawn SET z=-60 WHERE id=3", self.database)
                self.start()
                with self.world_session(account) as client:
                    record, = self.roster(client, {character:(pos,0,5966)})[0]
                    self.assertEqual(record[6], 5)
                    me = self.assert_arrival(client, record, position=pos, yaw=0, xp=4320, bindings=slots)
                    dummy, _ = self.spawn_practice_units(client)
                    def cast(slot):
                        client.send(0x9a, struct.pack("<IHIB", 40+slot, slot, dummy, 1), map_message=True)
                    def power(value):
                        r = BitFields(self.until(client, 0x935)).read
                        self.assertEqual((r(32),r(5),r(32)), (me,KITS[cls][3],float_bits(value)))

                    if cls in (1,3,4,7):
                        cast(4)
                        r = BitFields(self.until(client, 0x7fc)).read
                        self.assertEqual((r(32),r(18),r(9)), (44,spell,0x33 if cls in (1,3) else 0x97))
                    if cls == 1:
                        for value in (180,360):
                            cast(0)
                            power(value)
                            time.sleep(.8)
                    elif cls == 3:
                        for value in (1,2,3):
                            cast(0)
                            power(value)
                    elif cls in (4,7):
                        # Discharge has three pulses, Quick Draw has four.
                        cast(0)
                        if cls == 4:
                            self.until(client, 0x7fe)
                            time.sleep(.1)
                            cast(0)
                        self.until(client, 0x80f)
                        self.until(client, 0x7fe)
                        time.sleep(.2)

                    cast(4)
                    self.assertEqual(struct.unpack_from("<I", self.until(client, 0x7fd))[0], 44)
                    r = BitFields(self.until(client, 0x7ff)).read
                    cast_id, actual_spell = r(32), r(18)
                    if cls == 1 and actual_spell == 79695:  # Swiftness
                        r = BitFields(self.until(client, 0x7ff)).read
                        cast_id, actual_spell = r(32), r(18)
                    self.assertGreater(cast_id, 0)
                    self.assertEqual(actual_spell, spell)
                    if cls == 2:
                        self.until(client, 0x80f)
                        power(5)
                    else:
                        r = BitFields(self.until(client, 0x247)).read
                        self.assertEqual((r(6),r(32)), (3,{1:58,3:139,4:94,5:153,7:145}[cls]))

    def test_level_six_grants_and_saved_bar(self):
        for fixture in ("local_training_target", "local_practice_bot"):
            mysql((ROOT / f"sql/{fixture}.sql").read_text(), self.database)
        mysql("UPDATE creature_template SET health=1 WHERE id=50868;"
              "INSERT INTO creature_kill_xp VALUES (50868,1);"
              "DELETE FROM creature_loot_template WHERE template_id=50868;"
              "UPDATE creature_spawn SET x=0,y=0,z=-3 WHERE id IN (2,3)", self.database)
        names = {1:"Warrior", 2:"Engineer", 3:"Esper", 4:"Medic", 5:"Stalker", 7:"Spellslinger"}
        templates = {1:467, 2:468, 3:469, 4:470, 5:471, 7:472}
        for cls, new in LEVEL_SIX.items():
            with self.subTest(cls=cls):
                self.stop()
                mysql("UPDATE creature_spawn SET z=-3 WHERE id=3", self.database)
                self.start()
                account = f"six{cls}@example.test"
                self.create_account(account, PASSWORD)
                slots = [KITS[cls][-1][0], *new, LEVEL_FIVE[cls][0]]
                pos = (0,0,0)
                with self.world_session(account) as client:
                    result, character = self.create(client, "Six " + names[cls], creation_id=templates[cls])
                    self.assertEqual(result, 3)
                    mysql(f"INSERT INTO character_experience VALUES ({character},6279);"
                          f"INSERT INTO character_locations VALUES ({character},3460,5966,0,0,0,0)", self.database)
                    record, = self.roster(client, {character:(pos,0,5966)})[0]
                    self.assert_arrival(client, record, position=pos, yaw=0, xp=6279)
                    _, bot = self.spawn_practice_units(client)
                    self.bind(client, slots)
                    r = BitFields(self.until(client, 0x19d)).read
                    self.assertEqual((r(3),r(2),r(6)), (0,1,3))
                    client.send(0x9a, struct.pack("<IHIB", 1, 0, bot, 1), map_message=True)
                    r = BitFields(self.until(client, 0x1a0)).read
                    self.assertEqual(r(32), 8)
                    for learned in (*KITS[cls][-1], LEVEL_FOUR[cls], LEVEL_FIVE[cls][0], *new):
                        self.assertEqual((r(18),r(4),r(3)), (learned,1,0))
                    time.sleep(1.4)
                    self.bind(client, slots + [KITS[cls][-1][1]])
                    r = BitFields(self.until(client, 0x19d)).read
                    self.assertEqual((r(3),r(2),r(6)), (0,1,0x18))
                    self.bind(client, slots)
                    self.until(client, 0xb2)
                    self.until(client, 0x19d)
                self.stop()
                mysql("UPDATE creature_spawn SET z=-60 WHERE id=3", self.database)
                self.start()
                with self.world_session(account) as client:
                    record, = self.roster(client, {character:(pos,0,5966)})[0]
                    self.assertEqual(record[6], 6)
                    me = self.assert_arrival(client, record, position=pos, yaw=0, xp=6280, bindings=slots)
                    dummy, _ = self.spawn_practice_units(client)
                    # Build the class resource before trying its spender.
                    order = {1:(2,1,3), 2:(3,2,1), 3:(1,3,2), 4:(1,2,3),
                             5:(1,2,3), 7:(1,2,3)}[cls]
                    spell_ids = {1:(57694,61053,32351), 2:(34658,41275,41426), 3:(32820,32823,33181),
                                 4:(41333,41382,58841), 5:(39157,39366,39561), 7:(39092,39132,38507)}
                    for slot in order:
                        spell = spell_ids[cls][slot-1]
                        target = me if cls in (3,4,7) else dummy
                        client.send(0x9a, struct.pack("<IHIB", 100+slot, slot, target, 1), map_message=True)
                        r = BitFields(self.until(client, 0x7fd)).read
                        self.assertEqual(r(32), 100+slot)
                        cast_id = r(32)
                        # Timed buffs have their own casts. Match the root cast's ID.
                        for _ in range(10):
                            r = BitFields(self.until(client, 0x7ff)).read
                            if r(32) == cast_id:
                                self.assertEqual(r(18), spell)
                                break
                        else:
                            self.fail(f"missing spell start for {spell}")
                        if spell == 39132:
                            client.send(0x4db, struct.pack("<HIB", slot, me, 0), map_message=True)
                        if spell == 41333:
                            self.until(client, 0x247)  # first periodic heal
                        else:
                            for _ in range(15):
                                if struct.unpack("<I", self.until(client, 0x7fe))[0] == cast_id:
                                    break
                            else:
                                self.fail(f"missing spell finish for {spell}")
                        time.sleep(1.55)

    def test_level_eight_to_ten_books_and_saved_slots(self):
        mysql((ROOT / "sql/local_training_target.sql").read_text(), self.database)
        x, y, z = START_POSITION
        mysql(f"UPDATE creature_spawn SET x={x-3*math.sin(START_YAW)},y={y},"
              f"z={z-3*math.cos(START_YAW)},zone=0 WHERE id=2", self.database)
        self.stop()
        self.start()
        for cls, template in zip(LEVEL_EIGHT_TO_TEN, range(467, 473)):
            grants = LEVEL_EIGHT_TO_TEN[cls]
            account = f"kit{cls}@example.test"
            self.create_account(account, PASSWORD)
            with self.world_session(account) as client:
                status, char = self.create(client, "Ability " + ("Warrior", "Engineer", "Esper", "Medic", "Stalker", "Spellslinger")[template - 467], creation_id=template)
                self.assertEqual(status, 3)
            saved = None
            for level, xp, last_slot, new in ((8, 12510, 5, grants[:1]),
                    (9, 17330, 6, grants[1:3]), (10, 23860, 7, grants[3:])):
                with self.subTest(cls=cls, level=level):
                    mysql(f"REPLACE INTO character_experience VALUES ({char},{xp})", self.database)
                    with self.world_session(account) as client:
                        record, = self.roster(client)[0]
                        self.assertEqual(record[6], level)
                        self.assert_arrival(client, record, xp=xp, bindings=saved)
                        self.assertEqual(client(0xf2, bytes(2), map_message=True), (0x61, b""))
                        if level < 10:
                            self.bind(client, [grants[1 if level == 8 else 3]])
                            r = BitFields(self.until(client, 0x19d)).read
                            self.assertEqual((r(3), r(2), r(6)), (0, 1, 3))
                        for base in new:
                            saved = [0] * last_slot + [base]
                            self.bind(client, saved)
                            r = BitFields(self.until(client, 0x19d)).read
                            self.assertEqual((r(3), r(2), r(6)), (0, 1, 1))
            with self.world_session(account) as client:
                record, = self.roster(client)[0]
                me = self.assert_arrival(client, record, xp=23860, bindings=saved)
                self.assertEqual(client(0xf2, bytes(2), map_message=True), (0x61, b""))
                dummy, = struct.unpack_from("<I", self.until(client, 0x262))
                client.send(0x9a, struct.pack("<IHIB", 101, 7, me if cls in (1, 4) else dummy, 1),
                            map_message=True)
                r = BitFields(self.until(client, 0x7fd)).read
                self.assertEqual(r(32), 101)
                cast_id = r(32)
                r = BitFields(self.until(client, 0x7ff)).read
                self.assertEqual((r(32), r(18)), (cast_id, {1:54475, 2:51605, 3:36009,
                                                           4:41926, 5:39361, 7:46160}[cls]))

    def test_level_twelve_grants_and_saved_bindings(self):
        mysql((ROOT / "sql/local_training_target.sql").read_text(), self.database)
        x, y, z = START_POSITION
        mysql(f"UPDATE creature_spawn SET x={x-3*math.sin(START_YAW)},y={y},"
              f"z={z-3*math.cos(START_YAW)},zone=0 WHERE id=2", self.database)
        self.stop()
        self.start()
        for cls, template in zip(LEVEL_TWELVE, range(467, 473)):
            (first, _), (second, _) = LEVEL_TWELVE[cls]
            account = f"twelve{cls}@example.test"
            self.create_account(account, PASSWORD)
            name = "Twelve " + ("Warrior", "Engineer", "Esper", "Medic", "Stalker", "Spellslinger")[template - 467]
            with self.world_session(account) as client:
                status, char = self.create(client, name, creation_id=template)
                self.assertEqual(status, 3)
            saved = [first, second]
            for level, xp in ((11, 43829), (12, 43830)):
                with self.subTest(cls=cls, level=level):
                    mysql(f"REPLACE INTO character_experience VALUES ({char},{xp})", self.database)
                    with self.world_session(account) as client:
                        record, = self.roster(client)[0]
                        self.assertEqual(record[6], level)
                        self.assert_arrival(client, record, xp=xp)
                        self.assertEqual(client(0xf2, bytes(2), map_message=True), (0x61, b""))
                        self.bind(client, saved)
                        r = BitFields(self.until(client, 0x19d)).read
                        self.assertEqual((r(3), r(2), r(6)), (0, 1, 3 if level == 11 else 1))
            with self.world_session(account) as client:
                record, = self.roster(client)[0]
                me = self.assert_arrival(client, record, xp=43830, bindings=saved)
                self.assertEqual(client(0xf2, bytes(2), map_message=True), (0x61, b""))
                dummy, = struct.unpack_from("<I", self.until(client, 0x262))
                slot = 0 if cls == 5 else 1
                spell = LEVEL_TWELVE[cls][slot][1]
                client.send(0x9a, struct.pack("<IHIB", 101, slot, dummy if cls in (4, 5) else me, 1),
                            map_message=True)
                r = BitFields(self.until(client, 0x7fd)).read
                self.assertEqual(r(32), 101)
                cast_id = r(32)
                r = BitFields(self.until(client, 0x7ff)).read
                self.assertEqual((r(32), r(18)), (cast_id, spell))

    def test_level_seven_grants_and_sixth_slot(self):
        for fixture in ("local_training_target", "local_practice_bot"):
            mysql((ROOT / f"sql/{fixture}.sql").read_text(), self.database)
        mysql("UPDATE creature_template SET health=1 WHERE id=50868;"
              "INSERT INTO creature_kill_xp VALUES (50868,1);"
              "DELETE FROM creature_loot_template WHERE template_id=50868;"
              "UPDATE creature_spawn SET x=141 WHERE id=2", self.database)
        pos = (145,-882,-417)
        yaw = 1.5
        clustered = not os.environ.get("WILDSTAR_TEST_STANDALONE")
        templates = {1:467, 2:468, 3:469, 4:470, 5:471, 7:472}
        names = {1:"Warrior", 2:"Engineer", 3:"Esper", 4:"Medic", 5:"Stalker", 7:"Spellslinger"}
        for cls, (first, second) in LEVEL_SEVEN.items():
            with self.subTest(cls=cls):
                self.stop()
                self.start(private_workers=("_private",))
                account = f"seven{cls}@example.test"
                self.create_account(account, PASSWORD)
                slots = [KITS[cls][-1][0], 0, 0, 0, 0, first]
                with self.world_session(account) as client:
                    status, char = self.create(client, "Seven " + names[cls], creation_id=templates[cls])
                    self.assertEqual(status, 3)
                    mysql(f"INSERT INTO character_experience VALUES ({char},8919);"
                          f"INSERT INTO character_locations VALUES ({char},3460,5966,145,-882,-417,1.5)", self.database)
                    record, = self.roster(client, {char:(pos,yaw,5966)})[0]
                    self.assert_arrival(client, record, position=pos, yaw=yaw, xp=8919)
                    _, bot = self.spawn_practice_units(client)
                    self.bind(client, [first])
                    r = BitFields(self.until(client, 0x19d)).read
                    self.assertEqual((r(3),r(2),r(6)), (0,1,3))
                    client.send(0x9a, struct.pack("<IHIB",1,0,bot,1), map_message=True)
                    r = BitFields(self.until(client, 0x1a0)).read
                    self.assertEqual(r(32), 10)
                    for base in (*KITS[cls][-1], LEVEL_FOUR[cls], LEVEL_FIVE[cls][0], *LEVEL_SIX[cls], first, second):
                        self.assertEqual((r(18),r(4),r(3)), (base,1,0))
                    time.sleep(1.45)
                    for base in (second, first):
                        slots[5] = base
                        self.bind(client, slots)
                        r = BitFields(self.until(client, 0x19d)).read
                        self.assertEqual((r(3),r(2),r(6),r(6)), (0,1,1,8))
                        for index, expected in enumerate(slots):
                            r(4+9)
                            self.assertEqual((r(32),r(32)), (index,expected))
                with self.world_session(account) as client:
                    record, = self.roster(client, {char:(pos,yaw,5966)})[0]
                    self.assertEqual(record[6], 7)
                    def enter(transfer):
                        me = self.assert_arrival(client, record, position=pos, yaw=yaw, xp=8920,
                                                 transfer=transfer, bindings=slots)
                        client.send(0x635, struct.pack("<I",me), map_message=True)
                        dummy, _ = self.spawn_practice_units(client)
                        return me, dummy
                    me, dummy = enter(False)
                    if clustered:
                        send_say(client, 1, "!portal")
                        self.until(client, 0x639)
                        me, dummy = enter(True)
                    client.send(0x9a, struct.pack("<IHIB",77,5, me if cls == 3 else dummy,1), map_message=True)
                    r = BitFields(self.until(client, 0x7fd)).read
                    self.assertEqual(r(32),77)
                    cast_id = r(32)
                    spells = {1:32132, 2:34522, 3:32821, 4:41551, 5:42676, 7:34353}
                    for _ in range(10):
                        r = BitFields(self.until(client, 0x7ff)).read
                        if r(32) == cast_id:
                            self.assertEqual(r(18),spells[cls])
                            break
                    else:
                        self.fail("missing slot-six cast")

    def test_grapple_and_pounce_replicate_melee_position(self):
        mysql((ROOT / "sql/local_training_target.sql").read_text(), self.database)
        mysql("UPDATE creature_spawn SET x=0,y=0,z=-12 WHERE id=2", self.database)
        self.stop()
        self.start()
        self.create_account("pounce@example.test", PASSWORD)
        with self.world_session() as warrior, self.world_session("pounce@example.test", PASSWORD) as stalker:
            def enter(client, name, template, z):
                _, char = self.create(client, name, creation_id=template)
                mysql(f"INSERT INTO character_experience VALUES ({char},8920);"
                      f"INSERT INTO character_locations VALUES ({char},3460,5966,0,0,{z},0)", self.database)
                record, = self.roster(client, {char:((0,0,z),0,5966)})[0]
                me = self.assert_arrival(client, record, position=(0,0,z), yaw=0, xp=8920)
                self.assertEqual(client(0xf2, struct.pack("<H",5966), map_message=True), (0x61,b""))
                return char, me
            _, wid = enter(warrior, "Pull Pilot", 467, 0)
            dummy = BitFields(self.until(warrior, 0x262)).read(32)
            char, sid = enter(stalker, "Leap Pilot", 471, 10)
            self.bind(warrior, [18363])
            self.until(warrior, 0x19d)
            self.bind(stalker, [23148,26865])
            self.until(stalker, 0x19d)
            def shared(op):
                packet = self.until(warrior, op)
                self.assertEqual(self.until(stalker, op), packet)
                return BitFields(packet).read
            warrior.send(0x9a, struct.pack("<IHIB",1,0,dummy,1), map_message=True)
            r = shared(0x638)
            self.assertEqual(r(32),dummy)
            r(32+1+1+5+5+32+5+97+5+32)
            self.assertEqual((r(5),r(96)), (2,float_bits(0,0,-1.5)))
            stalker.send(0x9a, struct.pack("<IHIB",2,1,dummy,1), map_message=True)
            r = shared(0x638)
            self.assertEqual((r(32),r(32),r(1),r(1),r(5)), (sid,0,1,1,6))
            r(5+32+5+1+5+1+5+32)
            self.assertEqual((r(5),r(96)), (2,float_bits(0,0,0)))
            self.assertEqual(tuple(map(float,mysql(f"SELECT x,y,z FROM character_locations WHERE character_id={char}",
                                                  self.database).split())), (0,0,0))
            time.sleep(0.8)
            stalker.send(0x9a, struct.pack("<IHIB",3,0,dummy,1), map_message=True)
            r = shared(0x937)
            self.assertEqual((r(32),r(32)), (dummy,134))

    def test_two_player_taunt_and_heal(self):
        mysql((ROOT / "sql/local_practice_bot.sql").read_text(), self.database)
        mysql("UPDATE creature_template SET health=5000 WHERE id=50868;"
              "UPDATE creature_spawn SET x=0,y=0,z=-1 WHERE id=3", self.database)
        self.stop()
        self.start()
        self.create_account("healer@example.test", PASSWORD)
        pos = (0,0,0)
        with self.world_session() as tank, self.world_session("healer@example.test", PASSWORD) as heal:
            def enter(client, name, template):
                result, char = self.create(client, name, creation_id=template)
                self.assertEqual(result, 3)
                mysql(f"INSERT INTO character_experience VALUES ({char},6280);"
                      f"INSERT INTO character_locations VALUES ({char},3460,5966,0,0,0,0)", self.database)
                record, = self.roster(client, {char:(pos,0,5966)})[0]
                bag = []
                if template == 469:
                    guid = int(mysql(f"INSERT INTO character_inventory (character_id,bag_slot,item_id,stack_count) "
                                     f"VALUES ({char},0,88041,1); SELECT LAST_INSERT_ID()", self.database))
                    bag.append((guid, 88041, 0, 1))
                me = self.assert_arrival(client, record, position=pos, yaw=0, xp=6280, bag=bag)
                self.assertEqual(client(0xf2, struct.pack("<H",5966), map_message=True), (0x61,b""))
                return me

            tid = enter(tank, "Tank Stalker", 471)
            bot = BitFields(self.until(tank, 0x262)).read(32)
            hid = enter(heal, "Heal Esper", 469)
            self.move_item(heal, (1,0), (0,10))
            self.until(heal, 0x569)
            for observer in (tank, heal):
                self.assertEqual(self.until(observer, 0x93a),
                                 struct.pack("<IBBffBff", hid, 2, 35, 20.0475, 20.0475, 36, 20.0475, 20.0475))
            self.bind(tank, [23892])
            self.until(tank, 0x19d)
            self.bind(heal, [19102, 19030])
            self.until(heal, 0x19d)
            def cast(client, slot, target):
                client.send(0x9a, struct.pack("<IHIB", 42, slot, target, 1), map_message=True)

            def hp(client, opcode, unit, expected):
                for _ in range(20):
                    target, value = struct.unpack_from("<II", self.until(client, opcode))
                    if target == unit:
                        self.assertEqual(value, expected)
                        return
                self.fail("missing unit health")

            heal.peer.settimeout(6)
            cast(heal, 0, bot)
            hp(heal, 0x92f, hid, 975)
            hp(tank, 0x937, hid, 975)
            self.assertEqual(heal.opponents[bot], hid)
            cast(tank, 0, bot)
            hp(tank, 0x92f, tid, 975)
            hp(heal, 0x937, tid, 975)
            self.assertEqual(tank.opponents[bot], tid)
            self.assertEqual(heal.opponents[bot], tid)
            heal.send(0x185, struct.pack("<I", tid), map_message=True)
            cast(heal, 1, 0)
            for client, opcode in ((heal, 0x937), (tank, 0x92f)):
                r = BitFields(self.until(client, 0x247)).read
                self.assertEqual((r(6),r(32),r(32)), (12,25,87))  # 112 total healing including overheal
                hp(client, opcode, tid, 1000)

    def test_volatile_injection_party(self):
        self.create_account("party@example.test", PASSWORD)
        with self.world_session() as caster, self.world_session("party@example.test", PASSWORD) as ally:
            result, character = self.create(caster, "Party Engineer", creation_id=468)
            self.assertEqual(result, 3)
            self.assertEqual(self.create(ally, "Party Medic", creation_id=470)[0], 3)
            mysql(f"INSERT INTO character_experience VALUES ({character},6280)", self.database)
            engineer, = self.roster(caster)[0]
            medic, = self.roster(ally)[0]
            self.assertEqual(engineer[6], 6)
            source = self.assert_arrival(caster, engineer, xp=6280)
            target = self.assert_arrival(ally, medic)
            for client in (caster, ally):
                self.assertEqual(client(0xf2, bytes(2), map_message=True), (0x61, b""))
            self.assert_peer_appears(caster, target, medic)
            self.assert_peer_appears(ally, source, engineer)
            group = self.party_invite(caster, ally, [engineer], medic[1])
            ally.send(0x41a, struct.pack("<QB4x", group, 1))
            self.assert_invite_result(caster, group, medic[1], 2)
            for client, me in ((caster, engineer), (ally, medic)):
                self.assert_party_roster(client, group, me, [engineer, medic])
                self.assert_associations(client, group, [source, target])
            self.bind(caster, [25951])
            self.until(caster, 0x19d)
            caster.send(0x9a, struct.pack("<IHIB", 1, 0, 0, 1), map_message=True)
            for client in (caster, ally):
                recipients = []
                for _ in range(2):
                    r = BitFields(self.until(client, 0x80f)).read
                    self.assertEqual(r(32), 1)
                    self.assertGreater(r(32), 0)
                    recipients.append(r(32))
                self.assertCountEqual(recipients, [source, target])

    def test_stalker_training_combat(self):
        seed = (ROOT / "sql/local_training_target.sql").read_text()
        mysql(seed, self.database)
        mysql(seed, self.database)
        mysql("UPDATE creature_spawn SET x=30,y=-854,z=-557 WHERE id=2", self.database)
        self.stop()
        self.start()
        self.create_account("observer@example.test", "observer password")

        def ready(client):
            self.assertEqual(client(0xf2, bytes(2), map_message=True), (0x61, b""))

        def cast(client, counter, target, slot=0):
            client.send(0x9a, struct.pack("<IHIB", counter, slot, target, 1), map_message=True)

        def rejected(client, counter, reason, spell=38765):
            opcode, body = client.receive()
            self.assertEqual(opcode, 0x7fc)
            bits = BitFields(body)
            self.assertEqual((bits.read(32), bits.read(18), bits.read(9)), (counter, spell, reason))

        def dummy_create(client):
            opcode, body = client.receive()
            self.assertEqual(opcode, 0x262)
            bits = BitFields(body)
            unit = bits.read(32)
            self.assertEqual((bits.read(6), bits.read(18)), (0, 75108))
            bits.read(8+8)
            self.assertEqual((bits.read(5), bits.read(5), bits.read(2), bits.read(32)), (2, 0, 0, 200))
            return unit

        with self.world_session() as a, self.world_session("observer@example.test", "observer password") as b:
            status, char_id = self.create(a, "Stalker Pilot")
            self.assertEqual(status, 3)
            mysql(f"UPDATE characters SET class=5 WHERE id={char_id}", self.database)
            self.assertEqual(self.create(b, "Sector Scout")[0], 3)
            attacker, observer = self.roster(a)[0][0], self.roster(b)[0][0]
            aid = self.assert_arrival(a, attacker)
            ready(a)
            target = dummy_create(a)
            bid = self.assert_arrival(b, observer)
            ready(b)
            self.assert_peer_appears(a, bid, observer)
            self.assert_peer_appears(b, aid, attacker)
            self.assertEqual(dummy_create(b), target)
            cast(b, 1, target, 4)
            rejected(b, 1, 20, 0)  # empty Warrior slot
            cast(a, 2, bid)
            rejected(a, 2, 0x5b)
            cast(a, 3, target, 3)
            rejected(a, 3, 20, 0)

            a.send(0x185, struct.pack("<I", target), map_message=True)
            a.send(0x185, bytes(4))
            cast(a, 4, 0)
            rejected(a, 4, 0x5b)
            a.send(0x185, struct.pack("<I", target))
            cast(a, 4, 0)
            opcode, body = a.receive()
            self.assertEqual(opcode, 0x7fd)
            client_id, cast_id, confirmed_target = struct.unpack_from("<III", body)
            self.assertEqual((client_id, confirmed_target), (4, target))
            hit = [a.receive() for _ in range(5)]
            self.assertEqual([b.receive() for _ in range(5)], hit)
            self.assertEqual([op for op, body in hit], [0x7ff, 0x7f4, 0x247, 0x937, 0x7fe])
            self.assertEqual(hit[3][1], struct.pack("<IIB", target, 175, 0))
            self.assertEqual(hit[4][1], struct.pack("<I", cast_id))
            damage = BitFields(hit[2][1]).read
            self.assertEqual((damage(6), damage(32), damage(32)), (3, 25, 25))
            damage(4*32+3+3+8)
            self.assertEqual((damage(32), damage(32), damage(18), damage(4)), (aid, target, 38765, 2))
            self.assertEqual(a.receive()[0], 0x804)
            cast(a, 5, target)
            rejected(a, 5, 15)

            a.send(0x635, struct.pack("<I", aid), map_message=True)
            a.send(0x637, movement((2, float_bits(80, -854, -557), 97)), map_message=True)
            self.assertEqual(b.receive()[0], 0x638)
            cast(a, 6, target)
            rejected(a, 6, 0x69)
            a.send(0x637, movement((2, float_bits(33, -854, -557), 97),
                                   (14, float_bits(-1.57, 0, 0), 97), clock=1100), map_message=True)
            self.assertEqual(b.receive()[0], 0x638)
            cast(a, 7, target)
            rejected(a, 7, 0x65)
            a.peer.settimeout(8)
            recovery = (0x937, struct.pack("<IIB", target, 200, 0))
            self.assertEqual(a.receive(), recovery)
            self.assertEqual(b.receive(), recovery)
            # Build 16042 selects the dummy separately and sends the caster's own
            # ID on the continuous-cast button transitions.
            a.send(0x637, movement((14, float_bits(1.57, 0, 0), 97), clock=1200), map_message=True)
            self.assertEqual(b.receive()[0], 0x638)
            a.send(0x185, bytes(4), map_message=True)
            a.send(0x4db, struct.pack("<HIB", 0, aid, 1), map_message=True)
            rejected(a, 0, 0x5b)
            a.send(0x185, struct.pack("<I", target), map_message=True)
            a.send(0x4db, struct.pack("<HIB", 0, aid, 0), map_message=True)
            a.send(0x4db, struct.pack("<HIB", 0, aid, 1), map_message=True)
            start = a.receive()
            self.assertEqual(start[0], 0x7ff)
            hit = [start] + [a.receive() for _ in range(4)]
            self.assertEqual([b.receive() for _ in range(5)], hit)
            self.assertEqual([op for op, body in hit], [0x7ff, 0x7f4, 0x247, 0x937, 0x7fe])
            self.assertEqual(hit[3][1], struct.pack("<IIB", target, 175, 0))

    def test_impale_cone_power_and_saved_binding(self):
        mysql((ROOT / "sql/local_training_target.sql").read_text(), self.database)
        mysql("UPDATE creature_spawn SET x=0,y=0,z=-3,yaw=0 WHERE id=2;"
              "INSERT INTO creature_spawn(id,template_id,realm,world,zone,x,y,z,yaw) VALUES "
              "(3,75108,1,3460,5966,1,0,-4,3.14159),(4,75108,1,3460,5966,5,0,-2,0)", self.database)
        self.stop()
        self.start()
        pos = (0, 0, 0)
        shred, impale = 23148, 23161

        def change(client, slots):
            bits = BitFields()
            bits.write(12, 4)
            for base in slots + [0] * (12 - len(slots)):
                bits.write(base, 32)
            bits.write(0, 3 + 5 + 7)  # primary spec, no changed tiers or AMPs
            client.send(0xb1, bits.bytes(), map_message=True)

        def bar(client, slots, result=1):
            op, body = client.receive()
            self.assertEqual(op, 0x19d)
            read = BitFields(body).read
            self.assertEqual((read(3), read(2), read(6), read(6)), (0, 1, result, 8))
            for i, base in enumerate(slots + [0] * (8 - len(slots))):
                self.assertEqual((read(4), read(9), read(32), read(32)), (4 if base else 0, 4 if base else 300, i, base))

        def enter(client, slots):
            me = self.assert_arrival(client, record, position=pos, yaw=0, bindings=slots)
            self.assertEqual(client(0xf2, struct.pack("<H", 5966), map_message=True), (0x61, b""))
            targets = []
            for _ in range(3):
                op, data = client.receive()
                self.assertEqual(op, 0x262)
                targets.append(struct.unpack_from("<I", data)[0])
            return me, targets

        with self.world_session() as client:
            _, character = self.create(client, "Impale Pilot")
            mysql(f"UPDATE characters SET class=5 WHERE id={character};"
                  f"INSERT INTO character_locations VALUES ({character},3460,5966,0,0,0,0)", self.database)
            record, = self.roster(client, {character: (pos, 0, 5966)})[0]
            me, _ = enter(client, [shred, impale, 23173])
            change(client, [impale, impale])
            bar(client, [shred, impale, 23173], 0x0d)
            def swap(before, after):
                change(client, after)
                self.assertEqual(client.receive(), (0xb2, bytes([1])))
                for base in before:
                    if base:
                        op, body = client.receive()
                        self.assertEqual((op, BitFields(body).read(64)),
                                         (0x148, (KITS[5][-1].index(base) << 48) | me))
                for slot, base in enumerate(after):
                    if base:
                        op, body = client.receive()
                        r = BitFields(body).read
                        self.assertEqual((op, r(64), r(64), r(18), r(9), r(32)),
                                         (0x111, (KITS[5][-1].index(base) << 48) | me, 0, base, 4, slot))
                bar(client, after)

            swap([shred, impale, 23173], [impale, shred])
            swap([impale, shred], [shred, 0, impale])
        self.stop()
        self.start()
        with self.world_session() as client:
            me, (rear, front, outside) = enter(client, [shred, 0, impale])
            client.send(0x9a, struct.pack("<IHIB", 71, 2, me, 1), map_message=True)
            self.assertEqual(client.receive()[0], 0x7fd)
            op, start = client.receive()
            r = BitFields(start).read
            cast = r(32)
            self.assertEqual((op, r(18)), (0x7ff, 38779))
            op, body = client.receive()
            r = BitFields(body).read
            self.assertEqual((op, r(32), r(1), r(96), r(8)), (0x7f4, cast, 0, float_bits(0, 0, -3), 2))
            for index, unit in enumerate((rear, front)):
                self.assertEqual((r(32), r(8), r(8), r(16), r(4), r(8)),
                                 (unit, index, int(index == 0), 1, 2, 0))
            self.assertEqual((r(8), r(8), r(16), r(32), r(8), r(96), r(32), r(32), r(8), r(8)),
                             (0, 1, 2102, me, 3, 0, 0, 0, 0, 255))
            for unit, damage in ((rear, 35), (front, 32)):
                op, body = client.receive()
                r = BitFields(body).read
                self.assertEqual((op, r(6), r(32)), (0x247, 3, damage))
                self.assertEqual(client.receive(), (0x937, struct.pack("<IIB", unit, 200-damage, 0)))
            self.assertEqual(client.receive(), (0x7fe, struct.pack("<I", cast)))
            op, body = client.receive()
            r = BitFields(body).read
            self.assertEqual((op, r(3), r(18), r(32), r(32)), (0x804, 1, 38779, 38779, 500))
            for power in (65, 70):
                op, body = client.receive()
                r = BitFields(body).read
                self.assertEqual((op, r(32), r(5), r(32)), (0x935, me, 5, float_bits(power)))

    def test_servicebot_proximity_and_player_recovery(self):
        for fixture in ("local_practice_bot", "local_servicebot_encounter", "local_servicebot_encounter"):
            mysql((ROOT / f"sql/{fixture}.sql").read_text(), self.database)
        self.stop()
        self.start()
        self.create_account("observer@example.test", PASSWORD)
        start = (145., -881.608, -417.391)
        near = (168., *start[1:])
        with self.world_session() as a, self.world_session("observer@example.test", PASSWORD) as b:
            def enter(client, name):
                _, char = self.create(client, name)
                mysql(f"INSERT INTO character_locations VALUES ({char},3460,5966,{start[0]},{start[1]},{start[2]},0)",
                      self.database)
                record, = self.roster(client, {char:(start,0,5966)})[0]
                me = self.assert_arrival(client, record, position=start, yaw=0)
                self.assertEqual(client(0xf2, struct.pack("<H",5966), map_message=True)[0], 0x61)
                client.send(0x635, struct.pack("<I", me), map_message=True)
                return me

            me = enter(a, "Field Scout")
            bots = [struct.unpack_from("<I", self.until(a, 0x262))[0] for _ in range(2)]
            enter(b, "Field Medic")
            self.until(b, 0x8b8)
            for _ in bots:
                self.until(b, 0x262)
            a.peer.settimeout(10)
            b.peer.settimeout(10)
            a.send(0x637, movement((2, float_bits(*near), 97)), map_message=True)
            self.assertEqual(self.until(a, 0x92f), struct.pack("<II", me, 975) + bytes(3))
            self.assertEqual(self.until(b, 0x937), struct.pack("<IIB", me, 975, 0))
            self.assertEqual(a.opponents.get(bots[1]), me)
            self.assertTrue(a.combat.get(me))
            self.assertFalse(a.opponents.get(bots[0]))  # the sparring bot waited
            a.send(0x637, movement((2, float_bits(*start), 97), clock=2000), map_message=True)
            for hp in (985, 995, 1000):
                self.assertEqual(self.until(a, 0x92f), struct.pack("<II", me, hp) + bytes(3))
                self.assertEqual(self.until(b, 0x937), struct.pack("<IIB", me, hp, 0))
            self.assertFalse(a.combat[me])
            self.assertEqual(a.opponents[bots[1]], 0)

    def test_melee_retaliation_and_leash(self):
        seed = (ROOT / "sql/local_practice_bot.sql").read_text()
        # Exercise the upgrade on realms that already seeded the old scenery creature.
        mysql("INSERT INTO creature_template (id, creature_id, display_id, faction, level, health) "
              "VALUES (50868, 50868, 21322, 233, 1, 150)", self.database)
        mysql(seed, self.database)
        mysql(seed, self.database)
        home = (34, START_POSITION[1], START_POSITION[2])
        mysql(f"UPDATE creature_spawn SET x={home[0]},y={home[1]},z={home[2]} WHERE id=3",
              self.database)
        self.stop()
        self.start()
        password = "observer password"
        self.create_account("observer@example.test", password)

        def ready(client):
            self.assertEqual(client(0xf2, struct.pack("<H", 5966), map_message=True), (0x61, b""))

        def spawn(client):
            op, body = client.receive()
            self.assertEqual(op, 0x262)
            read = BitFields(body).read
            unit = read(32)
            self.assertEqual((read(6), read(18)), (0, 39994))
            return unit

        with self.world_session() as a, self.world_session("observer@example.test", password) as b:
            status, char_id = self.create(a, "Sparring Pilot")
            self.assertEqual(status, 3)
            mysql(f"UPDATE characters SET class=5 WHERE id={char_id}", self.database)
            self.assertEqual(self.create(b, "Sector Scout")[0], 3)
            attacker, observer = self.roster(a)[0][0], self.roster(b)[0][0]
            aid = self.assert_arrival(a, attacker)
            ready(a)
            bot = spawn(a)
            a.send(0x635, struct.pack("<I", aid), map_message=True)
            bid = self.assert_arrival(b, observer)
            ready(b)
            self.assert_peer_appears(a, bid, observer)
            self.assert_peer_appears(b, aid, attacker)
            self.assertEqual(spawn(b), bot)

            def shared(opcode):
                op, body = a.receive()
                self.assertEqual(op, opcode)
                self.assertEqual(b.receive(), (op, body))
                return body

            def bot_movement(walking):
                read = BitFields(shared(0x638)).read
                self.assertEqual(read(32), bot)
                read(32)
                self.assertEqual((read(1), read(1), read(5)), (0, 1, 4))
                self.assertEqual(read(5), 0)
                read(32)
                self.assertEqual(read(5), 14)
                read(97)
                self.assertEqual((read(5), read(32)), (24, 2 if walking else 0))
                if walking:
                    self.assertEqual((read(5), read(10)), (3, 2))
                    read(64 + 96)  # timestamps and starting position
                else:
                    self.assertEqual(read(5), 2)
                return struct.unpack("<3f", read(96).to_bytes(12, "little"))

            a.send(0x185, struct.pack("<I", bot), map_message=True)
            a.send(0x4db, struct.pack("<HIB", 0, aid, 1), map_message=True)
            for op in (0x7ff, 0x7f4, 0x247):
                shared(op)
            self.assertEqual(shared(0x937), struct.pack("<IIB", bot, 125, 0))
            shared(0x7fe)
            self.assertEqual(a.receive()[0], 0x804)
            self.assertLess(math.dist(bot_movement(True), START_POSITION), 0.01)
            self.assertLessEqual(math.dist(bot_movement(False), START_POSITION), 2.5)
            for hp in (975, 950):
                self.assertEqual(a.receive(), (0x92f, struct.pack("<II", aid, hp) + bytes(3)))
                self.assertEqual(b.receive(), (0x937, struct.pack("<IIB", aid, hp, 0)))

            # Escape the leash while both clients can still see the entire return.
            escape = (2, float_bits(70, *home[1:]), 97)
            a.send(0x637, movement(escape), map_message=True)
            self.assert_peer_moves(b, aid, 1000, True, [(0, 1200, 32), escape])
            self.assertLess(math.dist(bot_movement(True), home), 0.001)
            self.assertEqual(shared(0x937), struct.pack("<IIB", bot, 150, 0))
            self.assertLess(math.dist(bot_movement(False), home), 0.001)

    def assert_bag_item(self, read, guid, item_id, slot, count, reason, location=1):
        self.assertEqual((read(64), read(64), read(18), read(9), read(32), read(32)),
                         (guid, 0, item_id, location, slot, count))
        self.assertEqual(read(32+64+32+64+32+32+8+96+2*67+18+3+4+6+32), 0)
        self.assertEqual(read(6), reason)

    def loot_offer(self, client, item_id=8115, quality=1):
        op, body = client.receive()
        self.assertEqual(op, 0x262)
        read = BitFields(body).read
        source = read(32)
        self.assertEqual((read(6), read(18)), (5, 17482))
        op, body = client.receive()
        self.assertEqual(op, 0x7f2)
        read = BitFields(body).read
        self.assertEqual((read(32), read(32), read(1), read(32)), (source, 0, 0, 1))
        item = read(32)
        self.assertNotEqual(item, source)
        self.assertEqual((read(32), read(32), read(32), read(4)), (0, item_id, 1, 1))
        self.assertEqual((read(128), read(32), read(32)), (0, quality, 0))
        return source, item

    def assert_loot_removed(self, client, source, item, player):
        op, body = client.receive()
        self.assertEqual(op, 0x8a5)
        self.assertEqual(struct.unpack_from("<III", body), (source, player, item))
        self.assertEqual(client.receive(), (0x8a1, struct.pack("<I", source)))
        self.assertEqual(client.receive(), (0x355, struct.pack("<IB", source, 0)))

    def test_practice_bot_death_and_respawn(self):
        mysql((ROOT / "sql/local_practice_bot.sql").read_text(), self.database)
        # Exercise the exact threshold without a quest or party.
        mysql("INSERT INTO creature_kill_xp (template_id,amount) VALUES (50868,655)", self.database)
        home = (34, *START_POSITION[1:])
        mysql(f"UPDATE creature_spawn SET x=34,y={home[1]},z={home[2]} WHERE id=3", self.database)
        self.stop()
        self.start()
        self.create_account("observer@example.test", "observer password")

        def bot_create(client, health, body=None):
            if body is None:
                op, body = client.receive()
                self.assertEqual(op, 0x262)
            read = BitFields(body).read
            unit = read(32)
            self.assertEqual((read(6), read(18)), (0, 39994))
            read(16)  # objective and unit flags
            self.assertEqual((read(5), read(5), read(2), read(32)), (2, 0, 0, health))
            read(5+2+32+32)  # level stat and movement clock
            self.assertEqual((read(5), read(5)), (2, 2))
            position = struct.unpack("<3f", read(96).to_bytes(12, "little"))
            return unit, position

        def press(client, target):
            client.send(0x4db, struct.pack("<HIB", 0, target, 1), map_message=True)

        def rejected(client, target, reason):
            press(client, target)
            op, body = client.receive()
            self.assertEqual(op, 0x7fc)
            read = BitFields(body).read
            self.assertEqual((read(32), read(18), read(9)), (0, 38765, reason))

        with self.world_session() as a, self.world_session("observer@example.test", "observer password") as b:
            status, char_id = self.create(a, "Sparring Pilot")
            self.assertEqual(status, 3)
            mysql(f"UPDATE characters SET class=5 WHERE id={char_id}", self.database)
            self.assertEqual(self.create(b, "Sector Scout")[0], 3)
            attacker, observer = self.roster(a)[0][0], self.roster(b)[0][0]
            aid = self.assert_arrival(a, attacker)
            ready = struct.pack("<H", 5966)
            self.assertEqual(a(0xf2, ready, map_message=True)[0], 0x61)
            bot, pos = bot_create(a, 150)
            self.assertLess(math.dist(pos, home), 0.001)
            bid = self.assert_arrival(b, observer)  # stays loading until after the kill
            a.send(0x185, struct.pack("<I", bot), map_message=True)
            attacker_health = 1000
            for hp in range(125, -1, -25):
                if hp != 125:
                    time.sleep(1.05)  # Shred cooldown
                press(a, aid)
                op, body = a.receive()
                while op in (0x638, 0x92f):  # chase and retaliation between casts
                    if op == 0x92f:
                        unit, attacker_health = struct.unpack_from("<II", body)
                        self.assertEqual(unit, aid)
                    op, body = a.receive()
                self.assertEqual(op, 0x7ff)
                self.assertEqual(a.receive()[0], 0x7f4)
                op, body = a.receive()
                self.assertEqual(op, 0x247)
                read = BitFields(body).read
                self.assertEqual((read(6), read(32), read(32)), (3, 25, 25))
                read(4*32+1)
                self.assertEqual(read(1), int(hp == 0))
                self.assertEqual(a.receive(), (0x937, struct.pack("<IIB", bot, hp, hp == 0)))
                self.assertEqual(a.receive()[0], 0x7fe)
                if hp == 0:
                    death = (0x88c, struct.pack("<IBI", bot, 1, 0))
                    self.assertEqual(a.receive(), death)
                self.assertEqual(a.receive()[0], 0x804)
            source, item = self.loot_offer(a)
            self.assertEqual(a.receive(), (0x1ac, struct.pack("<5I", 655, 0, 0, 2, bot)))
            self.assertEqual(a.receive(), (0x938, struct.pack("<I", aid) + (10 | 2 << 5).to_bytes(5, "little")))
            attacker = (*attacker[:6], 2, *attacker[7:])
            rejected(a, aid, 0x6a)  # corpse cannot take another hit
            self.assertEqual(b(0xf2, ready, map_message=True)[0], 0x61)
            self.assert_peer_appears(a, bid, observer)
            self.assert_peer_appears(b, aid, attacker, health=attacker_health)
            corpse, pos = bot_create(b, 0)
            self.assertEqual(corpse, bot)
            self.assertGreater(math.dist(pos, home), 0.5)
            self.assertEqual(b.receive(), death)
            for client in (a, b):
                client.peer.settimeout(12)
                self.assertEqual(client.receive(), (0x355, struct.pack("<IB", bot, 0)))
            rejected(a, aid, 0x5b)  # despawn cleared the selection
            # The player's recovery and the creature's respawn have independent clocks.
            def recover_and_respawn(client, owner):
                hp = attacker_health
                spawn = None
                while hp < 1000 or spawn is None:
                    op, body = client.receive()
                    if op == 0x262:
                        self.assertIsNone(spawn)
                        spawn = bot_create(client, 150, body)
                    else:
                        self.assertEqual(op, 0x92f if owner else 0x937)
                        next_hp = min(hp + 10, 1000)
                        self.assertEqual(struct.unpack_from("<II", body), (aid, next_hp))
                        hp = next_hp
                return spawn

            replacement, pos = recover_and_respawn(a, True)
            self.assertNotEqual(replacement, bot)
            self.assertLess(math.dist(pos, home), 0.001)
            self.assertEqual(recover_and_respawn(b, False), (replacement, pos))
            # The drop outlives the corpse, belongs to its killer, and pays out once.
            request = struct.pack("<IIB", source, item, 0)
            b.send(0x14f, request, map_message=True)
            self.assertEqual(b(0xbf, b"\x01", map_message=True)[0], 0x92)
            b.send(0xbf, b"\x00", map_message=True)
            self.assertEqual(mysql("SELECT COUNT(*) FROM character_inventory", self.database).strip(), "0")
            op, body = a(0x1ad, map_message=True)
            self.assertEqual(op, 0x111)
            guid = struct.unpack_from("<Q", body)[0]
            self.assertGreaterEqual(guid, 2 << 32)
            self.assert_bag_item(BitFields(body).read, guid, 8115, 0, 1, 0xf)
            self.assert_loot_removed(a, source, item, aid)
            a.send(0x14f, request, map_message=True)
            rejected(a, bot, 0x5b)  # old runtime ID cannot address the new life
            press(a, replacement)
            for op in (0x7ff, 0x7f4, 0x247):
                self.assertEqual(a.receive()[0], op)
            self.assertEqual(a.receive(), (0x937, struct.pack("<IIB", replacement, 125, 0)))

        self.stop()
        self.start()
        with self.world_session() as a:
            self.assert_arrival(a, attacker, bag=[(guid, 8115, 0, 1)], xp=655)

    def test_bag_edits_survive_restart(self):
        def location(slot, bag=1):
            return bag | (slot << 9)

        def move(src, dst):
            return (location(src) | (location(dst) << 41)).to_bytes(11, "little")

        def split(guid, dst, count):
            return struct.pack("<Q", guid) + (location(dst) | (count << 41)).to_bytes(10, "little")

        def stack(item, count, reason):
            return 0x17f, struct.pack("<QIB", item, count, reason)

        def query(sql):
            return mysql(sql, self.database).strip()

        # Supply the stack limit from the same fixture used on the local realm.
        mysql((ROOT / "sql/local_practice_bot.sql").read_text(), self.database)
        with self.world_session() as a:
            _, owner = self.create(a, "Bag Pilot")
            _, other = self.create(a, "Other Pilot")
            record = self.roster(a)[0][0]
            self.assertEqual(record[0], owner)
            query("INSERT INTO character_inventory (character_id,bag_slot,item_id,stack_count) VALUES " +
                  f"({owner},0,8115,98),({owner},1,8115,12),({owner},2,8120,1),({other},0,8115,8)")
            first, second, odd, foreign = map(int, query("SELECT guid FROM character_inventory ORDER BY guid").split())
            # An old installation can still have receipts attached to the original stack.
            query(f"INSERT INTO character_loot_claim VALUES (UNHEX(REPEAT('ab',16)),{second})")
            query((ROOT / "sql/schema.sql").read_text())
            query((ROOT / "sql/schema.sql").read_text())
            bag = [(first, 8115, 0, 98), (second, 8115, 1, 12), (odd, 8120, 2, 1)]
            self.assert_arrival(a, record, bag=bag)
            a.send(0x149, location(0).to_bytes(6, "little"))  # still loading
            self.assertEqual(a(0xf2, bytes(2), map_message=True)[0], 0x61)
            self.assertEqual(a(0x17d, split(foreign, 3, 1)), (0x56a, struct.pack("<QI", 0, 0x1f)))
            for slot, count in ((3, 0), (3, 12), (2, 1), (16, 1)):
                self.assertEqual(a(0x17d, split(second, slot, count)),
                                 (0x56a, struct.pack("<QI", second, 0x1f)))
            self.assertEqual(a(0x149, location(0, bag=0).to_bytes(6, "little")),
                             (0x56a, struct.pack("<QI", 0, 0x1f)))

            op, body = a(0x17d, split(second, 3, 7), map_message=True)
            self.assertEqual(op, 0x111)
            new = struct.unpack_from("<Q", body)[0]
            self.assert_bag_item(BitFields(body).read, new, 8115, 3, 7, 0)
            self.assertEqual(a.receive(), stack(second, 5, 0))
            self.assertEqual(a(0x182, move(3, 0)), stack(first, 100, 0x15))
            self.assertEqual(a.receive(), stack(new, 5, 0x15))
            self.assertEqual(a(0x182, move(1, 3)), stack(new, 10, 0x15))
            self.assertEqual(a.receive(), (0x148, struct.pack("<QB", second, 0x15)))
            self.assertEqual(a(0x182, move(0, 15)), (0x569, struct.pack("<QQ", first, 0x10f)))
            self.assertEqual(a(0x182, move(15, 2)), (0x568, struct.pack("<QQQQ", first, 0x102, odd, 0x10f)))
            self.assertEqual(a(0x149, location(15).to_bytes(6, "little")),
                             (0x148, struct.pack("<QB", odd, 0x15)))
            self.assertEqual(query("SELECT character_id FROM character_loot_receipt"), str(owner))
            self.assertEqual(query(f"SELECT stack_count FROM character_inventory WHERE guid={foreign}"), "8")
        self.stop()
        self.start()
        with self.world_session() as a:
            self.assert_arrival(a, record, bag=[(first, 8115, 2, 100), (new, 8115, 3, 10)])

    def move_item(self, client, source, destination):
        fields = BitFields()
        for location, slot in (source, destination):
            fields.write(location, 9)
            fields.write(slot, 32)
        client.send(0x182, fields.bytes(), map_message=True)

    def test_emergency_reserves_with_equipped_shield(self):
        with self.world_session() as client:
            _, char = self.create(client, "Shield Pilot", creation_id=467)
            mysql(f"INSERT INTO character_experience VALUES ({char},43830)", self.database)
            guid = int(mysql(f"INSERT INTO character_inventory (character_id,bag_slot,item_id,stack_count) "
                             f"VALUES ({char},0,9635,1); SELECT LAST_INSERT_ID()", self.database))
            record, = self.roster(client)[0]
            me = self.assert_arrival(client, record, xp=43830, bag=[(guid,9635,0,1)])
            self.assertEqual(client(0xf2, bytes(2), map_message=True), (0x61, b""))
            self.bind(client, [18585])
            r = BitFields(self.until(client, 0x19d)).read
            self.assertEqual((r(3), r(2), r(6)), (0, 1, 1))
            self.move_item(client, (1,0), (0,15))
            self.assertEqual(self.until(client, 0x569), struct.pack("<QQ", guid, 15))
            self.assertEqual(self.until(client, 0x93a), struct.pack("<IBBff", me, 1, 41, 250, 250))
            r = BitFields(self.until(client, 0x938)).read
            self.assertEqual((r(32), r(5), r(32)), (me, 20, 0))
            client.send(0x9a, struct.pack("<IHIB", 101, 0, me, 1), map_message=True)
            r = BitFields(self.until(client, 0x938)).read
            self.assertEqual((r(32), r(5), r(32)), (me, 20, 250))
            r = BitFields(self.until(client, 0x938)).read
            self.assertEqual((r(32), r(5), r(32)), (me, 21, 1))
        with self.world_session() as client:
            record, = self.roster(client)[0]
            self.assert_arrival(client, record, xp=43830, bindings=[18585], equipped=[(guid,9635,15,1)],
                                shield=250, ratings=[(35,0), (36,0), (41,250)])

    def test_servicebot_equipment_and_power(self):
        for fixture in ("local_practice_bot", "local_practice_gear", "local_training_target"):
            mysql((ROOT / f"sql/{fixture}.sql").read_text(), self.database)
        mysql("UPDATE creature_template SET health=25 WHERE id=50868;"
              "UPDATE creature_spawn SET x=141 WHERE id=2", self.database)
        self.stop()
        self.start(private_workers=("_private",))
        pos = (145, -882, -417)
        implant = 88041
        slot = (0, 10)
        ratings = [(35, 20.0475), (36, 20.0475)]

        def enter(client, record, xp, **kwargs):
            me = self.assert_arrival(client, record, xp=xp, position=pos, yaw=1.5, **kwargs)
            client.send(0x635, struct.pack("<I", me), map_message=True)
            self.assertEqual(client(0xf2, struct.pack("<H",5966), map_message=True), (0x61,b""))
            npcs = {}
            for _ in range(2):
                r = BitFields(self.until(client, 0x262)).read
                unit = r(32)
                self.assertEqual(r(6), 0)
                npcs[r(18)] = unit
            return me, npcs[75108], npcs[39994]

        def shred(client, target, damage):
            client.send(0x4db, struct.pack("<HIB", 0, target, 1), map_message=True)
            r = BitFields(self.until(client, 0x247)).read
            self.assertEqual((r(6), r(32)), (3, damage))

        def moved(client, source, dest, value):
            self.move_item(client, source, dest)
            self.assertEqual(self.until(client, 0x569), struct.pack("<QQ", guid, dest[0] << 8 | dest[1]))
            self.assertEqual(self.until(client, 0x93a), struct.pack("<IBBffBff", me, 2, 35, value, value, 36, value, value))

        with self.world_session() as client:
            _, char = self.create(client, "Gear Pilot", creation_id=471)
            mysql(f"INSERT INTO character_locations VALUES ({char},3460,5966,145,-882,-417,1.5);"
                  f"INSERT INTO character_experience VALUES ({char},2860)", self.database)
            record, = self.roster(client, {char:(pos,1.5,5966)})[0]
            me, dummy, bot = enter(client, record, 2860)
            shred(client, bot, 25)
            self.until(client, 0x804)
            self.loot_offer(client)
            source, loot = self.loot_offer(client, implant, 5)
            client.send(0x14f, struct.pack("<IIB", source, loot, 1), map_message=True)
            item = self.until(client, 0x111)
            guid = struct.unpack_from("<Q", item)[0]
            self.assert_bag_item(BitFields(item).read, guid, implant, 0, 1, 0xf)
            self.assert_loot_removed(client, source, loot, me)
            self.move_item(client, (1,0), slot)
            self.assertEqual(self.until(client, 0x56a), struct.pack("<QI", guid, 0x1f))

        self.stop()
        mysql(f"UPDATE character_experience SET total_xp=4320 WHERE character_id={char}", self.database)
        spare = int(mysql(f"INSERT INTO character_inventory (character_id,bag_slot,item_id,stack_count) "
                          f"VALUES ({char},10,88041,1); SELECT LAST_INSERT_ID()", self.database))
        junk = int(mysql(f"INSERT INTO character_inventory (character_id,bag_slot,item_id,stack_count) "
                         f"VALUES ({char},11,8115,1); SELECT LAST_INSERT_ID()", self.database))
        other_items = [(spare,implant,10,1), (junk,8115,11,1)]
        self.start(private_workers=("_private",))
        with self.world_session() as client:
            record, = self.roster(client, {char:(pos,1.5,5966)})[0]
            me, dummy, _ = enter(client, record, 4320, bag=[(guid,implant,0,1), *other_items])
            self.move_item(client, (1,0), (0,16))  # synthetic starter weapon
            self.assertEqual(self.until(client, 0x56a), struct.pack("<QI", guid, 0x1f))
            moved(client, (1,0), slot, 20.0475)
            # A bag and an equipment slot can share the same index. Swaps preserve
            # both GUIDs and replacing one implant with another contributes power once.
            self.move_item(client, (1,10), slot)
            self.assertEqual(self.until(client, 0x568), struct.pack("<QQQQ", spare, 10, guid, 0x10a))
            self.move_item(client, slot, (1,11))
            self.assertEqual(self.until(client, 0x56a), struct.pack("<QI", spare, 0x1f))
            self.move_item(client, (1,10), slot)
            self.assertEqual(self.until(client, 0x568), struct.pack("<QQQQ", guid, 10, spare, 0x10a))
            saved = f"SELECT guid,location,bag_slot FROM character_inventory WHERE guid={guid}"
            self.assertEqual(mysql(saved, self.database).split(), [str(guid), "0", "10"])
            shred(client, dummy, 27)
            moved(client, slot, (1,3), 0)
            time.sleep(1.05)
            shred(client, dummy, 25)
            moved(client, (1,3), slot, 20.0475)

        self.stop()
        self.start(private_workers=("_private",))
        with self.world_session() as client:
            gear = dict(bag=other_items, equipped=[(guid,implant,10,1)], ratings=ratings)
            me, dummy, _ = enter(client, record, 4320, **gear)
            if not os.environ.get("WILDSTAR_TEST_STANDALONE"):
                send_say(client, 1, "!portal")
                self.assert_chat_accepted(client, 1, record[1], me)
                self.until(client, 0x639)
                me, dummy, _ = enter(client, record, 4320, transfer=True, **gear)
            shred(client, dummy, 27)

    def test_loot_range_stacking_and_bag_capacity(self):
        mysql((ROOT / "sql/local_practice_bot.sql").read_text(), self.database)
        mysql(f"UPDATE creature_spawn SET x=34,y={START_POSITION[1]},z={START_POSITION[2]} WHERE id=3;"
              "UPDATE creature_template SET health=25 WHERE id=50868", self.database)
        self.stop()
        self.start()
        with self.world_session() as a:
            _, char_id = self.create(a, "Loot Pilot")
            mysql(f"UPDATE characters SET class=5 WHERE id={char_id}", self.database)
            record = self.roster(a)[0][0]
            aid = self.assert_arrival(a, record)
            a.send(0x635, struct.pack("<I", aid), map_message=True)
            self.assertEqual(a(0xf2, struct.pack("<H", 5966), map_message=True)[0], 0x61)
            op, body = a.receive()
            self.assertEqual(op, 0x262)
            bot = struct.unpack_from("<I", body)[0]
            a.send(0x4db, struct.pack("<HIB", 0, bot, 1), map_message=True)
            for op in (0x7ff, 0x7f4, 0x247, 0x937, 0x7fe, 0x88c, 0x804):
                self.assertEqual(a.receive()[0], op)
            source, item = self.loot_offer(a)
            request = struct.pack("<IIB", source, item, 1)
            far = (2, float_bits(70, *START_POSITION[1:]), 97)
            a.send(0x637, movement(far), map_message=True)
            a.send(0x14f, request, map_message=True)
            a.send(0x1ad, map_message=True)
            self.assertEqual(a(0xbf, b"\x01", map_message=True)[0], 0x92)
            a.send(0xbf, b"\x00", map_message=True)
            self.assertEqual(mysql("SELECT COUNT(*) FROM character_inventory", self.database).strip(), "0")
            a.send(0x637, movement((2, float_bits(*START_POSITION), 97), clock=1100), map_message=True)
            values = ",".join(f"({char_id},{slot},8115,100)" for slot in range(16))
            mysql("INSERT INTO character_inventory (character_id,bag_slot,item_id,stack_count) VALUES " + values,
                  self.database)
            self.assertEqual(a(0x14f, request, map_message=True), (0x106, bytes([0x1b])))
            mysql(f"UPDATE character_inventory SET stack_count=99 WHERE character_id={char_id} AND bag_slot=5",
                  self.database)
            guid = int(mysql(f"SELECT guid FROM character_inventory WHERE character_id={char_id} AND bag_slot=5",
                             self.database))
            self.assertEqual(a(0x14f, request, map_message=True),
                             (0x17f, struct.pack("<QIB", guid, 100, 0xf)))
            self.assert_loot_removed(a, source, item, aid)
            self.assertEqual(mysql("SELECT SUM(stack_count) FROM character_inventory", self.database).strip(),
                             "1600")

    def test_player_death_and_holocrypt(self):
        mysql((ROOT / "sql/local_practice_bot.sql").read_text(), self.database)
        mysql("UPDATE creature_melee SET damage=1100 WHERE template_id=50868", self.database)
        self.stop()
        self.start()
        self.create_account("observer@example.test", "observer password")
        arena = (141.397, -881.608, -417.391)
        crypt = (121.1861, -880.52594, -448.56503)
        crypt_yaw = -1.6206311
        zone = struct.pack("<H", 5966)

        def packet(client, opcode):
            actual, body = client.receive()
            self.assertEqual(actual, opcode)
            return body

        def dialog(client, unit, dead):
            bits = BitFields(packet(client, 0x1b3)).read
            self.assertEqual((bits(32), bits(64), bits(1), bits(8), bits(65)),
                             (unit, 0, dead, 2 if dead else 0, 0))

        def death_state(client, unit, health):
            bits = BitFields(packet(client, 0x88c)).read
            self.assertEqual((bits(32), bits(1), bits(5), bits(32)), (unit, health == 0, 0, health))

        def pose(client, unit, pos, yaw):
            bits = BitFields(packet(client, 0x638)).read
            self.assertEqual((bits(32), bits(32), bits(1), bits(1), bits(5)), (unit, 0, 1, 1, 6))
            for kind, width, value in ((0, 32, 0), (10, 1, 0), (13, 1, 0), (24, 32, 0),
                                       (2, 97, float_bits(*pos)), (14, 97, float_bits(yaw, 0, 0))):
                self.assertEqual((bits(5), bits(width)), (kind, value))

        def owner_death(client, unit):
            death_state(client, unit, 0)
            dialog(client, unit, True)
            self.assertEqual(packet(client, 0x639), b"")
            pose(client, unit, arena, START_YAW)

        def resurrect(client, target, option=2):
            client.send(0x15a, struct.pack("<IBI", target, option, 0), map_message=True)

        def enter(client, record, dead=False):
            unit = self.assert_arrival(client, record, position=arena, health=0 if dead else 1000)
            client.send(0x635, struct.pack("<I", unit), map_message=True)
            self.assertEqual(client(0xf2, zone, map_message=True), (0x61, b""))
            return unit

        with self.world_session("observer@example.test", "observer password") as b:
            with self.world_session() as a:
                _, char_id = self.create(a, "Death Pilot")
                _, obs_id = self.create(b, "Crypt Scout")
                mysql(f"UPDATE characters SET class=5 WHERE id={char_id}", self.database)
                alpha, bravo = self.roster(a)[0][0], self.roster(b)[0][0]
                for cid in (char_id, obs_id):
                    mysql(f"INSERT INTO character_locations VALUES ({cid},3460,5966,"
                          f"{arena[0]},{arena[1]},{arena[2]},{START_YAW})", self.database)
                aid = enter(a, alpha)
                bot = struct.unpack_from("<I", packet(a, 0x262))[0]
                bid = enter(b, bravo)
                self.assert_peer_appears(a, bid, bravo, arena)
                self.assert_peer_appears(b, aid, alpha, arena)
                packet(b, 0x262)
                resurrect(a, aid)  # alive
                a.send(0x4db, struct.pack("<HIB", 0, bot, 1), map_message=True)
                for opcode in (0x7ff, 0x7f4, 0x247, 0x937, 0x7fe):
                    self.assertEqual(packet(a, opcode), packet(b, opcode))
                packet(a, 0x804)
                self.assertEqual(packet(a, 0x92f), struct.pack("<II", aid, 0) + bytes(3))
                self.assertEqual(packet(b, 0x937), struct.pack("<IIB", aid, 0, 1))
                owner_death(a, aid)
                death_state(b, aid, 0)
                pose(b, aid, arena, START_YAW)
                for c in (a, b):
                    self.assertEqual(packet(c, 0x937), struct.pack("<IIB", bot, 150, 0))
                    packet(c, 0x638)  # bot resets at home
                resurrect(a, bid)
                resurrect(a, aid, 1)
                a.send(0x637, movement((2, float_bits(*crypt), 97)), map_message=True)
                a.send(0x4db, struct.pack("<HIB", 0, bot, 1), map_message=True)
                failure = BitFields(packet(a, 0x7fc)).read
                self.assertEqual((failure(32), failure(18), failure(9)), (0, 38765, 0x39))
                self.assertEqual(mysql("SELECT character_id FROM character_deaths", self.database).strip(),
                                 str(char_id))
            self.assertEqual(packet(b, 0x355), struct.pack("<IB", aid, 0))

            with self.world_session() as a:
                aid = enter(a, alpha, dead=True)
                owner_death(a, aid)
                self.assert_peer_appears(a, bid, bravo, arena)
                self.assert_peer_appears(b, aid, alpha, arena, health=0)
                death_state(b, aid, 0)
                packet(a, 0x262)
                resurrect(a, aid)
                pose(a, aid, crypt, crypt_yaw)
                pose(b, aid, crypt, crypt_yaw)
                self.assertEqual(packet(a, 0x92f), struct.pack("<II", aid, 1000) + bytes(3))
                self.assertEqual(packet(b, 0x937), struct.pack("<IIB", aid, 1000, 0))
                for c in (a, b):
                    death_state(c, aid, 1000)
                dialog(a, aid, False)
                grant = BitFields(packet(a, 0x636)).read
                ticket = grant(32)
                self.assertNotEqual(ticket, aid)
                self.assertEqual((grant(1), grant(32)), (1, aid))
                self.assertEqual(mysql("SELECT COUNT(*) FROM character_deaths", self.database).strip(), "0")
                resurrect(a, aid)  # duplicate
                a.send(0x635, struct.pack("<I", aid), map_message=True)  # old grant
                a.send(0x637, movement((2, float_bits(*arena), 97)), map_message=True)
                a.send(0x635, struct.pack("<I", ticket), map_message=True)
                a.send(0x637, movement((24, 0, 32)), map_message=True)
                self.assert_peer_moves(b, aid, 1000, True, [(0, 1200, 32), (24, 0, 32)])
            packet(b, 0x355)
        with self.world_session() as a:
            self.assert_arrival(a, alpha, position=crypt, yaw=crypt_yaw)

    def test_world_entry(self):
        with self.world_session() as client:
            self.assertEqual(self.create(client, "First Pilot")[0], 3)
            status, char_id = self.create(client, "Second Pilöt", path=3, bones=[0x3f800000] * 64)
            self.assertEqual(status, 3)
        self.stop()
        self.start()
        with self.world_session() as first, self.world_session() as second:
            first.send(0x38c, struct.pack("<BIHH", 0x13, 8, 0x82d, 0))
            record = self.roster(first)[0][1]
            self.assertEqual(record[:2], (char_id, "Second Pilöt"))
            unit = self.assert_arrival(first, record)
            self.assertEqual(second(0x7dd, struct.pack("<Q", char_id)), (0x162, b"\x02"))
            first.send(0x635, struct.pack("<I", unit), map_message=True)
            first.send(0x63a, bytes(4), map_message=True)  # zone change during loading
            self.assertEqual(first(0xf2, bytes(2), map_message=True), (0x61, b""))
            first.send(0xf2, bytes(2), map_message=True)  # completion is sent only once
            self.assertEqual(first(0xbf, b"\x01", map_message=True), (0x92, bytes(285)))
            self.assertEqual(first(0xc0, map_message=True), (0x594, b"\x01"))
            other, saved = self.roster(first)[0]
            self.assertEqual(saved, record)
            next_unit = self.assert_arrival(second, saved, nested=True)
            self.assertNotEqual(next_unit, unit)
            # The original socket selects a different character while the first is occupied.
            other_unit = self.assert_arrival(first, other)
            self.assertNotIn(other_unit, (unit, next_unit))
            self.assertEqual(first(0xf2, bytes(2), map_message=True), (0x61, b""))
            self.assertEqual(first(0xbf, b"\x01", map_message=True), (0x92, bytes(285)))
            first.send(0xbf, b"\x00", map_message=True)  # cancel keeps this unit in the world
            first.send(0xc0, map_message=True)
            self.assertEqual(first(0xbf, b"\x01", map_message=True), (0x92, bytes(285)))
            self.assertEqual(first(0xc0, map_message=True), (0x594, b"\x01"))
            self.assertEqual(first(0x7dd, struct.pack("<Q", char_id)), (0x162, b"\x02"))
            # End this loading session with an orderly TCP shutdown before WorldReady.
            second.peer.shutdown(socket.SHUT_WR)
            self.assertEqual(second.stream.read(1), b"")
            self.assertNotEqual(self.assert_arrival(first, record), unit)
            self.assertEqual(first(0xf2, bytes(2), map_message=True), (0x61, b""))

    @unittest.skipIf(os.environ.get("WILDSTAR_TEST_STANDALONE"), "requires two World workers")
    def test_instance_portal_round_trip(self):
        self.stop()
        self.start(private_workers=("_private",))
        other = "observer@example.test"
        self.create_account(other, PASSWORD)
        position = (145, -882, -417)
        private_notice = "Entered the private test instance."
        public_notice = "Returned to the public instance."
        offline_notice = "The destination instance is offline."

        def notice(client, text):
            self.assert_chat_received(client, text, (0, ""), 0, channel=2)

        def ready(client, unit, text=None):
            self.assertEqual(client(0xf2, struct.pack("<H", 5966), map_message=True), (0x61, b""))
            client.send(0x635, struct.pack("<I", unit), map_message=True)
            if text:
                notice(client, text)

        def portal(client, record, unit):
            send_say(client, 1, "!portal")
            self.assert_chat_accepted(client, 1, record[1], unit)

        def destroyed(client, unit):
            self.assertEqual(client.receive(), (0x355, struct.pack("<IB", unit, 0)))

        with self.world_session() as a, self.world_session(other, PASSWORD) as b:
            self.create(a, "Alpha Pilot")
            self.create(b, "Bravo Pilot")
            alpha, = self.roster(a)[0]
            bravo, = self.roster(b)[0]
            for record in [alpha, bravo]:
                mysql(f"INSERT INTO character_locations VALUES ({record[0]},3460,5966,145,-882,-417,0)",
                      self.database)
            guid = int(mysql(f"INSERT INTO character_inventory (character_id,bag_slot,item_id,stack_count) "
                             f"VALUES ({alpha[0]},3,123,7); SELECT LAST_INSERT_ID()", self.database))
            bag = [(guid, 123, 3, 7)]
            aid = self.assert_arrival(a, alpha, position=position, yaw=0, bag=bag)
            bid = self.assert_arrival(b, bravo, position=position, yaw=0)
            ready(a, aid)
            ready(b, bid)
            self.assert_peer_appears(a, bid, bravo, position, 0)
            self.assert_peer_appears(b, aid, alpha, position, 0)

            def cross(to_private):
                portal(a, alpha, aid)
                if to_private:
                    destroyed(a, bid)
                    destroyed(b, aid)
                self.assertEqual(a.receive(), (0x639, b""))
                arriving = self.assert_arrival(a, alpha, position=position, yaw=0, bag=bag, transfer=True)
                ready(a, arriving, private_notice if to_private else public_notice)
                if not to_private:
                    self.assert_peer_appears(a, bid, bravo, position, 0)
                    self.assert_peer_appears(b, arriving, alpha, position, 0)
                return arriving

            aid = cross(True)
            subprocess.run([AUTH, "--grant-gm", ACCOUNT], check=True, capture_output=True,
                           env={**os.environ, "WILDSTAR_DB_NAME": self.database})
            for text in (".npc spawn 27379", ".npc move", ".npc wander 0"):
                self.assertIn("public realm", self.gm_command(a, alpha, aid, text)[0])
            self.assertEqual(mysql("SELECT COUNT(*) FROM creature_spawn", self.database).strip(), "0")
            send_say(a, 2, "Private room")
            self.assert_chat_accepted(a, 2, alpha[1], aid)
            send_whisper(a, 3, bravo[1], "Across instances")
            self.assert_chat_accepted(a, 3, bravo[1], aid, realm="")
            self.assert_chat_received(b, "Across instances", alpha, 0, channel=6)
            send_whisper(b, 4, alpha[1], "Still here")
            self.assert_chat_received(a, "Still here", bravo, 0, channel=6)
            self.assert_chat_accepted(b, 4, alpha[1], bid, realm="")
            aid = cross(False)
            aid = cross(True)

            self.private_worker.kill()
            self.private_worker.communicate(timeout=5)
            self.processes.remove(self.private_worker)
            self.assertEqual(a.stream.read(1), b"")
            portal(b, bravo, bid)
            notice(b, offline_notice)
            send_say(b, 5, "Public room still running")
            self.assert_chat_accepted(b, 5, bravo[1], bid)
            with self.world_session() as reconnect:
                self.assertEqual(reconnect(0x7dd, struct.pack("<Q", alpha[0])), (0x162, b"\x02"))
                self.start_private_worker()
                aid = self.assert_arrival(reconnect, alpha, position=position, yaw=0, bag=bag)
                ready(reconnect, aid, private_notice)
                portal(reconnect, alpha, aid)
                self.assertEqual(reconnect.receive(), (0x639, b""))
                aid = self.assert_arrival(reconnect, alpha, position=position, yaw=0, bag=bag, transfer=True)
                ready(reconnect, aid, public_notice)
                self.assert_peer_appears(b, aid, alpha, position, 0)
                self.assert_peer_appears(reconnect, bid, bravo, position, 0)

    @unittest.skipIf(os.environ.get("WILDSTAR_TEST_STANDALONE"), "requires private instances")
    def test_party_portal_and_shared_combat(self):
        mysql((ROOT / "sql/local_practice_bot.sql").read_text(), self.database)
        mysql("UPDATE creature_template SET health=50 WHERE id=50868;"
              "UPDATE creature_spawn SET x=145,y=-882,z=-417 WHERE id=3", self.database)
        self.stop()
        self.start(private_workers=("_first", "_second"))
        for account in ("bravo@example.test", "solo@example.test"):
            self.create_account(account, PASSWORD)
        pos = (145, -882, -417)
        ready = struct.pack("<H", 5966)

        def arrival(client, record, transfer=False):
            unit = self.assert_arrival(client, record, position=pos, yaw=0, transfer=transfer)
            client.send(0x635, struct.pack("<I", unit), map_message=True)
            self.assertEqual(client(0xf2, ready, map_message=True), (0x61, b""))
            return unit

        def bot_spawn(client):
            op, body = client.receive()
            self.assertEqual(op, 0x262)
            bits = BitFields(body)
            unit = bits.read(32)
            self.assertEqual((bits.read(6), bits.read(18)), (0, 39994))
            bits.read(16)
            self.assertEqual((bits.read(5), bits.read(5), bits.read(2), bits.read(32)), (2, 0, 0, 50))
            return unit

        def create(client, name):
            status, char_id = self.create(client, name)
            self.assertEqual(status, 3)
            mysql(f"UPDATE characters SET class=5 WHERE id={char_id};"
                  f"INSERT INTO character_locations VALUES ({char_id},3460,5966,145,-882,-417,0)", self.database)
            record, = self.roster(client, {char_id: (pos, 0, 5966)})[0]
            return record, arrival(client, record)

        def portal(client, record, unit, visible):
            send_say(client, 1, "!portal")
            self.assert_chat_accepted(client, 1, record[1], unit)
            for leaving in visible:
                self.assertEqual(client.receive(), (0x355, struct.pack("<IB", leaving, 0)))
            self.assertEqual(client.receive(), (0x639, b""))
            return arrival(client, record, transfer=True)

        def hit(caster, target, hp, observer=None):
            caster.send(0x4db, struct.pack("<HIB", 0, target, 1), map_message=True)
            hit_frames = [caster.receive() for _ in range(5)]
            self.assertEqual([op for op, _ in hit_frames], [0x7ff, 0x7f4, 0x247, 0x937, 0x7fe])
            self.assertEqual(hit_frames[3][1], struct.pack("<IIB", target, hp, hp == 0))
            if observer:
                self.assertEqual([observer.receive() for _ in range(5)], hit_frames)
            if not hp:
                death = (0x88c, struct.pack("<IBI", target, 1, 0))
                self.assertEqual(caster.receive(), death)
                self.assertEqual(observer.receive(), death)
            self.assertEqual(caster.receive()[0], 0x804)

        with (self.world_session() as a, self.world_session("bravo@example.test", PASSWORD) as b,
              self.world_session("solo@example.test", PASSWORD) as c):
            solo, cid = create(c, "Solo Pilot")
            cid = portal(c, solo, cid, [bot_spawn(c)])
            self.assert_chat_received(c, "Entered the private test instance.", (0, ""), 0, channel=2)
            solo_bot = bot_spawn(c)

            alpha, aid = create(a, "Alpha Pilot")
            public_bot = bot_spawn(a)
            bravo, bid = create(b, "Bravo Pilot")
            self.assert_peer_appears(a, bid, bravo, pos, 0)
            self.assert_peer_appears(b, aid, alpha, pos, 0)
            self.assertEqual(bot_spawn(b), public_bot)
            group = self.party_invite(a, b, [alpha], bravo[1])
            b.send(0x41a, struct.pack("<QB4x", group, 1))
            self.assert_invite_result(a, group, bravo[1], 2)
            for client, me in ((a, alpha), (b, bravo)):
                self.assert_party_roster(client, group, me, [alpha, bravo])
                self.assert_associations(client, group, [aid, bid])

            old = aid
            aid = portal(a, alpha, aid, [bid, public_bot])
            self.assertEqual(b.receive(), (0x355, struct.pack("<IB", old, 0)))
            self.assert_party_roster(a, group, alpha, [alpha, bravo])
            self.assert_associations(a, group, [aid])
            self.assert_chat_received(a, "Entered the party practice instance.", (0, ""), 0, channel=2)
            bot = bot_spawn(a)
            bid = portal(b, bravo, bid, [public_bot])
            self.assert_party_roster(b, group, bravo, [alpha, bravo])
            self.assert_associations(b, group, [bid])
            self.assert_chat_received(b, "Entered the party practice instance.", (0, ""), 0, channel=2)
            self.assert_peer_appears(b, aid, alpha, pos, 0)
            self.assert_associations(b, group, [aid])
            self.assertEqual(bot_spawn(b), bot)
            self.assert_peer_appears(a, bid, bravo, pos, 0)
            self.assert_associations(a, group, [bid])

            hit(a, bot, 25, b)
            hit(b, bot, 0, a)
            source, item = self.loot_offer(b)
            op, body = b(0x1ad, map_message=True)
            self.assertEqual(op, 0x111)
            guid = struct.unpack_from("<Q", body)[0]
            self.assert_bag_item(BitFields(body).read, guid, 8115, 0, 1, 0xf)
            self.assert_loot_removed(b, source, item, bid)
            hit(c, solo_bot, 25)
            self.assertEqual(mysql("SELECT character_id FROM practice_instance", self.database).strip(), str(solo[0]))
            self.assertEqual(mysql("SELECT character_id FROM character_private_instance", self.database).strip(),
                             str(solo[0]))

    def test_servicebot_quest_shared_credit_and_reward(self):
        for fixture in ("local_practice_bot", "local_servicebot_quest", "local_practice_xp"):
            mysql((ROOT / f"sql/{fixture}.sql").read_text(), self.database)
        # Ten independently killable Servicebots at the practice point exercise the native goal.
        pos = (145, -882, -417)
        mysql("UPDATE creature_template SET health=25 WHERE id=50868;"
              "UPDATE creature_spawn SET x=145,y=-882,z=-417 WHERE id=3;"
              "DELETE FROM creature_loot_template WHERE template_id=50868;"
              "INSERT INTO creature_spawn (id,template_id,realm,world,zone,x,y,z,yaw) VALUES " +
              ",".join(f"({i},50868,1,3460,5966,145,-882,-417,0)" for i in range(5, 14)), self.database)
        self.stop()
        split = not os.environ.get("WILDSTAR_TEST_STANDALONE")
        self.start(private_workers=("_private",) if split else ())
        bravo, solo = "bravo@example.test", "solo@example.test"
        for account in (bravo, solo):
            self.create_account(account, PASSWORD)

        def fields(*parts):
            bits = BitFields()
            for value, width in parts:
                bits.write(value, width)
            return bits.bytes()

        def create(client, name, faction, private=False):
            status, char_id = self.create(client, name)
            self.assertEqual(status, 3)
            mysql(f"UPDATE characters SET class=5,faction={faction} WHERE id={char_id};"
                  f"INSERT INTO character_locations VALUES ({char_id},3460,5966,145,-882,-417,0);" +
                  (f"INSERT INTO character_private_instance VALUES ({char_id})" if private else ""), self.database)
            return self.roster(client, {char_id: (pos, 0, 5966)})[0][0]

        def enter(client, record, state, progress=0, bag=(), tracked=True, xp=0):
            unit = self.assert_arrival(client, record, position=pos, yaw=0, bag=bag, xp=xp)
            client.send(0x635, struct.pack("<I", unit), map_message=True)
            self.assertEqual(client(0xf2, struct.pack("<H", 5966), map_message=True), (0x61, b""))
            op, body = client.receive()
            self.assertEqual(op, 0x35f)
            read = BitFields(body).read
            quest = 10045 if record[5] == 167 else 10108
            self.assertEqual(read(32), int(state == 3))
            if state == 3:
                self.assertEqual((read(15), read(1)), (quest, 0))
            self.assertEqual(read(32), int(state == 5))
            if state == 5:
                self.assertEqual((read(15), read(4)), (quest, state))
            self.assertEqual(read(32), int(state in (1, 2)))
            if state in (1, 2):
                self.assertEqual((read(15), read(4), read(32), read(32), read(32), read(32)),
                                 (quest, state, 0, 2 * tracked + 4 * (state == 2), 1, progress))
                self.assertEqual(read(64), 0)
            self.assertEqual(read(64), 0)
            return unit, quest

        def npcs(client):
            bots = []
            giver = None
            for _ in range(11):
                op, body = client.receive()
                self.assertEqual(op, 0x262)
                read = BitFields(body).read
                unit, kind, entry = read(32), read(6), read(18)
                self.assertEqual(kind, 0)
                if entry == 39994:
                    bots.append(unit)
                else:
                    self.assertEqual(entry, 47431)
                    giver = unit
            self.assertEqual(len(bots), 10)
            self.assertIsNotNone(giver)
            return giver, bots

        def talk(client, giver):
            self.assertEqual(client(0x7ea, struct.pack("<IB", giver, 0x25), map_message=True),
                             (0x357, struct.pack("<IB", giver, 0)))

        def accept(client, quest):
            client.send(0x35b, fields((300, 9), (0, 32), (quest, 15)), map_message=True)

        def state_change(quest, state):
            return 0x35c, fields((quest, 15), (state, 32), (0, 32))

        def turn_in(client, quest):
            client.send(0x35d, fields((quest, 15), (0, 15), (0, 1)), map_message=True)

        def expect_kill_xp(client, bot):
            # Nearby clients can receive movement, combat and corpse removal before the journal update.
            while True:
                op, body = client.receive()
                if op == 0x1ac:
                    self.assertEqual(body, struct.pack("<5I", 70, 0, 0, 2, bot))
                    return
                self.assertIn(op, (0x638, 0x7ff, 0x7f4, 0x247, 0x937, 0x7fe, 0x88c, 0x804, 0x355, 0x262))

        def progress_for(record):
            return mysql(f"SELECT progress FROM character_quest WHERE character_id={record[0]}", self.database).strip()

        with (self.world_session() as a, self.world_session(bravo) as b, self.world_session(solo) as c):
            spectator = create(c, "Solo Pilot", 166, private=split)
            cid, cq = enter(c, spectator, 5)
            if split:
                self.assert_chat_received(c, "Entered the private test instance.", (0, ""), 0, channel=2)
            cgiver, _ = npcs(c)
            talk(c, cgiver)
            accept(c, cq)
            self.assertEqual(c.receive(), state_change(cq, 1))

            alpha = create(a, "Alpha Pilot", 166)
            aid, aq = enter(a, alpha, 5)
            if not split:
                self.assert_peer_appears(a, cid, spectator, pos, 0)
            giver, bots = npcs(a)
            accept(a, aq)  # Requires a local dialog with Noelia.
            talk(a, giver)
            self.assertEqual(progress_for(alpha), "")
            accept(a, aq)
            self.assertEqual(a.receive(), state_change(aq, 1))
            accept(a, aq)
            turn_in(a, aq)
            talk(a, giver)  # Both duplicate acceptance and premature turn-in were ignored.

            partner = create(b, "Bravo Pilot", 167)
            bid, bq = enter(b, partner, 5)
            for _ in range(1 if split else 2):
                self.assertEqual([b.receive()[0] for _ in range(2)], [0x262, 0x8b8])
            self.assert_peer_appears(a, bid, partner, pos, 0)
            self.assertEqual(npcs(b), (giver, bots))
            talk(b, giver)
            accept(b, bq)
            self.assertEqual(b.receive(), state_change(bq, 1))
            group = self.party_invite(a, b, [alpha], partner[1])
            b.send(0x41a, struct.pack("<QB4x", group, 1))
            self.assert_invite_result(a, group, partner[1], 2)
            for client, me in ((a, alpha), (b, partner)):
                self.assert_party_roster(client, group, me, [alpha, partner])
                self.assert_associations(client, group, [aid, bid])

            if split:
                # A party member at the same coordinates on a different worker receives no credit.
                self.assertEqual(self.party_invite(a, c, [alpha, partner], spectator[1]), group)
                c.send(0x41a, struct.pack("<QB4x", group, 1))
                self.assert_invite_result(a, group, spectator[1], 2)
                for client in (a, b):
                    self.assertEqual(client.receive()[0], 0x405)
                self.assert_party_roster(c, group, spectator, [alpha, partner, spectator])
                self.assert_associations(c, group, [cid])

            for i, bot in enumerate(bots, 1):
                if i == 2 or i == 3:
                    point = (145, -831, -417) if i == 2 else pos
                    cmd = (2, float_bits(*point), 97)
                    b.send(0x637, movement(cmd, clock=i * 1000), map_message=True)
                    self.assertEqual(a.receive()[0], 0x638)
                if i > 1:
                    time.sleep(1.05)
                a.send(0x4db, struct.pack("<HIB", 0, bot, 1), map_message=True)
                expect_kill_xp(a, bot)
                if i != 2:
                    expect_kill_xp(b, bot)
                if i == 10:
                    alpha = (*alpha[:6], 2, *alpha[7:])
                    members = [alpha, partner] + ([spectator] if split else [])
                    for client, me in ((a, alpha), (b, partner)):
                        self.assert_party_roster(client, group, me, members)
                self.assertEqual(a.receive(), (0x361, fields((aq, 15), (0, 32), (i, 32))))
                if i != 2:
                    self.assertEqual(b.receive(), (0x361, fields((bq, 15), (0, 32), (i if i == 1 else i - 1, 32))))
            self.assertEqual(a.receive(), state_change(aq, 2))
            level_change = (0x938, fields((aid, 32), (10, 5), (2, 32)))
            for client in (a, b):
                self.assertEqual(client.receive(), level_change)
            self.assertEqual(mysql("SELECT character_id,total_xp FROM character_experience ORDER BY character_id",
                                   self.database).splitlines(), [f"{alpha[0]}\t700", f"{partner[0]}\t630"])
            self.assertEqual([progress_for(r) for r in (alpha, partner, spectator)], ["10", "9", "0"])
            b.send(0x364, fields((bq, 15), (0, 1)), map_message=True)
            # Fence the tracking change before stopping the services.
            b.send(0xbf, b"\x01", map_message=True)
            opcode, _ = b.receive()
            while opcode in (0x355, 0x262):  # corpse removal or respawn
                opcode, _ = b.receive()
            self.assertEqual(opcode, 0x92)

        self.stop()
        self.start()
        with self.world_session(bravo) as b:
            enter(b, partner, 1, 9, tracked=False, xp=630)
        self.stop()
        self.start()
        with self.world_session() as a:
            mysql("INSERT INTO character_inventory (character_id,bag_slot,item_id,stack_count) VALUES " +
                  ",".join(f"({alpha[0]},{slot},8115,100)" for slot in range(16)), self.database)
            full_bag = [tuple(map(int, row.split())) for row in mysql(
                f"SELECT guid,item_id,bag_slot,stack_count FROM character_inventory WHERE character_id={alpha[0]} "
                "ORDER BY bag_slot", self.database).splitlines()]
            enter(a, alpha, 2, 10, bag=full_bag, xp=700)
            giver, _ = npcs(a)
            talk(a, giver)
            turn_in(a, aq)
            self.assertEqual(a.receive(), (0x106, b"\x1b"))
            self.assertEqual(a(0x149, fields((1, 9), (0, 32)), map_message=True),
                             (0x148, struct.pack("<QB", full_bag[0][0], 0x15)))
            turn_in(a, aq)
            op, body = a.receive()
            self.assertEqual(op, 0x111)
            guid = struct.unpack_from("<Q", body)[0]
            self.assert_bag_item(BitFields(body).read, guid, 8115, 0, 1, 0xf)
            self.assertEqual(a.receive(), state_change(aq, 3))
            self.assertEqual(a.receive(), (0x1ac, struct.pack("<5I", 100, 0, 0, 3, 0)))
            turn_in(a, aq)
            talk(a, giver)
        self.stop()
        self.start()
        with self.world_session() as a:
            self.assertEqual(self.roster(a, {alpha[0]: (pos, 0, 5966)})[0], [alpha])
            enter(a, alpha, 3, bag=[(guid, 8115, 0, 1), *full_bag[1:]], xp=800)

    @unittest.skipIf(os.environ.get("WILDSTAR_TEST_STANDALONE"), "requires private instances")
    def test_isolated_servicebots_and_saved_instance_loot(self):
        mysql((ROOT / "sql/local_practice_bot.sql").read_text(), self.database)
        mysql("UPDATE creature_template SET health=25 WHERE id=50868", self.database)
        self.stop()
        self.start(private_workers=("_private",))
        self.create_account("bravo@example.test", PASSWORD)
        position = (145, -882, -417)
        ready = struct.pack("<H", 5966)
        private_notice = "Entered the private test instance."

        def enter(client, record, *, transfer=False, private=False, bag=()):
            unit = self.assert_arrival(client, record, position=position, yaw=1.5, bag=bag, transfer=transfer)
            client.send(0x635, struct.pack("<I", unit), map_message=True)
            self.assertEqual(client(0xf2, ready, map_message=True), (0x61, b""))
            if private:
                self.assert_chat_received(client, private_notice, (0, ""), 0, channel=2)
            op, body = client.receive()
            self.assertEqual(op, 0x262)
            bits = BitFields(body)
            bot = bits.read(32)
            self.assertEqual((bits.read(6), bits.read(18)), (0, 39994))
            return unit, bot

        def open_copy(client, name):
            status, char_id = self.create(client, name)
            self.assertEqual(status, 3)
            mysql(f"UPDATE characters SET class=5 WHERE id={char_id};"
                  f"INSERT INTO character_locations VALUES ({char_id},3460,5966,145,-882,-417,1.5)", self.database)
            record, = self.roster(client, {char_id: (position, 1.5, 5966)})[0]
            unit, bot = enter(client, record)
            send_say(client, 1, "!portal")
            self.assert_chat_accepted(client, 1, name, unit)
            self.assertEqual(client.receive(), (0x355, struct.pack("<IB", bot, 0)))
            self.assertEqual(client.receive(), (0x639, b""))
            unit, bot = enter(client, record, transfer=True, private=True)
            return record, unit, bot

        def kill_and_loot(client, unit, bot):
            client.send(0x4db, struct.pack("<HIB", 0, bot, 1), map_message=True)
            for op in (0x7ff, 0x7f4, 0x247, 0x937, 0x7fe, 0x88c, 0x804):
                self.assertEqual(client.receive()[0], op)
            source, item = self.loot_offer(client)
            op, body = client(0x1ad, map_message=True)
            self.assertEqual(op, 0x111)
            guid = struct.unpack_from("<Q", body)[0]
            self.assert_bag_item(BitFields(body).read, guid, 8115, 0, 1, 0xf)
            self.assert_loot_removed(client, source, item, unit)
            return guid

        with self.world_session() as a, self.world_session("bravo@example.test", PASSWORD) as b:
            alpha, aid, abot = open_copy(a, "Alpha Pilot")
            bravo, bid, bbot = open_copy(b, "Bravo Pilot")
            aguid = kill_and_loot(a, aid, abot)
            send_whisper(a, 2, bravo[1], "Mine is down")
            self.assert_chat_accepted(a, 2, bravo[1], aid, realm="")
            self.assert_chat_received(b, "Mine is down", alpha, 0, channel=6)
            bguid = kill_and_loot(b, bid, bbot)
            self.assertNotEqual(aguid, bguid)
            directory = "SELECT character_id,id,worker FROM practice_instance ORDER BY character_id"
            saved = mysql(directory, self.database)
            rows = [r.split() for r in saved.splitlines()]
            self.assertEqual([int(row[0]) for row in rows], [alpha[0], bravo[0]])
            self.assertNotEqual(rows[0][1], rows[1][1])
            self.assertEqual([row[2] for row in rows], [self.worker_name + "_private"] * 2)

        self.stop()
        self.start(private_workers=("_second", "_private"))
        with self.world_session() as a, self.world_session("bravo@example.test", PASSWORD) as b:
            enter(a, alpha, private=True, bag=[(aguid, 8115, 0, 1)])
            enter(b, bravo, private=True, bag=[(bguid, 8115, 0, 1)])
            self.assertEqual(mysql(directory, self.database), saved)
            # Both saved instances still belong to the original worker after reordering.
            self.private_worker.kill()
            self.private_worker.communicate(timeout=5)
            self.processes.remove(self.private_worker)
            self.assertEqual(a.stream.read(1), b"")
            self.assertEqual(b.stream.read(1), b"")

    @unittest.skipIf(os.environ.get("WILDSTAR_TEST_STANDALONE"), "requires a private worker pool")
    def test_existing_private_memberships_and_worker_placement(self):
        self.stop()
        self.start(private_workers=("_first", "_second"))
        self.create_account("bravo@example.test", PASSWORD)
        with self.world_session() as a, self.world_session("bravo@example.test", PASSWORD) as b:
            self.create(a, "Alpha Pilot")
            self.create(b, "Bravo Pilot")
            self.create(a, "Spare Pilot")
            alpha = self.roster(a)[0][0]
            bravo, = self.roster(b)[0]
            # Pre-directory saves contain only the character_private_instance marker.
            mysql("INSERT INTO character_private_instance SELECT id FROM characters", self.database)
            self.assert_arrival(a, alpha)
            self.assert_arrival(b, bravo)
            directory = "SELECT worker FROM practice_instance ORDER BY character_id"
            first, second = [self.worker_name + suffix for suffix in ("_first", "_second")]
            self.assertEqual(mysql(directory, self.database).splitlines(), [first, second])
            self.private_worker.kill()
            self.private_worker.communicate(timeout=5)
            self.processes.remove(self.private_worker)
            self.assertEqual(b.stream.read(1), b"")
            with self.world_session("bravo@example.test", PASSWORD) as roster:
                self.assertEqual(roster(0x7dd, struct.pack("<Q", bravo[0])), (0x162, b"\x02"))
            self.assertEqual(a(0xf2, bytes(2), map_message=True), (0x61, b""))
            self.assert_chat_received(a, "Entered the private test instance.", (0, ""), 0, channel=2)
            # A fresh fourth character would prefer the offline second worker.
            with self.world_session("bravo@example.test", PASSWORD) as roster:
                status, char_id = self.create(roster, "Reserve Pilot")
                self.assertEqual(status, 3)
                reserve = self.roster(roster)[0][-1]
                mysql(f"INSERT INTO character_private_instance VALUES ({char_id})", self.database)
                self.assert_arrival(roster, reserve)
                self.assertEqual(mysql(directory, self.database).splitlines(), [first, second, first])

    @unittest.skipIf(os.environ.get("WILDSTAR_TEST_STANDALONE"), "requires a separate World worker")
    def test_worker_restart_preserves_user_listener(self):
        position = (51.25, -848.5, -575.125)
        zone = 77
        with self.world_session() as player, self.world_session() as roster:
            status, char_id = self.create(player, "Cluster Pilot")
            self.assertEqual(status, 3)
            record = self.roster(player)[0][0]
            unit = self.assert_arrival(player, record)
            player.send(0x635, struct.pack("<I", unit), map_message=True)
            self.assertEqual(player(0xf2, struct.pack("<H", zone), map_message=True), (0x61, b""))
            player.send(0x637, movement((2, float_bits(*position), 97)), map_message=True)
            self.assertEqual(player(0xbf, b"\x01", map_message=True)[0], 0x92)

            self.worker_process.kill()
            self.worker_process.communicate(timeout=5)
            self.processes.remove(self.worker_process)
            self.assertEqual(player.stream.read(1), b"")
            self.assertEqual(self.roster(roster, {char_id: (position, START_YAW, zone)})[0][0], record)
            self.assertEqual(roster(0x7dd, struct.pack("<Q", char_id)), (0x162, b"\x02"))
            self.start_worker()
            self.assert_arrival(roster, record, position=position)
            self.assertEqual(roster(0xf2, bytes(2), map_message=True), (0x61, b""))

    def test_movement_and_position_persistence(self):
        with self.world_session() as client:
            status, char_id = self.create(client, "Mobile Pilot")
            self.assertEqual(status, 3)
            self.assertEqual(self.create(client, "Stationary Pilot")[0], 3)
        self.stop()
        self.start()

        position = (51.25, -848.5, -575.125)
        facing = 1.375
        zone = 77
        start = (START_POSITION, START_YAW, zone)
        moved = (position, facing, zone)
        pos_command = (2, float_bits(*position), 97)  # 96-bit vector, blend off
        turn_command = (14, float_bits(facing, 0, 0), 97)
        with self.world_session() as client, self.world_session() as observer:
            record = self.roster(client)[0][0]
            unit = self.assert_arrival(client, record)
            client.send(0x637, movement(pos_command), map_message=True)
            self.assertEqual(client(0xf2, struct.pack("<H", zone), map_message=True), (0x61, b""))
            client.send(0x637, movement(pos_command), map_message=True)  # still no control receipt
            self.assertEqual(client(0xbf, b"\x01", map_message=True)[0], 0x92)
            self.roster(observer, {char_id: start})
            client.send(0xbf, b"\x00", map_message=True)
            client.send(0x635, struct.pack("<I", unit), map_message=True)

            # A walk contains packed velocity and state as well as an absolute position.
            client.send(0x637, movement(pos_command, (8, 0, 49), (11, 0, 49), (24, 1, 32)),
                        map_message=True)
            client.send(0x637, movement(turn_command), map_message=True)
            # These coordinates are relative to a platform, including the following packet.
            client.send(0x637, movement((1, 123, 32), (2, float_bits(1, 2, 3), 97)), map_message=True)
            client.send(0x637, movement((14, float_bits(0, 0, 0), 97)), map_message=True)
            client.send(0x637, movement((1, 0, 32), (2, float_bits(float("nan"), 0, 0), 97)),
                        map_message=True)
            self.assertEqual(client(0xbf, b"\x01", map_message=True)[0], 0x92)
            # User's committed record is visible before logout; the other character stays at spawn.
            self.roster(observer, {char_id: moved})
            self.assertEqual(client(0xc0, map_message=True), (0x594, b"\x01"))
            self.assertEqual(self.roster(client, {char_id: moved})[0][0], record)

        self.stop()
        self.start()
        final_position = (57.875, -847, -577.5)
        with self.world_session() as client:
            unit = self.assert_arrival(client, record, position=position, yaw=facing)
            client.send(0x635, struct.pack("<I", unit), map_message=True)
            self.assertEqual(client(0xf2, bytes(2), map_message=True), (0x61, b""))
            client.send(0x63a, struct.pack("<I", zone | (81 << 15)), map_message=True)
            client.send(0x637, movement((2, float_bits(*final_position), 97)), map_message=True)
            # A truncated second command must leave the entire malformed batch unapplied.
            client.send(0x637, movement(pos_command, turn_command)[:-2], map_message=True)
            self.assertEqual(client.stream.read(1), b"")
        with self.world_session() as client:
            self.roster(client, {char_id: (final_position, facing, 81)})
            self.assert_arrival(client, record, position=final_position, yaw=facing)

    def test_independent_servers_and_ticket_lifetime(self):
        def try_ticket(grant):
            endpoint, account_id, secret = grant
            with socket.create_connection(endpoint, timeout=3) as sock, sock.makefile("rb") as stream:
                self.world_greeting(stream)
                sock.sendall(world_hello(account_id, secret, ACCOUNT))
                if not stream.peek(1):
                    return False
                self.assert_slots(stream, world_key(secret))
                return True

        with self.world_session() as connected:
            old = self.world_ticket()
            current = self.world_ticket()
            self.assertFalse(try_ticket(old))
            self.auth_process.terminate()
            self.auth_process.communicate(timeout=5)
            self.processes.remove(self.auth_process)
            # Auth is offline. The established realm socket and the pending ticket still work.
            self.assertEqual(self.create(connected, "Solo Pilot")[0], 3)
            with ThreadPoolExecutor(2) as pool:
                self.assertEqual(sorted(pool.map(try_ticket, [current, current])), [False, True])
            self.start_auth()
            expired = self.world_ticket()
            mysql("UPDATE realm_tickets SET expires_at=UTC_TIMESTAMP(6)", self.database)
            self.assertFalse(try_ticket(expired))
            self.assertEqual(self.roster(connected)[0][0][1], "Solo Pilot")

    def test_import_existing_sqlite_save(self):
        legacy = self.directory / "legacy.sqlite3"
        with sqlite3.connect(legacy) as db:
            db.executescript("""
                CREATE TABLE characters (id,realm,owner,name,name_key,creation_id,race,sex,class,
                                         faction,path,look_ids,look_values,bones);
                CREATE TABLE character_locations (character_id,world,zone,x,y,z,yaw);
            """)
            db.execute("INSERT INTO characters VALUES (47,1,?,?,?,?,1,0,1,166,2,?,?,?)",
                       (ACCOUNT, "Pilot Nïne", "pilot nïne", 1, bytes(4), bytes(4), bytes(4)))
            db.execute("INSERT INTO character_locations VALUES (47,3460,17,5.25,-8,51,1.25)")
        migration = subprocess.check_output([sys.executable, ROOT / "tools/import_sqlite.py", legacy], text=True)
        mysql(migration, self.database)
        with self.world_session() as client, self.world_session() as other:
            roster = self.roster(client, {47: ((5.25, -8, 51), 1.25, 17)})[0]
            self.assertEqual(roster[0], (47, "Pilot Nïne", 0, 1, 1, 166, 1, 2, [0]))
            # Two independent MySQL sessions contend for the single free slot.
            with ThreadPoolExecutor(2) as pool:
                results = list(pool.map(self.create, [client, other], ["Next Pilot", "Last Pilot"]))
            self.assertEqual(sorted(status for status, _ in results), [3, 9])
            self.assertGreater(max(char_id for _, char_id in results), 47)
            self.assert_arrival(client, roster[0], position=(5.25, -8, 51), yaw=1.25)

    def test_persistent_characters(self):
        bones = [0x3f800000, 0xbe800000]
        with self.world_session() as exchange:
            self.assertEqual(self.roster(exchange), ([], DEFAULT_TEMPLATES, 2))
            self.assertEqual(self.create(exchange, "Pilot Nine", creation_id=1234), (1, 0))
            self.assertEqual(self.create(exchange, "Pilot Nine", path=4), (1, 0))
            self.assertEqual(self.create(exchange, "Pilot Nine", bones=[0x7fc00000]), (1, 0))
            self.assertEqual(self.create(exchange, "Bad7 Name"), (10, 0))
            result, char_id = self.create(exchange, "Pilot Nïne", bones=bones)
            self.assertEqual(result, 3)
            self.assertGreater(char_id, 0)
            self.assertEqual(self.create(exchange, "pilot NÏNE"), (6, 0))
            expected = (char_id, "Pilot Nïne", 0, 1, 1, 166, 1, 2, bones)
            self.assertEqual(self.roster(exchange), ([expected], DEFAULT_TEMPLATES, 1))
            self.assertEqual(exchange(0x7dd, struct.pack("<Q", char_id + 1)), (0x162, bytes([2])))

        self.stop()
        self.start()
        with self.world_session() as exchange:
            self.assertEqual(self.roster(exchange), ([expected], DEFAULT_TEMPLATES, 1))
            opcode, realms = exchange(0x7a4)
            self.assertEqual(opcode, 0x761)
            summary = BitFields(realms[16 + len(wide(REALM_NAME)) + 29:])
            self.assertEqual((summary.read(14), summary.read(32)), (1, 1))
            result, second_id = self.create(exchange, "Second Pilot")
            self.assertEqual(result, 3)
            self.assertNotEqual(second_id, char_id)
            self.assertEqual(self.create(exchange, "Third Pilot"), (9, 0))
            self.assertEqual(self.roster(exchange)[2], 0)
        looks = mysql(f"SELECT HEX(look_ids),HEX(look_values) FROM characters WHERE id={char_id}",
                      self.database).strip().split()
        self.assertEqual([bytes.fromhex(value) for value in looks],
                         [struct.pack("<II", 8, 10), struct.pack("<II", 5, 9)])

        self.create_account("other@example.test", "other password")
        with self.world_session("other@example.test", "other password") as exchange:
            self.assertEqual(exchange(0x7dd, struct.pack("<Q", char_id)), (0x162, bytes([2])))
            self.assertEqual(self.roster(exchange), ([], DEFAULT_TEMPLATES, 2))
            self.assertEqual(self.create(exchange, "Pilot Nïne"), (6, 0))


if __name__ == "__main__":
    unittest.main()
