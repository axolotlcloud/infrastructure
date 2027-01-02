#!/usr/bin/env python3
"""Check custom resources against the CRDs on the base branch.

Argo CD dry-runs every existing resource of an app against the cluster's
schemas before it syncs anything. A CR that uses a field or version its CRD
gains in the same change fails that dry-run and blocks the whole app. This
renders each app the way Argo CD does, at the base ref and in the working
tree, and validates every custom resource in the working tree against the CRDs
the affected apps render at the base. Existing custom resources are also checked
against the working tree's CRDs, which catches a CRD change that drops a field
or version they still use.

Reads app directories from the arguments or, without arguments, from stdin.
The base ref is $KUBERNETES_BASE_REF, else origin/main, else main. Run from the
repository root.
"""

import json
import os
import shutil
import subprocess
import sys
import tarfile
import tempfile

# Git exports these to hooks. Without unsetting them, kustomize's clones of
# remote bases run against this repository instead.
for var in ("GIT_DIR", "GIT_INDEX_FILE", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_PREFIX"):
    os.environ.pop(var, None)


def base_ref():
    """Returns the base commit. CI sets KUBERNETES_BASE_REF to the pull
    request's base; locally, origin/main is closest to what the cluster runs."""
    env = os.environ.get("KUBERNETES_BASE_REF")
    for ref in [env] if env else ["origin/main", "main"]:
        found = subprocess.run(
            ["git", "rev-parse", "--verify", "--quiet", f"{ref}^{{commit}}"],
            capture_output=True,
            text=True,
        )
        if found.returncode == 0:
            return found.stdout.strip()
    sys.exit(f"Can't find the base ref {env or 'origin/main'}. Fetch it or set KUBERNETES_BASE_REF.")


def sources_script():
    return os.path.abspath(os.path.join(os.path.dirname(__file__), "kubernetes-sources.py"))


def lock_bytes(root, app):
    path = os.path.join(root, app, "sources.lock.json")
    try:
        with open(path, "rb") as file:
            return file.read()
    except FileNotFoundError:
        return None


def render(root, app, offline=False, lock_root=None, allow_unused=False):
    """Returns an app's objects as kustomize builds them, or None on failure."""
    if offline:
        cmd = [sys.executable, sources_script(), "render"]
        if allow_unused:
            cmd.append("--allow-unused")
        if lock_root is not None:
            cmd.extend(["--lock-root", lock_root])
        cmd.extend([root, app])
    else:
        cmd = ["kustomize", "build", "--enable-helm", "--load-restrictor", "LoadRestrictionsNone", os.path.join(root, app)]
    build = subprocess.run(cmd, capture_output=True, text=True, cwd=None if offline else root)
    if build.returncode != 0:
        sys.stderr.write(build.stderr)
        return None
    docs = subprocess.run(
        ["yq", "-o=json", "-I=0", "select(. != null)"],
        input=build.stdout,
        check=True,
        capture_output=True,
        text=True,
    ).stdout
    return [json.loads(line) for line in docs.splitlines() if line.strip()]


# Kubernetes API groups. CRDs can't use them, apart from groups approved
# through the API review process, such as gateway.networking.k8s.io.
BUILTIN_GROUPS = {
    "admissionregistration.k8s.io",
    "apiextensions.k8s.io",
    "apiregistration.k8s.io",
    "authentication.k8s.io",
    "authorization.k8s.io",
    "certificates.k8s.io",
    "coordination.k8s.io",
    "discovery.k8s.io",
    "events.k8s.io",
    "flowcontrol.apiserver.k8s.io",
    "internal.apiserver.k8s.io",
    "networking.k8s.io",
    "node.k8s.io",
    "rbac.authorization.k8s.io",
    "resource.k8s.io",
    "scheduling.k8s.io",
    "storage.k8s.io",
    "storagemigration.k8s.io",
}


def builtin(group):
    return "." not in group or group in BUILTIN_GROUPS


def group_kind(obj):
    api = obj.get("apiVersion", "")
    return (api.split("/", 1)[0] if "/" in api else "", obj.get("kind", ""))


def identity(obj):
    meta = obj.get("metadata", {})
    return (*group_kind(obj), meta.get("namespace", ""), meta.get("name", ""))


def undeclared(value, schema, path):
    """Lists the fields under value that a structural schema doesn't declare."""
    if not isinstance(schema, dict):
        return []
    out = []
    if isinstance(value, dict):
        props = schema.get("properties")
        extra = schema.get("additionalProperties")
        for key, child in value.items():
            # Embedded resources may declare metadata without its fields.
            if schema.get("x-kubernetes-embedded-resource") and key in ("apiVersion", "kind", "metadata"):
                continue
            elif props is not None and key in props:
                out += undeclared(child, props[key], f"{path}.{key}")
            elif isinstance(extra, dict):
                out += undeclared(child, extra, f"{path}.{key}")
            elif extra is True or schema.get("x-kubernetes-preserve-unknown-fields"):
                continue
            elif props is None and schema.get("type") != "object":
                continue
            else:
                out.append(f"{path}.{key}")
    elif isinstance(value, list) and isinstance(schema.get("items"), dict):
        for i, child in enumerate(value):
            out += undeclared(child, schema["items"], f"{path}[{i}]")
    return out


def problems(obj, crd, at):
    """Maps each way a custom resource doesn't fit a CRD to its message."""
    version = obj["apiVersion"].split("/", 1)[1]
    served = {v["name"]: v for v in crd["spec"]["versions"] if v.get("served")}
    if version not in served:
        return {"version": f"version {version} isn't served by the CRD {at} (serves {', '.join(served) or 'none'})"}
    schema = served[version].get("schema", {}).get("openAPIV3Schema")
    top = {k: v for k, v in obj.items() if k not in ("apiVersion", "kind", "metadata")}
    return {field: f"{field} isn't declared by the CRD {at}" for field in undeclared(top, schema, "")}


def main():
    apps = [a for a in (sys.argv[1:] or sys.stdin.read().split()) if a]
    if not apps:
        print("No Kubernetes apps affected.")
        return 0

    base = base_ref()
    short = base[:12]
    print(f"Base: {short}")
    if subprocess.run([sys.executable, sources_script(), "prefetch", *apps]).returncode != 0:
        sys.exit("Can't prefetch Kubernetes sources.")
    tmp = tempfile.mkdtemp()
    try:
        archive = subprocess.Popen(
            ["git", "archive", base, "--", ".", ":!talos/secrets.yaml", ":!network/terraform.tfvars"],
            stdout=subprocess.PIPE,
        )
        with tarfile.open(fileobj=archive.stdout, mode="r|") as tar:
            tar.extractall(tmp, filter="data")
        if archive.wait() != 0:
            sys.exit(f"git archive {short} failed.")

        head_objs, base_crds, base_ids, failed = {}, {}, set(), []
        for app in apps:
            objs = render(".", app, offline=True)
            if objs is None:
                print(f"{app}: kustomize build failed")
                failed.append(app)
                continue
            head_objs[app] = objs
            base_app = os.path.join(tmp, app)
            if not os.path.isdir(base_app):
                continue
            # Render the base offline too when its sources.lock.json matches HEAD.
            base_lock, head_lock = lock_bytes(tmp, app), lock_bytes(".", app)
            if base_lock == head_lock:
                base_objs = render(tmp, app, offline=True, lock_root=".", allow_unused=True)
            else:
                base_objs = render(tmp, app, offline=False)
            if base_objs is None:
                print(f"{app}: kustomize build failed at {short}")
                failed.append(app)
                continue
            for obj in base_objs:
                base_ids.add(identity(obj))
                if obj.get("kind") == "CustomResourceDefinition":
                    spec = obj["spec"]
                    base_crds[(spec["group"], spec["names"]["kind"])] = obj

        head_crds = {}
        for objs in head_objs.values():
            for obj in objs:
                if obj.get("kind") == "CustomResourceDefinition":
                    spec = obj["spec"]
                    head_crds[(spec["group"], spec["names"]["kind"])] = obj

        errors, ordering, dropped = 0, False, False
        for app, objs in head_objs.items():
            skipped = set()
            for obj in objs:
                group, kind = group_kind(obj)
                base_crd, head_crd = base_crds.get((group, kind)), head_crds.get((group, kind))
                if base_crd is None and head_crd is None:
                    if not builtin(group):
                        skipped.add(f"{kind}.{group}")
                    continue
                # Argo CD dry-runs existing objects against the cluster's CRDs,
                # which match the base, and they must still fit once the
                # working tree's CRDs apply. It creates new objects after
                # applying the CRDs in the same sync.
                exists = identity(obj) in base_ids
                at_base = problems(obj, base_crd, f"at {short}") if base_crd and (exists or not head_crd) else {}
                at_head = problems(obj, head_crd, "in the working tree") if head_crd else {}
                found = list(at_base.values()) + [m for k, m in at_head.items() if k not in at_base]
                meta = obj.get("metadata", {})
                name = f"{meta['namespace']}/{meta['name']}" if meta.get("namespace") else meta.get("name", "")
                for problem in found:
                    print(f"{app}: {kind} {name} ({obj['apiVersion']}): {problem}")
                errors += len(found)
                if exists and base_crd and head_crd:
                    # The CRD in the working tree has what the base's lacks.
                    ordering |= any(k not in at_head for k in at_base)
                    # The CRD in the working tree lacks what the base's has.
                    dropped |= any(k not in at_base for k in at_head)
            if skipped:
                print(f"{app}: CRDs not in the affected apps, not checked: {', '.join(sorted(skipped))}")

        if errors:
            print(f"{errors} {'problem' if errors == 1 else 'problems'}.")
        if ordering:
            print(
                "Argo CD can't compare an app while an existing object uses a field or version its CRD"
                " doesn't have yet. Land the CRD change first, then the custom resources that use it."
            )
        if dropped:
            print(
                "The CRD change drops a field or version that an existing object still uses."
                " Change the custom resources first, or in the same change."
            )
        if failed:
            print("Failed apps:")
            for app in failed:
                print(f"  {app}")
        if errors or failed:
            return 1
        print(f"Checked {len(head_objs)} apps against {short}.")
        return 0
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
