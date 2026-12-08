"""Client side of the build-16042 STS handshake for the loopback integration test."""

import base64
from hashlib import sha256
import secrets
import struct
from xml.etree import ElementTree

N = int("eeaf0ab9adb38dd69c33f80afa8fc5e86072618775ff3c0b9ea2314c9c256576d674df7496ea81d3383b4813d692c6e0e0d5d8e250b98be48e495c1d6089dad15dc7d7b46154d6b6ce8ef4ad69b15d4982559b297bcf1885c529f566660e57ec68edbc3c05726cc02fd4cbf4976eaa9afd5138fe8376435b9fc61d2fc0eb06e3", 16)


def little(value):
    return value.to_bytes(max(1, (value.bit_length() + 7) // 8), "little")


def number(data):
    return int.from_bytes(data, "little")


def digest(data):
    return sha256(data).digest()


def hash_numbers(reverse, *values):
    message = bytearray()
    for value in values:
        message.extend(little(value))
        message.extend(bytes(-len(message) % 4))
    h = digest(message)
    if reverse:
        h = b"".join(h[i:i+4] for i in range(28, -1, -4))
    return number(h)


def blobs(*fields):
    return b"".join(struct.pack("<I", len(field)) + field for field in fields)


def unpack_blobs(xml):
    data = base64.b64decode(xml.findtext("KeyData"), validate=True)
    fields = []
    while data:
        size, = struct.unpack_from("<I", data)
        if size > len(data) - 4:
            raise ValueError("truncated key data")
        fields.append(data[4:4+size])
        data = data[4+size:]
    return fields


def answer(name, password, salt, public_b):
    salt, public_b = number(salt), number(public_b)
    private = secrets.randbits(256)
    public = pow(2, private, N)
    x = hash_numbers(True, salt, number(digest(f"{name}:{password}".encode())))
    scramble = hash_numbers(True, public, public_b)
    base = public_b - hash_numbers(True, N, 2) * pow(2, x, N)
    shared = little(pow(base, private + x * scramble, N))
    zero = shared.find(b"\0")
    count = len(shared) - zero if 0 <= zero < len(shared) - 4 else 4
    material = shared[::-1][:count // 2 * 2]
    key = bytes(v for pair in zip(digest(material[::2]), digest(material[1::2])) for v in pair)
    group = hash_numbers(False, N) ^ hash_numbers(False, 2)
    proof = hash_numbers(False, group, number(digest(name.encode())), salt, public, public_b, number(key))
    server_proof = hash_numbers(False, public, proof, number(key)).to_bytes(32, "little")
    packed = base64.b64encode(blobs(little(public), little(proof))).decode()
    return packed, server_proof, key


def rc4(key):
    state = list(range(256))
    j = 0
    for i in range(256):
        j = (j + state[i] + key[i % len(key)]) % 256
        state[i], state[j] = state[j], state[i]
    i = j = 0
    while True:
        i = (i + 1) % 256
        j = (j + state[i]) % 256
        state[i], state[j] = state[j], state[i]
        yield state[(state[i] + state[j]) % 256]


def crypt(data, stream):
    return bytes(b ^ next(stream) for b in data) if stream else data


class StsClient:
    def __init__(self, sock):
        self.socket = sock
        self.sequence = 0
        self.send_key = self.receive_key = None

    def request(self, path, body=""):
        self.sequence += 1
        data = body.encode()
        head = f"POST {path} STS/1.0\r\ns:{self.sequence}\r\nl:{len(data)}\r\n\r\n"
        return crypt(head.encode() + data, self.send_key)

    def send(self, path, body=""):
        self.socket.sendall(self.request(path, body))

    def receive(self, size):
        data = bytearray()
        while len(data) < size:
            chunk = self.socket.recv(size - len(data))
            if not chunk:
                raise EOFError("STS closed")
            data.extend(chunk)
        return crypt(data, self.receive_key)

    def reply(self, seq):
        head = bytearray()
        while not head.endswith(b"\r\n\r\n"):
            head.extend(self.receive(1))
        status, *lines = head.decode().strip().split("\r\n")
        headers = dict(line.split(":", 1) for line in lines)
        if headers["s"] != f"{seq}R":
            raise ValueError("wrong STS response sequence")
        return int(status.split()[1]), ElementTree.fromstring(self.receive(int(headers["l"])))
