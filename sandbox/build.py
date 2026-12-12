"""Build the complete catalog, including an empty one after the last removal."""
import argparse
from decimal import Decimal, ROUND_CEILING
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess

from ruamel.yaml import YAML

INIT_REVISION = "746b05ae2effb3b50d2ea895afb8cd9bbe9f3a5b"
MIB = 1024**2
SCALE = {"": 0, "n": -9, "u": -6, "m": -3, "k": 3, "M": 6,
         "G": 9, "T": 12, "P": 15, "E": 18}


def size(value):
    match = re.fullmatch(r'([+]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+))([EPTGMK]i|[numkMGTPE]|[eE][+-]?\d+)?', str(value))
    if not match:
        raise ValueError(f"invalid quantity {value!r}")
    suffix = match[2] or ""
    n = Decimal(match[1])
    if suffix.endswith("i"):
        n *= 1024 ** ("KMGTPE".index(suffix[0]) + 1)
    else:
        exponent = SCALE[suffix] if suffix in SCALE else int(suffix[1:])
        if abs(exponent) > 1000:
            raise ValueError("quantity exponent out of range")
        n = n.scaleb(exponent)
    if not 0 < n <= 2**63 - 1:
        raise ValueError("size outside supported range")
    return int(n.to_integral_value(rounding=ROUND_CEILING))


def fields(obj, allowed):
    if not isinstance(obj, dict) or set(obj) - set(allowed):
        raise ValueError(f"expected only fields {allowed}")


def boolean(obj, key):
    value = obj.get(key, False)
    if type(value) is not bool:
        raise ValueError(f"{key} must be a boolean")
    return value


def definition(path):
    name = path.stem
    if not re.fullmatch(r"[a-z0-9][a-z0-9-]{0,62}", name):
        raise ValueError(f"invalid environment ID {name}")
    recipe = YAML(typ="safe").load(path)
    fields(recipe, ["source_image", "resources", "workspace", "network"])
    source = recipe["source_image"]
    if not re.fullmatch(r"[a-z0-9][^\s@]*@sha256:[0-9a-f]{64}", source):
        raise ValueError("source_image must include its digest")
    resources, ws, net = recipe["resources"], recipe["workspace"], recipe.get("network", {})
    fields(resources, ["cpu", "memory", "root"])
    fields(ws, ["size", "persist"])
    fields(net, ["enabled"])
    cpu = resources["cpu"]
    if type(cpu) is not int or cpu < 1:
        raise ValueError("cpu must be a positive integer")
    return dict(source_image=source, cpu=cpu, memory_mib=(size(resources["memory"])+MIB-1)//MIB,
                root_bytes=size(resources["root"]), workspace_bytes=size(ws["size"]),
                persist=boolean(ws, "persist"), network=boolean(net, "enabled"))


def digest(path):
    h = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024**2), b""):
            h.update(chunk)
    return h.hexdigest()


def build(out, revision):
    out.mkdir(parents=True, exist_ok=True)
    environments = {}
    for path in sorted(Path("environments").glob("*.yaml")):
        data = definition(path)
        disk = out / (path.stem + ".ext4")
        # Use the same byte allocation as the host. The converter builds whole MiB.
        mib = (data["root_bytes"] + MIB - 1) // MIB
        subprocess.run(["scripts/docker-to-rootfs.sh", data["source_image"], str(disk),
                        str(mib), "sandbox/fixture", os.environ["FC_INIT_BIN"], "linux/amd64"],
                       check=True, env={**os.environ, "FIREWORK_ROOTFS_APP": "/usr/local/bin/workspace-fixture"})
        sha = digest(disk)
        disk.rename(out / sha)
        environments[path.stem] = {**data, "platform": "linux/amd64", "root_sha256": sha,
                                   "root_image_bytes": mib*MIB, "init_commit": INIT_REVISION,
                                   "init_sha256": digest(Path(os.environ["FC_INIT_BIN"]))}
    (out / "catalog.json").write_text(json.dumps(dict(version=1, revision=revision,
                                                      environments=environments), sort_keys=True))


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("output", type=Path)
    parser.add_argument("revision")
    args = parser.parse_args()
    build(args.output, args.revision)
