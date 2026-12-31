import argparse
import hashlib
import json
import os
import platform
import sqlite3
import struct
import subprocess
import tempfile
from contextlib import closing, contextmanager
from dataclasses import dataclass
from pathlib import Path


NAMES = ("..", ".", "owner.lock", "creating.40", "identity.40", "state.sqlite",
         "state.sqlite-journal", "state.sqlite-wal", "seal", "seal.next", "identity")
HEADER = struct.Struct("<BBqI")
FILE, WAL, SEAL = 5, 7, 8


def records(trace):
    with trace.open("rb") as stream:
        while header := stream.read(HEADER.size):
            code, file, offset, size = HEADER.unpack(header)
            payload = stream.read(size)
            if len(payload) != size:
                raise ValueError("short trace")
            yield chr(code), file, offset, payload


@dataclass(frozen=True)
class Change:
    op: str
    file: int
    node: int
    offset: int
    data: bytes
    owner: tuple[str, int]


class Volume:
    def __init__(self, initial):
        self.initial = initial
        self.names = {name: name for name in initial}
        self.changes = []
        self.device = set()
        self.stable = set()
        self.dirty = {}

    def apply(self, op, file, offset, data):
        if op in "sfR":
            return
        if op == "e":
            self.dirty.pop(("inode", self.names[file]), None)
            return
        if op in "SF":
            owner = ("dir", file) if file <= 1 else ("inode", self.names[file])
            self.device.update(self.dirty.pop(owner, ()))
            if op == "F":
                self.stable.update(self.device)
                self.device.clear()
            return
        if op == "c":
            self.names[file] = len(self.changes) + len(NAMES)
        node = self.names[file]
        if op == "u":
            del self.names[file]
        if op == "r":
            self.names[offset] = self.names.pop(file)
        owner = ("dir", 0 if file == 1 else 1) if op in "cur" else ("inode", node)
        self.dirty.setdefault(owner, []).append(len(self.changes))
        self.changes.append(Change(op, file, node, offset, data, owner))

    def image(self, selection):
        names = {name: name for name in self.initial}
        content = {name: bytearray(data) for name, data in self.initial.items()}
        for index, change in enumerate(self.changes):
            op, file, node = change.op, change.file, change.node
            take = 1 if index in self.stable else selection(index, change)
            if take == 0:
                continue
            if op == "c":
                names[file] = node
            elif op == "r":
                names.pop(file, None)
                names[change.offset] = node
            elif op == "u":
                names.pop(file, None)
            else:
                blob = content.setdefault(node, bytearray())
                start, data = change.offset, change.data
                if op == "t":
                    if start < len(blob):
                        del blob[start:]
                    else:
                        blob.extend(bytes(start - len(blob)))
                else:
                    if take == 2:
                        data = data[:len(data) // 2]
                    elif take == 3:
                        start += len(data) // 2
                        data = data[len(data) // 2:]
                    if data:
                        if len(blob) < start:
                            blob.extend(bytes(start - len(blob)))
                        blob[start:start + len(data)] = data
        if 1 not in names:
            return {}
        return {file: bytes(content.get(node, b"")) for file, node in names.items()}


def cut_images(volume):
    pending = [i for i in range(len(volume.changes)) if i not in volume.stable]
    yield "omitted", volume.image(lambda i, c: 0)
    yield "all", volume.image(lambda i, c: 1)
    for seed in (11, 97):
        def choose(i, c):
            digest = hashlib.blake2s(struct.pack("<II", seed, i)).digest()[0]
            return digest % (4 if c.op == "w" else 2)
        yield "mixed-" + str(seed), volume.image(choose)
    for tear in (2, 3):
        yield "torn-" + str(tear), volume.image(lambda i, c: tear if c.op == "w" else 1)
    yield "lost-unlinks", volume.image(lambda i, c: int(c.op != "u"))
    if len(pending) <= 3:
        bit = {index: 1 << shift for shift, index in enumerate(pending)}
        for mask in range(1 << len(bit)):
            yield "subset-" + str(mask), volume.image(lambda i, c: bool(mask & bit[i]))


def materialize(image, path):
    path.mkdir(exist_ok=True, mode=0o700)
    for child in path.iterdir():
        if child.name not in NAMES:
            raise ValueError(f"unexpected namespace file {child.name}")
        child.unlink()
    for file, data in image.items():
        if file > 1:
            target = path / NAMES[file]
            target.write_bytes(data)
            target.chmod(0o600)


@contextmanager
def installed(image, path):
    if image:
        materialize(image, path)
        yield
        return
    saved = path.with_name("retained-inode")
    path.rename(saved)
    try:
        yield
    finally:
        if path.exists():
            for item in path.iterdir():
                item.unlink()
            path.rmdir()
        saved.rename(path)


def dbstate(path):
    with closing(sqlite3.connect(path / NAMES[FILE])) as db:
        if db.execute("PRAGMA integrity_check").fetchall() != [("ok",)]:
            raise ValueError("SQLite integrity_check failed")
        if db.execute("PRAGMA foreign_key_check").fetchone() is not None:
            raise ValueError("unresolved foreign key")
        metadata, = db.execute("SELECT singleton,format,namespace,generation,parent,head FROM meta")
        singleton, version, namespace, gen, parent, head = metadata
        if version != 40:
            raise ValueError(f"unsupported namespace format {version}")
        if gen == 0 and (singleton != 1 or parent != bytes(32) or head != namespace or
                         not isinstance(head, bytes) or len(head) != 32):
            raise ValueError("invalid initial namespace head")
        attempts = {bytes(row[0]) for row in db.execute("SELECT id FROM records WHERE kind='attempt'")}
        body = hashlib.sha256()
        for line in sorted(db.iterdump()):
            if gen == 0 and line == "CREATE INDEX attempt_tasks ON records(task,id) WHERE kind='attempt';":
                continue
            if gen == 0 and line.startswith('INSERT INTO "meta" VALUES('):
                line = f"initial namespace format {version}"
            body.update(line.encode() + b"\n")
        return gen, parent, head, attempts, body.digest()


def sealed(data):
    if len(data) == 80 and data[:8] == b"AGNHD001":
        return int.from_bytes(data[8:16], "little"), data[16:48], data[48:80]
    if len(data) >= 112 and data[:8] == b"AGNHD002" and hashlib.sha256(data[:80]).digest() == data[80:112]:
        return int.from_bytes(data[8:16], "little"), data[16:48], data[48:80]
    return None


def invoke(probe, path, phase, shim=None, trace=None, ordering=None):
    env = dict(os.environ, PROTEAN_CRASH_PATH=str(path), PROTEAN_CRASH_MODE="crash", PROTEAN_CRASH_PHASE=phase)
    if ordering:
        env["PROTEAN_POWER_ORDERING"] = ordering
    if shim:
        env.update(DYLD_INSERT_LIBRARIES=str(shim), PROTEAN_POWER_TRACE=str(trace), PROTEAN_POWER_PATH=str(path))
    return subprocess.run([probe], env=env, capture_output=True, timeout=20, check=True).stdout


def image_key(image):
    return tuple((i, hashlib.sha256(data).digest()) for i, data in sorted(image.items()))


def read_image(path):
    if not path.exists():
        return {}
    return {1: b"", **{NAMES.index(child.name): child.read_bytes() for child in path.iterdir()}}


def check_trace(events, initial, path):
    volume = Volume(initial)
    for op, file, offset, data in events:
        if op != "o":
            volume.apply(op, file, offset, data)
    if volume.image(lambda i, c: 1) != read_image(path):
        raise ValueError("summed VFS and namespace operations differ from the live files")
    if not any(op == "F" for op, _, _, _ in events):
        raise ValueError("the trace contains no successful F_FULLFSYNC")


def compare(state, reference, floor, maximum, attempts, *, recreated=False):
    gen, parent, head, actual_attempts, digest = state
    if gen < floor or gen > maximum or not attempts <= actual_attempts:
        raise ValueError(f"lost acknowledgement/dispatch or invalid head: {gen} outside [{floor},{maximum}]")
    if gen == 0 and recreated and gen in reference:
        head = reference[gen][1]
    if reference.get(gen) != (parent, head, digest):
        raise ValueError(f"mixed transaction at generation {gen}")


def octets(value):
    if isinstance(value, str):
        return value.encode("utf-8")
    if not isinstance(value, list) or any(type(item) is not int for item in value):
        raise ValueError("expected a string or byte array")
    return bytes(value)


def inspect_cut(path, probe, image):
    with installed(image, path):
        data = json.loads(invoke(probe, path, "storage-open"))
        reopened = dbstate(path)
        mark = data["head"]
        if reopened[:3] != (mark["generation"], octets(mark["parent"]), octets(mark["digest"])):
            raise ValueError("head changed across close")
        return reopened


def states(trace, initial, scratch):
    volume = Volume(initial)
    reference = {}
    generations = {}
    for index, (op, file, offset, data) in enumerate(trace):
        if op == "o":
            continue
        volume.apply(op, file, offset, data)
        slot = sealed(data) if op == "w" and file in (SEAL, 9) else None
        if slot:
            image = volume.image(lambda i, c: 1)
            materialize(image, scratch)
            gen, parent, head, _, digest = dbstate(scratch)
            if (gen, parent, head) != slot:
                raise ValueError("seal trace disagrees with SQLite")
            reference[gen] = (parent, head, digest)
            generations[index] = gen
    return reference, generations


def replay(trace, path, probe, shim, scratch, initial=None, inherited=None, nested=True):
    initial = initial or {}
    reference, generations = states(trace, initial, scratch / "reference")
    if not generations and not inherited:
        raise ValueError("no seal writes captured")
    if inherited:
        if any(key in inherited[0] and inherited[0][key] != value for key, value in reference.items()):
            raise ValueError("recovery changed an existing generation")
        reference = {**inherited[0], **reference}
    volume = Volume(initial)
    pending, floor, attempts = 0, 0, set()
    if inherited:
        pending, floor, attempts = inherited[1], inherited[2], inherited[3].copy()
    cuts = reopens = second = observations = 0
    observed = b""
    visited = set()
    renamed = None
    for index, (op, file, offset, data) in enumerate(trace):
        if op == "o":
            before = observations
            observed += data
            while b"\n" in observed:
                line, observed = observed.split(b"\n", 1)
                if not line.startswith(b"{"):
                    continue
                event = json.loads(line)
                mark = event.get("ack", event.get("dispatch"))
                if mark:
                    gen = mark["generation"]
                    if gen not in reference or reference[gen][1] != octets(mark["digest"]):
                        raise ValueError("unbound observed head")
                    floor = max(floor, gen)
                    if "attempt" in event:
                        attempts.add(octets(event["attempt"]))
                    observations += 1
                if event.get("workload") in ("check", "ask") and event.get("sample", 0) > 0:
                    floor = max(floor, pending)
                    observations += 1
            if observations == before:
                continue
        if index in generations:
            pending = generations[index]
        if op == "r" and offset == SEAL:
            renamed = pending
        if op == "F" and file == 1 and renamed is not None:
            floor = max(floor, renamed)
            renamed = None
        if op == "F" and file == SEAL:
            floor = max(floor, pending)
        if op != "o":
            volume.apply(op, file, offset, data)
        if op not in "sfFo":
            continue
        cuts += 1
        maximum = min(max(reference, default=0), max(pending, floor) + 1)
        for pattern, image in cut_images(volume):
            key = image_key(image), floor, maximum, frozenset(attempts)
            if key in visited:
                continue
            visited.add(key)
            try:
                state = inspect_cut(path, probe, image)
                identified = 4 in image or NAMES.index("identity") in image
                recreated = image.get(2) != b"AGNREADY" and (3 in image or not identified)
                compare(state, reference, floor, maximum, attempts, recreated=recreated)
                reopens += 1
                if nested and ((6 in image and image[6][:8] != bytes(8) and len(image[6]) > 512)
                               or (state[0] > 0 and not any(
                                   slot and slot[0] == state[0]
                                   for slot in (sealed(image.get(SEAL, b"")[start:]) for start in (0, 65536))))):
                    materialize(image, path)
                    recovery_trace = scratch / "recovery-trace"
                    invoke(probe, path, "storage-open", shim, recovery_trace)
                    inner = replay(list(records(recovery_trace)), path, probe, shim, scratch, image,
                                   (reference, state[0], floor, attempts), nested=False)
                    second += inner["reopens"]
                    nested = False
            except Exception as exc:
                if isinstance(exc, subprocess.CalledProcessError):
                    detail = exc.stderr.decode(errors="replace")
                else:
                    detail = str(exc)
                raise RuntimeError(f"event {index} {op}/{NAMES[file]} {pattern}, floor={floor}: {detail}") from exc
    if not cuts:
        raise ValueError("no namespace sync reached")
    return dict(cuts=cuts, reopens=reopens, recovery_reopens=second, observations=observations)


def hot_journal(probe, path, shim, directory):
    gen, parent, head, attempts, digest = dbstate(path)
    subprocess.run(["uv", "run", "--no-project", "python", "-c", """
import os, sqlite3, sys
db = sqlite3.connect(sys.argv[1])
assert db.execute("PRAGMA journal_mode=DELETE").fetchone() == ("delete",)
db.execute("PRAGMA cache_size=2")
db.execute("BEGIN IMMEDIATE")
db.execute("UPDATE meta SET generation=generation+7")
for i in range(64):
    db.execute("INSERT INTO objects VALUES(randomblob(32),randomblob(4096))")
os._exit(0)
""", str(path / NAMES[FILE])], check=True, timeout=20)
    initial = read_image(path)
    if initial[6][:8] != bytes.fromhex("d9d505f920a163d7"):
        raise ValueError("fixture did not spill a hot journal")
    trace = directory / "hot-journal"
    invoke(probe, path, "storage-open", shim, trace)
    events = list(records(trace))
    check_trace(events, initial, path)
    if not any(op == "w" and file == FILE for op, file, _, _ in events):
        raise ValueError("no replay of hot pages observed")
    return replay(events, path, probe, shim, directory, initial,
                  ({gen: (parent, head, digest)}, gen, gen, attempts), nested=False)


def warm_reopen(probe, shim, directory, target):
    path = directory / ("warm-" + target)
    trace = directory / ("warm-trace-" + target)
    checkpoint = target in ("checkpoint", "truncate")
    if checkpoint:
        invoke(probe, path, "storage-effect", shim, directory / ("seed-" + target))
    initial = read_image(path)
    reply = json.loads(invoke(probe, path, "storage-warm-" + target, shim, trace))
    events = list(records(trace))
    check_trace(events, initial, path)
    expected_file = dict(ready=2, identity=4, checkpoint=FILE, truncate=WAL, seal=SEAL)[target]
    errors = [i for i, (op, file, _, _) in enumerate(events) if op == "e" and file == expected_file]
    if len(errors) != 1 or reply["replayed"] != (checkpoint or target == "seal"):
        raise ValueError("the single failed sync did not precede the expected reply")
    head = reply["ack"]
    expected = (head["generation"], octets(head["parent"]), octets(head["digest"]))
    task = octets(reply["task"])
    volume = Volume(initial)
    for i, (op, file, offset, data) in enumerate(events):
        if op == "o":
            if i <= errors[0]:
                raise ValueError("outward reply before sync failure")
            break
        volume.apply(op, file, offset, data)
    else:
        raise ValueError("no outward reply")
    image = volume.image(lambda i, c: 0)
    slot = 65536 * (head["generation"] % 2)
    if checkpoint and image.get(WAL, b""):
        raise ValueError("acknowledged recovery retained uncheckpointed WAL bytes")
    if image.get(2) != b"AGNREADY" or sealed(image.get(SEAL, b"")[slot:]) != expected or 3 in image:
        raise ValueError(f"warm {target} reply lacks its durable creation marker or matching seal")
    materialize(image, path)
    cold = json.loads(invoke(probe, path, "storage-open"))
    if cold["head"] != head:
        raise ValueError("cold reopen lost the acknowledged head")
    with closing(sqlite3.connect(path / NAMES[FILE])) as db:
        receipt = octets(reply["receipt"])
        row = db.execute("SELECT objects.body FROM operations JOIN tasks ON tasks.id=operations.task "
                         "JOIN objects ON objects.digest=operations.receipt "
                         "WHERE tasks.id=? AND operations.receipt=?", (task, receipt)).fetchone()
        if row is None or hashlib.sha256(row[0]).digest() != receipt:
            raise ValueError("cold reopen lost the acknowledged submission")
    return dict(generation=head["generation"], replayed=reply["replayed"], cold_receipt=True)


def stable_head(image, directory):
    with tempfile.TemporaryDirectory(dir=directory) as snapshot:
        path = Path(snapshot)
        materialize(image, path)
        with closing(sqlite3.connect(path / NAMES[FILE])) as db:
            return db.execute("SELECT generation,parent,head FROM meta").fetchone()


def refused_ordering(probe, shim, directory, target):
    path = directory / ("order-" + target)
    trace = directory / ("order-trace-" + target)
    phase = "storage-effect" if target == "wal" else "storage-open"
    invoke(probe, path, phase, shim, trace, ordering=target)
    events = list(records(trace))
    check_trace(events, {}, path)
    wanted = {"entry": 1, "ready": 2, "wal": WAL}[target]
    volume = Volume({})
    refused = cached = drained = witnessed = False
    for op, file, offset, data in events:
        if op == "R" and file == wanted:
            refused, cached, drained = True, False, False
        if op == "S" and file == wanted and refused:
            cached = True
        if op == "F" and cached:
            drained = True
        dependent = ((target == "entry" and op == "w" and file == 2 and data == b"AGNREADY") or
                     (target == "ready" and op == "u" and file == 3) or
                     (target == "wal" and op == "w" and file == SEAL and data[:8] == b"AGNHD002"))
        if dependent and refused:
            stable = volume.image(lambda *_: 0)
            if not drained:
                raise ValueError(f"{target} dependent write preceded a stable predecessor")
            if target == "entry" and sealed(stable.get(SEAL, b"")) != stable_head(stable, directory):
                raise ValueError("ready write preceded a durable seal")
            if target == "ready" and stable.get(2) != b"AGNREADY":
                raise ValueError("creation unlink preceded a durable ready marker")
            if target == "wal" and sealed(data) != stable_head(stable, directory):
                raise ValueError("seal write preceded its durable database head")
            witnessed, refused = True, False
        if op != "o":
            volume.apply(op, file, offset, data)
    if not witnessed:
        raise ValueError(f"missing {target} refusal and dependent write")
    return witnessed


def refused_full_sync(probe, shim, directory):
    path = directory / "refused"
    trace = directory / "refused-trace"
    invoke(probe, path, "storage-warm-refused", shim, trace)
    events = list(records(trace))
    check_trace(events, {}, path)
    if not any(op == "f" and file == WAL for op, file, _, _ in events):
        raise ValueError("no refused WAL full sync observed")
    result = replay(events, path, probe, shim, directory)
    result["ordered_refusals"] = {kind: refused_ordering(probe, shim, directory, kind)
                                  for kind in ("entry", "ready", "wal")}
    return result


def run_workload(args, directory, name):
    directory.mkdir()
    shim = directory.parent / "power.dylib"
    if name == "refused":
        return refused_full_sync(args.probe, shim, directory)
    if name == "warm":
        return {target: warm_reopen(args.probe, shim, directory, target)
                for target in ("ready", "seal", "identity", "checkpoint", "truncate")}
    trace = directory / "trace"
    path = directory / "state"
    if name == "effect":
        invoke(args.probe, path, "storage-effect", shim, trace)
    else:
        env = dict(os.environ, PAREDROS_SCALE_PATH=str(path), PAREDROS_SCALE_MODE="bench",
                   PAREDROS_BENCH_WORKLOAD=name, PAREDROS_BENCH_SAMPLES="1",
                   PAREDROS_BENCH_ALLOCATOR="safe", PAREDROS_BENCH_REALIZATION="direct",
                   PAREDROS_TEST_REALIZATION="direct", PAREDROS_TEST_COUNT_FALLBACKS="1",
                   DYLD_INSERT_LIBRARIES=str(shim), PROTEAN_POWER_TRACE=str(trace), PROTEAN_POWER_PATH=str(path))
        subprocess.run([args.scale], env=env, timeout=120, check=True)
    events = list(records(trace))
    check_trace(events, {}, path)
    result = replay(events, path, args.probe, shim, directory)
    if not result["observations"]:
        raise ValueError(f"no externally observed head in {name}")
    if name == "effect":
        result["hot_journal"] = hot_journal(args.probe, path, shim, directory)
    return result


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("probe", type=Path)
    parser.add_argument("--scale", type=Path)
    parser.add_argument("--workload", choices=("effect", "check", "ask", "warm", "refused"))
    args = parser.parse_args()
    if platform.system() != "Darwin" or platform.machine() != "arm64":
        parser.error("the full-sync syscall tracer requires native macOS arm64")
    if args.workload in ("check", "ask") and not args.scale:
        parser.error("check and ask require the candidate scale binary")
    with tempfile.TemporaryDirectory(prefix="protean-power-") as temp:
        base = Path(temp).resolve()
        subprocess.run(["nice", "-n", "15", "cc", "-Wall", "-Wextra", "-Werror", "-dynamiclib",
                        str(Path(__file__).with_name("power_shim.c")), "-o", str(base / "power.dylib")],
                       check=True)
        names = ("effect", "warm", "refused", "check", "ask") if args.scale else ("effect", "warm", "refused")
        for name in ([args.workload] if args.workload else names):
            print(json.dumps({name: run_workload(args, base / name, name)}), flush=True)
        if args.scale and not args.workload:
            subprocess.run(["uv", "run", "--no-project", "python",
                            str(Path(__file__).with_name("kill_matrix.py")), str(args.scale)],
                           check=True)


if __name__ == "__main__":
    main()
