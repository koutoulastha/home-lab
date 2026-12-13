#!/usr/bin/env python3
"""Check every key our values files set against the chart's own defaults,
in the old and the new chart version. Catches renamed/removed values that a
render diff can miss (new default happens to equal ours, or the key is
deprecated but still honoured).

usage: python3 values-keys.py <main-application.yaml> <pr-application.yaml> <repo-root> [release-notes.md]

Run inside devbox (needs helm). Pulls each chart version into a temp dir;
subchart defaults are merged under their name/alias so keys like
`grafana.sidecar...` in kube-prometheus-stack resolve.

Output per chart source:
  GONE     key existed in old chart defaults, not in new  -> renamed/removed
  NOTES    a key we set is named in a release-note line about deprecation/removal/rename
  UNKNOWN  key in neither version's defaults (already ignored, or an
           undocumented key the templates read: check the template)
Keys under maps that are empty in the defaults (podAnnotations, env, ...)
are free-form and not reported.
"""
import io
import os
import re
import subprocess
import sys
import tarfile
import tempfile

import yaml

MISSING = object()


def docs(path):
    with open(path) as fh:
        return [d for d in yaml.safe_load_all(fh) if isinstance(d, dict)]


def chart_sources(app_file):
    out = []
    for doc in docs(app_file):
        if doc.get("kind") != "Application":
            continue
        spec = doc.get("spec", {})
        for src in spec.get("sources") or [spec.get("source") or {}]:
            if "chart" in src:
                vfs = (src.get("helm") or {}).get("valueFiles") or []
                out.append((doc["metadata"]["name"], src["repoURL"], src["chart"],
                            str(src["targetRevision"]), vfs))
    return out


def merge(a, b):
    if isinstance(a, dict) and isinstance(b, dict):
        r = dict(a)
        for k, v in b.items():
            r[k] = merge(r.get(k), v) if k in r else v
        return r
    return b


def chart_defaults(chart_dir):
    """values.yaml of a chart dir, with subchart defaults merged under their key."""
    with open(os.path.join(chart_dir, "values.yaml")) as fh:
        values = yaml.safe_load(fh) or {}
    aliases = {}
    meta_path = os.path.join(chart_dir, "Chart.yaml")
    if os.path.exists(meta_path):
        with open(meta_path) as fh:
            for dep in (yaml.safe_load(fh) or {}).get("dependencies") or []:
                aliases[dep["name"]] = dep.get("alias") or dep["name"]
    sub = os.path.join(chart_dir, "charts")
    if os.path.isdir(sub):
        for entry in sorted(os.listdir(sub)):
            p = os.path.join(sub, entry)
            if entry.endswith(".tgz"):
                with tarfile.open(p) as tf:
                    tmp = tempfile.mkdtemp()
                    tf.extractall(tmp, filter="data")
                p = os.path.join(tmp, os.listdir(tmp)[0])
            if not os.path.exists(os.path.join(p, "values.yaml")):
                continue
            with open(os.path.join(p, "Chart.yaml")) as fh:
                meta = yaml.safe_load(fh)
            if meta.get("type") == "library":
                # A library chart (bjw-s common under app-template) reads the
                # parent's values directly: its defaults apply at top level.
                values = merge(chart_defaults(p), values)
                continue
            key = aliases.get(meta["name"], meta["name"])
            values[key] = merge(chart_defaults(p), values.get(key) or {})
    return values


def pull(repo, chart, version):
    tmp = tempfile.mkdtemp()
    if repo.startswith("http"):
        cmd = ["helm", "pull", chart, "--repo", repo]
    else:
        cmd = ["helm", "pull", f"oci://{repo.rstrip('/')}/{chart}"]
    subprocess.run(cmd + ["--version", version, "--untar", "--untardir", tmp],
                   check=True, capture_output=True)
    return chart_defaults(os.path.join(tmp, os.listdir(tmp)[0]))


def leaves(d, prefix=()):
    if isinstance(d, dict) and d:
        for k, v in d.items():
            yield from leaves(v, prefix + (str(k),))
    else:
        yield prefix


def lookup(node, path):
    """'ok' if the path exists or ends in a free-form map, else 'missing'."""
    if not path or not isinstance(node, dict):
        return "ok"  # walked to the end, or into a scalar/list the chart takes whole
    key, rest = path[0], path[1:]
    if key in node:
        return lookup(node[key], rest)
    if not node:
        return "ok"  # an empty/None map in the defaults takes arbitrary keys
    # A map of maps (app-template's controllers.main, persistence.config, ...)
    # is a map of user-named entries: check our entry against each example.
    if all(isinstance(v, dict) for v in node.values()):
        if any(lookup(v, rest) == "ok" for v in node.values()):
            return "ok"
    return "missing"


def main():
    main_app, pr_app, root = sys.argv[1:4]
    notes = []
    if len(sys.argv) > 4:
        with open(sys.argv[4]) as fh:
            notes = [l for l in fh if re.search(r"deprecat|renam|remov|no longer|replaced", l, re.I)]
    old_srcs = {(s[0], s[2]): s for s in chart_sources(main_app)}
    for app, repo, chart, new_ver, vfs in chart_sources(pr_app):
        old = old_srcs.get((app, chart))
        if not old or old[3] == new_ver:
            continue
        ours = {}
        for vf in vfs:
            with open(os.path.join(root, vf.replace("$values/", "", 1))) as fh:
                ours = merge(ours, yaml.safe_load(fh) or {})
        old_def, new_def = pull(repo, chart, old[3]), pull(repo, chart, new_ver)
        print(f"== {app}: {chart} {old[3]} -> {new_ver} ({len(list(leaves(ours)))} keys set)")
        found = False
        unknown = []
        for path in leaves(ours):
            if not path:
                continue
            dotted = ".".join(path)
            o, n = lookup(old_def, path), lookup(new_def, path)
            if o == "ok" and n == "missing":
                print(f"GONE     {dotted}")
                found = True
            elif o == "missing" and n == "missing":
                unknown.append(dotted)
            # The leaf, the last two parts, and any distinctive (10+ char)
            # part below the top level: notes often name the parent
            # ("redirectTo"), not the leaf; the top level is usually the
            # (sub)chart's own name and matches everything.
            names = {path[-1], ".".join(path[-2:])} | {p for p in path[1:] if len(p) >= 10}
            for leaf in sorted(names):
                if len(leaf) > 3 and any(re.search(rf"\b{re.escape(leaf)}\b", l) for l in notes):
                    print(f"NOTES    {dotted} (named in a deprecation/removal note: grep '{leaf}' the notes)")
                    found = True
                    break
        # Same in both versions, so not caused by this bump; listed for
        # completeness (an undocumented key the templates still read, or
        # one that was already being ignored).
        for dotted in unknown:
            print(f"UNKNOWN  {dotted}")
        if not found:
            print("ok       no key we set was removed or named in a deprecation note")


if __name__ == "__main__":
    main()
