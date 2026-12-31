import argparse
import json
import os
import random
import signal
import subprocess
import tempfile
from pathlib import Path


STORAGE_ERRORS = ("RollbackDetected", "CorruptState", "StorageUnavailable", "InvalidState",
                  "UnsupportedStateFormat", "UnsafeStatePath", "ForeignNamespace", "RecoveryRequired")


def daemon(executable, env, seconds):
    with subprocess.Popen([executable], env=env, stdin=subprocess.DEVNULL,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as child:
        try:
            out, err = child.communicate(timeout=seconds)
            killed = False
        except subprocess.TimeoutExpired:
            child.kill()
            out, err = child.communicate(timeout=5)
            killed = child.returncode == -signal.SIGKILL
        return dict(attached='"daemon_attach_nanoseconds"' in out, checks=out.count('"empty_check"'),
                    storage_errors=[name for name in STORAGE_ERRORS if name in err],
                    fail=[line for line in err.splitlines() if "FAIL" in line or "panic" in line],
                    exit=child.returncode, killed=killed)


def passes(row):
    reopen = row["reopen"]
    return (all(kill["killed"] and not kill["fail"] and not kill["storage_errors"]
                for kill in row["kills"])
            and reopen["attached"] and not reopen["storage_errors"] and not reopen["fail"]
            and (reopen["killed"] or reopen["exit"] == 0))


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("scale", type=Path)
    parser.add_argument("--seeds", type=int, default=10)
    parser.add_argument("--kills", type=int, default=3)
    args = parser.parse_args()
    if args.seeds < 1 or args.kills < 1:
        parser.error("seeds and kills must be positive")
    passed = True
    for seed in range(args.seeds):
        with tempfile.TemporaryDirectory(prefix="protean-kill-") as directory:
            path = Path(directory).resolve() / "state"
            env = dict(os.environ, PAREDROS_SCALE_PATH=str(path), PAREDROS_SCALE_MODE="empty",
                       PAREDROS_EMPTY_REALIZATION="direct", PAREDROS_TEST_REALIZATION="direct",
                       PAREDROS_TEST_COUNT_FALLBACKS="1")
            subprocess.run([args.scale], env=dict(env, PAREDROS_EMPTY_PHASE="seed", PAREDROS_EMPTY_HISTORY="100"),
                           capture_output=True, check=True, timeout=120)
            env.update(PAREDROS_EMPTY_PHASE="daemon", PAREDROS_EMPTY_SAMPLES="31", PAREDROS_EMPTY_IDLE_POLLS="4")
            rng = random.Random(seed)
            row = dict(seed=seed, kills=[daemon(args.scale, env, rng.uniform(.15, .9)) for _ in range(args.kills)],
                       reopen=daemon(args.scale, env, 20))
            row["pass"] = passes(row)
            print(json.dumps(row), flush=True)
            passed &= row["pass"]
    return 0 if passed else 1


if __name__ == "__main__":
    raise SystemExit(main())
