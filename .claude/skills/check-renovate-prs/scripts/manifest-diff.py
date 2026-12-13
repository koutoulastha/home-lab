#!/usr/bin/env python3
"""Compare two directories of rendered Helm output, one resource at a time.

usage: python3 manifest-diff.py <old-dir> <new-dir> [max-lines-per-resource]

The output is quiet on purpose. It hides chart/version labels and checksum
annotations, prints every image change, prints CRDs as a single changed-line
count, and prints every other change line by line. A resource that only
changed its version labels prints nothing.
"""
import difflib
import glob
import os
import re
import sys

import yaml


class Loader(yaml.SafeLoader):
    pass


# Grafana dashboards and other embedded YAML carry tags like !!value that
# SafeLoader rejects; load any unknown tag as plain data.
def _any(loader, node):
    if isinstance(node, yaml.ScalarNode):
        return loader.construct_scalar(node)
    if isinstance(node, yaml.SequenceNode):
        return loader.construct_sequence(node)
    return loader.construct_mapping(node)


Loader.add_constructor(None, _any)

NOISE = re.compile(
    r"(helm\.sh/chart|app\.kubernetes\.io/version|\bchart:|checksum/|"
    r"operator\.prometheus\.io/version|appVersion|\"version\")"
)
IMAGE = re.compile(r"(image:|imageName:|value: (?!https?://)\S+/\S+:\S+)")


def load(directory):
    out = {}
    for path in sorted(glob.glob(os.path.join(directory, "*.yaml"))):
        # render-app.sh also writes doc-*.yaml (split Application files).
        if os.path.basename(path).startswith("doc-"):
            continue
        with open(path) as fh:
            for doc in yaml.load_all(fh, Loader=Loader):
                if not isinstance(doc, dict) or "kind" not in doc:
                    continue
                meta = doc.get("metadata") or {}
                out[(doc["kind"], meta.get("namespace", ""), meta.get("name"))] = doc
    return out


def main():
    old, new = load(sys.argv[1]), load(sys.argv[2])
    limit = int(sys.argv[3]) if len(sys.argv) > 3 else 20
    for key in sorted(set(old) - set(new)):
        print("REMOVED", *key)
    for key in sorted(set(new) - set(old)):
        print("ADDED  ", *key)
    for key in sorted(set(old) & set(new)):
        a = yaml.safe_dump(old[key], sort_keys=True).splitlines()
        b = yaml.safe_dump(new[key], sort_keys=True).splitlines()
        lines = [
            l for l in difflib.unified_diff(a, b, lineterm="", n=0)
            if l[:1] in "+-" and l[:3] not in ("+++", "---")
        ]
        if not lines:
            continue
        if key[0] == "CustomResourceDefinition":
            print(f"CRD     {key[2]} ({len(lines)} lines changed)")
            continue
        images = [l for l in lines if IMAGE.search(l)]
        other = [l for l in lines if not IMAGE.search(l) and not NOISE.search(l)]
        for l in images:
            print(f"IMAGE   {key[0]}/{key[2]}  {l.strip()[:180]}")
        if other:
            print(f"CHANGED {key[0]} {key[1]}/{key[2]} ({len(other)} lines)")
            for l in other[:limit]:
                print("   ", l[:200])
            if len(other) > limit:
                print(f"    ... {len(other) - limit} more")


if __name__ == "__main__":
    main()
