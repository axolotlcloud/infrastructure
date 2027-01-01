#!/usr/bin/env python3
"""Pin and prefetch the remote bases and Helm charts of the Kubernetes apps.

An app with remote sources has a sources.lock.json with a hash for each one,
which the nixos/ flake (nixos/modules/checks.nix) fetches into the Nix store.

  update [--refresh] [APP...]
      Lock the sources of the given app directories, or of every app. Sources
      already locked keep their hashes; --refresh downloads and hashes them
      again, which shows whether upstream changed a published file.
  link [--allow-unlocked] ROOT [APP...]
      Point the apps in ROOT, a copy of the repository's kubernetes/, at the
      prefetched sources. Fails if a lock doesn't match its kustomizations.
      --allow-unlocked leaves sources without a lock entry remote.

Run from the repository root through .github/scripts/check-tools.sh.
"""

import argparse
import glob
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
from urllib.parse import parse_qs, urlsplit

LOCK = "sources.lock.json"
MODULE = "nixos/modules/checks.nix"
UPDATE = ".github/scripts/check-tools.sh .github/scripts/kubernetes-sources.py update"

# Git exports these to hooks. They would redirect Git and Nix to the index of
# the commit in progress.
for var in ("GIT_DIR", "GIT_INDEX_FILE", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_PREFIX"):
    os.environ.pop(var, None)


def kustomizations(root, apps):
    """Maps each app to its kustomizations, as {path: contents}."""
    files = {app: sorted(glob.glob(f"{root}/{app}/**/kustomization.yaml", recursive=True)) for app in apps}
    paths = [path for found in files.values() for path in found if "/charts/" not in path]
    if not paths:
        return {app: {} for app in apps}
    out = subprocess.run(["yq", "-o=json", "-I=0", ".", *paths], check=True, stdout=subprocess.PIPE, text=True).stdout
    docs = dict(zip(paths, map(json.loads, out.splitlines()), strict=True))
    return {app: {path: docs[path] for path in found if path in docs} for app, found in files.items()}


def parse_resource(entry):
    """Returns the source of a remote resource and the path inside it."""
    url = urlsplit(entry)
    query = parse_qs(url.query)
    if url.scheme == "https" and not query and url.path.endswith((".yaml", ".yml", ".json")):
        return {"type": "file", "url": entry}, ""
    repo = re.fullmatch(r"(/[^/]+/[^/]+?)(?:\.git)?(?:/+(.*))?", url.path)
    if url.scheme == "https" and repo and set(query) == {"ref"}:
        path = (repo[2] or "").strip("/")
        source = {"type": "git", "url": f"https://{url.netloc}{repo[1]}", "ref": query["ref"][0]}
        # Only the top-level directory is fetched: some repositories vendor a lot.
        return source | {"directory": path.split("/")[0]}, path
    sys.exit(f"Unsupported remote resource: {entry}\nUse an https:// file or https://HOST/OWNER/REPO/PATH?ref=TAG.")


def remote_resources(doc):
    for field in ("resources", "components", "bases"):
        entries = doc.get(field) or []
        for i, entry in enumerate(entries):
            if "://" in entry:
                yield entries, i, *parse_resource(entry)


def remote_charts(doc):
    for chart in doc.get("helmCharts") or []:
        if chart.get("repo"):
            yield chart, {"type": "chart"} | {key: str(chart[key]) for key in ("repo", "name", "version")}


def identity(source):
    """Identifies a source without its hash, as checks.nix does in its names."""
    return json.dumps({k: v for k, v in source.items() if k != "hash"}, sort_keys=True, separators=(",", ":"))


def required(docs):
    found = {}
    for doc in docs.values():
        for source in [s for *_, s, _ in remote_resources(doc)] + [s for _, s in remote_charts(doc)]:
            found[identity(source)] = source
    return found


def read_lock(app):
    try:
        with open(f"{app}/{LOCK}") as file:
            return json.load(file)
    except FileNotFoundError:
        return []


def write_lock(app, sources):
    path = f"{app}/{LOCK}"
    if sources:
        with open(path, "w") as file:
            file.write(json.dumps(sources, indent=2) + "\n")
        # Nix only sees files that Git knows about.
        subprocess.run(["git", "add", "--intent-to-add", path], check=True)
    elif os.path.exists(path):
        os.remove(path)
        subprocess.run(["git", "reset", "--quiet", "--", path], check=True)


def installable(app):
    return f"./nixos#kubernetes-sources.{os.path.basename(app)}"


def update(apps, refresh):
    docs = kustomizations(".", apps)
    before = {app: read_lock(app) for app in apps}
    locks = {}
    for app in apps:
        hashes = {} if refresh else {identity(s): s["hash"] for s in before[app]}
        locks[app] = [s | {"hash": hashes.get(key, "")} for key, s in sorted(required(docs[app]).items())]
    try:
        for app in apps:
            write_lock(app, locks[app])
        pending = [app for app in apps if any(not s["hash"] for s in locks[app])]
        if pending:
            # Nix reports the hash of each download whose hash is empty.
            build = subprocess.run(
                ["nix", "build", "--no-link", "--keep-going", *map(installable, pending)],
                stderr=subprocess.PIPE,
                text=True,
            )
            got = dict(re.findall(r"-source-([0-9a-f]{16})\.drv':\s+specified:\s+\S+\s+got:\s+(\S+)", build.stderr))
            for app in pending:
                for source in locks[app]:
                    source["hash"] = source["hash"] or got.get(hashlib.sha256(identity(source).encode()).hexdigest()[:16], "")
            missing = {identity(s) for app in pending for s in locks[app] if not s["hash"]}
            if missing:
                sys.exit("\n".join([build.stderr, "Couldn't fetch:", *sorted(missing)]))
    except BaseException:
        for app in apps:
            write_lock(app, before[app])
        raise
    for app in apps:
        write_lock(app, locks[app])
        if locks[app] != before[app]:
            print(f"Updated {app}/{LOCK}")


def prefetch(apps):
    """Returns the store directory with each app's sources, in lock order.
    Like check-tools.sh, keeps them as GC roots in the Git directory."""
    common = subprocess.run(
        ["git", "rev-parse", "--path-format=absolute", "--git-common-dir"], check=True, stdout=subprocess.PIPE, text=True
    ).stdout.strip()
    roots = os.path.join(common, "kubernetes-sources")
    os.makedirs(roots, exist_ok=True)
    subprocess.run(["find", roots, "-maxdepth", "1", "-type", "l", "-mtime", "+30", "-delete"], check=True)
    links = {}
    for app in apps:
        digest = hashlib.sha256()
        for path in (MODULE, f"{app}/{LOCK}"):
            with open(path, "rb") as file:
                digest.update(file.read())
        links[app] = os.path.join(roots, f"{os.path.basename(app)}-{digest.hexdigest()[:16]}")
    missing = [app for app in apps if not os.path.exists(links[app])]
    if missing:
        build = subprocess.run(
            ["nix", "build", "--no-link", "--print-out-paths", *map(installable, missing)],
            check=True,
            stdout=subprocess.PIPE,
            text=True,
        )
        built = {path.split("-kubernetes-sources-")[1]: path for path in build.stdout.split()}
        for app in missing:
            subprocess.run(["nix", "build", "--out-link", links[app], built[os.path.basename(app)]], check=True)
    for link in links.values():
        os.utime(link, follow_symlinks=False)
    return {app: os.path.realpath(link) for app, link in links.items()}


def link(root, apps, allow_unlocked):
    docs = kustomizations(root, apps)
    locks = {app: read_lock(app) for app in apps}
    if not allow_unlocked:
        stale = [app for app in apps if {identity(s) for s in locks[app]} != set(required(docs[app]))]
        if stale:
            sys.exit(
                "\n".join(
                    [f"{app}/{LOCK} doesn't match the app's kustomizations." for app in stale]
                    + [f"Run `{UPDATE} {' '.join(stale)}` and commit the result."]
                )
            )
    fetched = prefetch([app for app in apps if locks[app] and docs[app]])
    for app in fetched:
        paths = {identity(source): os.path.join(fetched[app], str(i)) for i, source in enumerate(locks[app])}
        for path, doc in docs[app].items():
            directory = os.path.realpath(os.path.dirname(path))
            for entries, i, source, inside in remote_resources(doc):
                if stored := paths.get(identity(source)):
                    # Kustomize only accepts relative paths to directories.
                    target = os.path.join(os.path.realpath(stored), inside)
                    entries[i] = os.path.relpath(target, directory)
            for chart, source in remote_charts(doc):
                if stored := paths.get(identity(source)):
                    # Where Kustomize looks before it pulls a chart.
                    pulled = os.path.join(directory, "charts", f"{chart['name']}-{chart['version']}")
                    shutil.rmtree(pulled, ignore_errors=True)
                    os.makedirs(os.path.dirname(pulled), exist_ok=True)
                    os.symlink(os.path.realpath(stored), pulled)
            with open(path, "w") as file:
                json.dump(doc, file)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    command = commands.add_parser("update")
    command.add_argument("--refresh", action="store_true")
    command.add_argument("apps", nargs="*")
    command = commands.add_parser("link")
    command.add_argument("--allow-unlocked", action="store_true")
    command.add_argument("root")
    command.add_argument("apps", nargs="*")
    args = parser.parse_args()
    apps = [app.rstrip("/") for app in args.apps] or sorted(filter(os.path.isdir, glob.glob("kubernetes/projects/*/*")))
    if args.command == "update":
        update(apps, args.refresh)
    else:
        link(args.root, apps, args.allow_unlocked)


if __name__ == "__main__":
    try:
        main()
    except subprocess.CalledProcessError as error:
        sys.exit(f"{' '.join(error.cmd[:2])} failed.")
