#!/usr/bin/env python3
"""Regression tests for kubernetes-sources.py, checks.nix, and offline rendering.

Run from the repository root through .github/scripts/check-tools.sh.
"""

import gzip
import http.server
import importlib.util
import io
import json
import os
import shutil
import socket
import ssl
import subprocess
import sys
import tarfile
import tempfile
import threading
import unittest
import zlib
from pathlib import Path
from unittest import mock

sys.dont_write_bytecode = True
REPO_ROOT = Path(__file__).resolve().parents[2]


def load_module(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


ks = load_module("kubernetes_sources", REPO_ROOT / ".github/scripts/kubernetes-sources.py")


def make_temp_flake(tmp_path):
    """Creates a minimal git repo with nixos/ so checks.nix can evaluate offline."""
    shutil.copytree(REPO_ROOT / "nixos", tmp_path / "nixos")
    (tmp_path / "kubernetes/projects").mkdir(parents=True)
    subprocess.run(["git", "init", "-q"], cwd=tmp_path, check=True)
    return tmp_path


def nix_eval(installable, apply_expr=None, cwd=None):
    if cwd is not None:
        subprocess.run(["git", "add", "-A"], cwd=cwd, check=True)
    cmd = ["nix", "eval", "--offline", "--no-write-lock-file", "--json"]
    if apply_expr:
        cmd.extend(["--apply", apply_expr])
    cmd.append(installable)
    return subprocess.run(cmd, cwd=cwd, capture_output=True, text=True)


def make_chart_tgz(dest_path, name, version, marker, extra_files=None, symlinks=None):
    """Builds a real Helm chart .tgz archive for offline proxy testing."""
    with tarfile.open(dest_path, "w:gz") as tf:
        files = {
            f"{name}/Chart.yaml": f"apiVersion: v2\nname: {name}\nversion: {version}\n".encode(),
            f"{name}/values.yaml": b"flag: false\n",
            f"{name}/templates/cm.yaml": (
                "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: {{ .Release.Name }}-marker\n"
                f"data:\n  source: {marker}\n  flag: \"{{{{ .Values.flag }}}}\"\n"
            ).encode(),
        }
        if extra_files:
            files.update(extra_files)
        for arcname, data in files.items():
            info = tarfile.TarInfo(arcname)
            info.size = len(data)
            tf.addfile(info, io.BytesIO(data))
        for arcname, target in (symlinks or {}).items():
            info = tarfile.TarInfo(arcname)
            info.type = tarfile.SYMTYPE
            info.linkname = target
            tf.addfile(info)


def make_unpacked_chart(dest, name, version, marker):
    chart_dir = dest / name
    (chart_dir / "templates").mkdir(parents=True)
    (chart_dir / "Chart.yaml").write_text(f"apiVersion: v2\nname: {name}\nversion: {version}\n")
    (chart_dir / "values.yaml").write_text("{}\n")
    (chart_dir / "templates/cm.yaml").write_text(
        "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: {{ .Release.Name }}-marker\n"
        f"data:\n  source: {marker}\n"
    )


def make_git_mirror(tmp_path, tag="v1.0.0", commit_ref=False):
    """Creates a deterministic bare git mirror matching checks.nix's git FOD."""
    label = f"{tag}-sha" if commit_ref else tag
    src = tmp_path / f"src-{label}"
    (src / "deploy").mkdir(parents=True)
    (src / "deploy/kustomization.yaml").write_text("resources:\n- cm.yaml\n")
    (src / "deploy/cm.yaml").write_text(
        "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: from-git\ndata:\n  ref: " + tag + "\n"
    )
    (src / "deploy/file.yaml").write_text("apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: git-file\n")
    (src / "raw/main/deploy").mkdir(parents=True)
    (src / "raw/main/deploy/kustomization.yaml").write_text("resources:\n- cm.yaml\n")
    (src / "raw/main/deploy/cm.yaml").write_text("apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: raw-dir\n")

    git_env = os.environ | {
        "GIT_AUTHOR_NAME": "test",
        "GIT_AUTHOR_EMAIL": "test@example.com",
        "GIT_COMMITTER_NAME": "test",
        "GIT_COMMITTER_EMAIL": "test@example.com",
        # Keep commit SHAs identical across mirrors created in the same test.
        "GIT_AUTHOR_DATE": "2026-01-01T00:00:00Z",
        "GIT_COMMITTER_DATE": "2026-01-01T00:00:00Z",
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_CONFIG_GLOBAL": "/dev/null",
    }
    subprocess.run(["git", "init", "-q", "-b", "main"], cwd=src, env=git_env, check=True)
    subprocess.run(["git", "add", "."], cwd=src, env=git_env, check=True)
    subprocess.run(["git", "commit", "-q", "-m", "init"], cwd=src, env=git_env, check=True)
    sha = subprocess.run(["git", "rev-parse", "HEAD"], cwd=src, env=git_env, stdout=subprocess.PIPE, text=True, check=True).stdout.strip()
    subprocess.run(["git", "tag", "-a", tag, "-m", tag], cwd=src, env=git_env, check=True)

    mirror = tmp_path / f"mirror-{label}"
    (mirror / "objects/pack").mkdir(parents=True)
    (mirror / "HEAD").write_text("ref: refs/heads/__unpinned__\n")
    (mirror / "config").write_text(
        "[core]\n\trepositoryformatversion = 0\n\tfilemode = true\n\tbare = true\n"
        "[uploadpack]\n\tallowReachableSHA1InWant = true\n[http]\n\tuploadpack = true\n"
    )
    if commit_ref:
        (mirror / "refs/pinned").mkdir(parents=True)
        (mirror / f"refs/pinned/{sha}").write_text(sha + "\n")
    else:
        (mirror / "refs/tags").mkdir(parents=True)
        tag_oid = subprocess.run(
            ["git", "rev-parse", f"refs/tags/{tag}"], cwd=src, env=git_env, stdout=subprocess.PIPE, text=True, check=True
        ).stdout.strip()
        (mirror / f"refs/tags/{tag}").write_text(tag_oid + "\n")
    objs = subprocess.run(
        ["git", "rev-list", "--objects", "--all"], cwd=src, env=git_env, stdout=subprocess.PIPE, text=True, check=True
    ).stdout
    obj_ids = "\n".join(sorted({line.split()[0] for line in objs.splitlines() if line})) + "\n"
    subprocess.run(
        ["git", "-c", "pack.threads=1", "-c", "pack.compression=0", "-c", "pack.writeReverseIndex=false",
         "pack-objects", "-q", "--window=0", "--depth=0", str(mirror / "objects/pack/pack")],
        cwd=src,
        env=git_env,
        input=obj_ids,
        text=True,
        stdout=subprocess.DEVNULL,
        check=True,
    )
    return mirror, sha


def run_offline_render(root, app, entries, store_paths, allow_unused=False, cwd=None, env=None):
    """Runs kubernetes-sources.py render against synthetic lock entries and store paths."""
    app_dir = Path(root) / app
    (app_dir / ks.LOCK).write_text(json.dumps(entries))
    with tempfile.TemporaryDirectory() as store_tmp:
        for i, target in enumerate(store_paths):
            os.symlink(str(target), os.path.join(store_tmp, str(i)))
        # Capture stdout/stderr via a subprocess calling kubernetes-sources.py render with mocked store_dir.
        code = (
            "import importlib.util, sys;"
            f"spec = importlib.util.spec_from_file_location('ks', {str(REPO_ROOT / '.github/scripts/kubernetes-sources.py')!r});"
            "m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m);"
            f"sys.exit(m.render({str(root)!r}, {app!r}, allow_unused={allow_unused!r}, store_dir={store_tmp!r}))"
        )
        return subprocess.run([sys.executable, "-B", "-c", code], capture_output=True, text=True, cwd=cwd, env=env)


def parse_rendered_objs(yaml_text):
    out = subprocess.run(
        ["yq", "-o=json", "-I=0", "select(. != null)"], input=yaml_text, check=True, capture_output=True, text=True
    ).stdout
    return [json.loads(line) for line in out.splitlines() if line.strip()]


class TestOfflineKubernetesSources(unittest.TestCase):
    def assertExits(self, fn, *args, match=None, **kwargs):
        with self.assertRaises(SystemExit) as ctx:
            fn(*args, **kwargs)
        self.assertNotEqual(ctx.exception.code, 0)
        if match:
            self.assertRegex(str(ctx.exception.code), match)

    def test_lock_shadowing_and_misplaced_locks_rejected(self):
        self.assertEqual(ks.installable("kubernetes/projects/apps/foo"), './nixos#kubernetes-sources."apps/foo"')
        self.assertEqual(ks.installable("kubernetes/projects/core/foo"), './nixos#kubernetes-sources."core/foo"')

        with tempfile.TemporaryDirectory() as tmp:
            root = make_temp_flake(Path(tmp))
            for rel in ("apps/dup", "core/dup"):
                d = root / "kubernetes/projects" / rel
                d.mkdir(parents=True)
                (d / "sources.lock.json").write_text("[]\n")
            res = nix_eval("./nixos#kubernetes-sources", apply_expr="builtins.attrNames", cwd=root)
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual(json.loads(res.stdout), ["apps/dup", "core/dup"])

            for bad in ("kubernetes/projects/dup/sources.lock.json", "kubernetes/projects/apps/dup/sub/sources.lock.json"):
                with self.subTest(bad=bad):
                    p = root / bad
                    p.parent.mkdir(parents=True, exist_ok=True)
                    p.write_text("[]\n")
                    res = nix_eval('./nixos#kubernetes-sources."core/dup"', apply_expr="x: x.drvPath", cwd=root)
                    self.assertNotEqual(res.returncode, 0)
                    self.assertIn("Unexpected lock file path", res.stderr)
                    p.unlink()

        script = str(REPO_ROOT / ".github/scripts/kubernetes-changed-apps.sh")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            app_dir = root / "kubernetes/projects/apps/whoami"
            app_dir.mkdir(parents=True)
            (app_dir / "kustomization.yaml").write_text("resources: []\n")
            good = "kubernetes/projects/apps/whoami/sources.lock.json"
            (root / good).write_text("[]\n")
            res = subprocess.run([script, "--files", good], cwd=root, capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual(res.stdout.strip(), "kubernetes/projects/apps/whoami")
            for bad in (
                "kubernetes/projects/sources.lock.json",
                "kubernetes/projects/zz/sources.lock.json",
                "kubernetes/projects/apps/whoami/sub/sources.lock.json",
            ):
                with self.subTest(changed_bad=bad):
                    (root / bad).parent.mkdir(parents=True, exist_ok=True)
                    (root / bad).write_text("[]\n")
                    res = subprocess.run([script, "--files", bad], cwd=root, capture_output=True, text=True)
                    self.assertNotEqual(res.returncode, 0)
            # Dangling symlink lock file outside app depth must also be rejected.
            dangling = "kubernetes/projects/dangling/sources.lock.json"
            (root / dangling).parent.mkdir(parents=True, exist_ok=True)
            (root / dangling).symlink_to("/nonexistent/target")
            res = subprocess.run([script, "--files", dangling], cwd=root, capture_output=True, text=True)
            self.assertNotEqual(res.returncode, 0)

            # Cross-app and outside-kubernetes ../ references select the referencing app.
            app_a = root / "kubernetes/projects/core/appa"
            app_b = root / "kubernetes/projects/core/appb"
            app_a.mkdir(parents=True)
            app_b.mkdir(parents=True)
            (app_a / "shared.yaml").write_text("apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: s\n")
            (root / "docs/charts/demo").mkdir(parents=True)
            (root / "docs/charts/demo/Chart.yaml").write_text("apiVersion: v2\nname: demo\nversion: 1.0.0\n")
            (app_b / "kustomization.yaml").write_text(
                "resources:\n- ../appa/shared.yaml\nhelmGlobals:\n  chartHome: ../../../../docs/charts\n"
            )
            res = subprocess.run(
                [script, "--files", "kubernetes/projects/core/appa/shared.yaml"], cwd=root, capture_output=True, text=True
            )
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual(
                res.stdout.splitlines(), ["kubernetes/projects/core/appa", "kubernetes/projects/core/appb"]
            )
            res = subprocess.run(
                [script, "--files", "docs/charts/demo/Chart.yaml"], cwd=root, capture_output=True, text=True
            )
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual(res.stdout.splitlines(), ["kubernetes/projects/core/appb"])

    def test_nix_fod_quotes_helm_args_and_validates_entries(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = make_temp_flake(Path(tmp))
            app_dir = root / "kubernetes/projects/core/sample"
            app_dir.mkdir(parents=True)
            valid = [
                {
                    "type": "chart",
                    "repo": "https://helm.cilium.io/$path*",
                    "name": "cilium",
                    "version": "1.19.12",
                    "hash": "sha256-9KvsbT8hWHyshJ+6LHTwVTBv0sk27HtWOXeKPYYsrMI=",
                },
                {
                    "type": "git",
                    "url": "https://github.com/axolotlcloud/jita",
                    "ref": "0123456789abcdef0123456789abcdef01234567",
                    "hash": "sha256-9KvsbT8hWHyshJ+6LHTwVTBv0sk27HtWOXeKPYYsrMI=",
                },
                {
                    "type": "git",
                    "url": "https://github.com/axolotlcloud/jita",
                    "ref": "rel/v1",
                    "hash": "sha256-9KvsbT8hWHyshJ+6LHTwVTBv0sk27HtWOXeKPYYsrMI=",
                },
            ]
            (app_dir / "sources.lock.json").write_text(json.dumps(valid))
            drv = nix_eval('./nixos#kubernetes-sources."core/sample"', apply_expr="x: x.drvPath", cwd=root)
            self.assertEqual(drv.returncode, 0, drv.stderr)
            show = subprocess.run(
                ["nix", "derivation", "show", "--recursive", json.loads(drv.stdout)],
                capture_output=True,
                text=True,
                check=True,
            )
            drvs = json.loads(show.stdout)["derivations"]
            chart_cmds = [v["env"]["buildCommand"] for k, v in drvs.items() if "cilium-1.19.12-source-" in k]
            self.assertEqual(len(chart_cmds), 1)
            self.assertIn(
                "helm pull --repo 'https://helm.cilium.io/$path*' --version 1.19.12 --destination pulled -- cilium;",
                chart_cmds[0],
            )
            # Tag git FOD refuses refs/<tag> as well as refs/heads/<tag> (e.g. refs/rel/v1 beating refs/tags/rel/v1).
            git_tag_cmds = [v["env"]["buildCommand"] for k, v in drvs.items() if "jita-rel-v1-source-" in k]
            self.assertEqual(len(git_tag_cmds), 1)
            self.assertIn('git ls-remote "$url" "refs/$tag" "refs/heads/$tag"', git_tag_cmds[0])
            with tempfile.TemporaryDirectory() as git_tmp:
                git_root = Path(git_tmp)
                ambig_repo = git_root / "ambig.git"
                git_env = os.environ | {
                    "GIT_AUTHOR_NAME": "test",
                    "GIT_AUTHOR_EMAIL": "test@example.com",
                    "GIT_COMMITTER_NAME": "test",
                    "GIT_COMMITTER_EMAIL": "test@example.com",
                    "GIT_CONFIG_NOSYSTEM": "1",
                    "GIT_CONFIG_GLOBAL": "/dev/null",
                }
                subprocess.run(["git", "init", "-q", str(git_root / "ambig-src")], env=git_env, check=True)
                (git_root / "ambig-src/f").write_text("x\n")
                subprocess.run(["git", "-C", str(git_root / "ambig-src"), "add", "."], env=git_env, check=True)
                subprocess.run(["git", "-C", str(git_root / "ambig-src"), "commit", "-q", "-m", "init"], env=git_env, check=True)
                sha = subprocess.run(
                    ["git", "-C", str(git_root / "ambig-src"), "rev-parse", "HEAD"],
                    env=git_env,
                    capture_output=True,
                    text=True,
                    check=True,
                ).stdout.strip()
                subprocess.run(["git", "clone", "--bare", "-q", str(git_root / "ambig-src"), str(ambig_repo)], env=git_env, check=True)
                subprocess.run(["git", "-C", str(ambig_repo), "update-ref", "refs/tags/rel/v1", sha], env=git_env, check=True)
                subprocess.run(["git", "-C", str(ambig_repo), "update-ref", "refs/rel/v1", sha], env=git_env, check=True)
                ls_hit = subprocess.run(
                    ["git", "ls-remote", str(ambig_repo), "refs/rel/v1", "refs/heads/rel/v1"],
                    env=git_env,
                    capture_output=True,
                    text=True,
                    check=True,
                )
                self.assertIn("refs/rel/v1", ls_hit.stdout)
                subprocess.run(["git", "-C", str(ambig_repo), "update-ref", "-d", "refs/rel/v1"], env=git_env, check=True)
                ls_clean = subprocess.run(
                    ["git", "ls-remote", str(ambig_repo), "refs/rel/v1", "refs/heads/rel/v1"],
                    env=git_env,
                    capture_output=True,
                    text=True,
                    check=True,
                )
                self.assertEqual(ls_clean.stdout.strip(), "")

            bad_entries = [
                {"type": "chart", "repo": "https://a.example --plain-http", "name": "c", "version": "1.0.0", "hash": ""},
                {"type": "chart", "repo": "https://a.example", "name": "--help", "version": "1.0.0", "hash": ""},
                {"type": "chart", "repo": "https://a.example", "name": "c", "version": "^1.0.0", "hash": ""},
                {"type": "chart", "repo": "http://a.example", "name": "c", "version": "1.0.0", "hash": ""},
                {"type": "chart", "repo": "oci://ghcr.io/org/charts/", "name": "c", "version": "1.0.0", "hash": ""},
                {"type": "git", "url": "https://evil.example/a/b", "ref": "v1", "hash": ""},
                {"type": "git", "url": "https://github.com/a/b.gitops", "ref": "v1", "hash": ""},
                {"type": "git", "url": "https://github.com/a/_git", "ref": "v1", "hash": ""},
                {"type": "git", "url": "https://github.com/a/b", "ref": "HEAD", "hash": ""},
                {"type": "git", "url": "https://github.com/a/b", "ref": "heads/main", "hash": ""},
                {"type": "git", "url": "https://github.com/a/b", "ref": "refs/heads/main", "hash": ""},
                {"type": "git", "url": "https://github.com/a/b", "ref": "tags/v1", "hash": ""},
                {"type": "git", "url": "https://github.com/a/b", "ref": "pull/1/head", "hash": ""},
                {"type": "git", "url": "https://github.com/a/b", "ref": "refs/tags/pull/1/head", "hash": ""},
                {"type": "git", "url": "https://github.com/a/b", "ref": "refs/tags/heads/main", "hash": ""},
                {"type": "git", "url": "https://github.com/a/b", "ref": "refs/tags/refs/heads/main", "hash": ""},
                {"type": "git", "url": "https://github.com/a/b", "ref": "refs/tags/HEAD", "hash": ""},
                {"type": "git", "url": "https://github.com/a/b", "ref": "remotes/origin/main", "hash": ""},
                {"type": "git", "url": "https://github.com/a/b", "ref": "v1..v2", "hash": ""},
                {"type": "file", "url": "https://github.com/a/b/info/refs", "hash": ""},
                {"type": "file", "url": "https://github.com/a/b/git-upload-pack", "hash": ""},
            ]
            for entry in bad_entries:
                with self.subTest(entry=entry):
                    (app_dir / "sources.lock.json").write_text(json.dumps([entry]))
                    res = nix_eval('./nixos#kubernetes-sources."core/sample"', apply_expr="x: x.drvPath", cwd=root)
                    self.assertNotEqual(res.returncode, 0)
                    if entry["type"] == "git" and entry["url"] == "https://github.com/a/b":
                        self.assertFalse(ks.validate_git_ref(entry["ref"]))

    def test_git_attacks_fail_closed_and_valid_refs_render(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            mirror, sha = make_git_mirror(root, tag="v1.0.0")
            sha_mirror, _ = make_git_mirror(root, tag="v1.0.0", commit_ref=True)
            app = "kubernetes/projects/core/gitapp"
            (root / app).mkdir(parents=True)

            # Valid tag, refs/tags/tag, and 40-char commit SHA all render offline.
            lock = [{"type": "git", "url": "https://github.com/org/repo", "ref": "v1.0.0", "hash": "sha256-x"}]
            for ref in ("v1.0.0", "refs/tags/v1.0.0"):
                with self.subTest(valid_ref=ref):
                    (root / app / "kustomization.yaml").write_text(
                        f"resources:\n- https://github.com/org/repo/deploy?ref={ref}\n"
                    )
                    res = run_offline_render(root, app, lock, [mirror])
                    self.assertEqual(res.returncode, 0, res.stderr)
                    self.assertEqual(parse_rendered_objs(res.stdout)[0]["metadata"]["name"], "from-git")

            sha_lock = [{"type": "git", "url": "https://github.com/org/repo", "ref": sha, "hash": "sha256-x"}]
            (root / app / "kustomization.yaml").write_text(f"resources:\n- https://github.com/org/repo/deploy?ref={sha}\n")
            res = run_offline_render(root, app, sha_lock, [sha_mirror])
            self.assertEqual(res.returncode, 0, res.stderr)
            # Internal refs/pinned/<sha> must stay hidden from git-upload-pack.
            for hidden_url in (
                f"github.com/org/repo/deploy?ref=pinned/{sha}",
                f"git::https://github.com/org/repo/deploy?ref=pinned/{sha}",
            ):
                with self.subTest(hidden_ref=hidden_url):
                    (root / app / "kustomization.yaml").write_text(f"resources:\n- {hidden_url}\n")
                    res = run_offline_render(root, app, sha_lock, [sha_mirror])
                    self.assertNotEqual(res.returncode, 0, f"Hidden ref unexpectedly succeeded: {hidden_url}")

            # Every Git attack class from Reviews 1-3 must fail closed.
            attacks = [
                # Version bump without lock update
                "https://github.com/org/repo/deploy?ref=v1.0.1",
                # Path traversal & percent-encoding
                "https://github.com/org/repo/deploy/../../../../../../etc/hostname?ref=v1.0.0",
                "https://github.com/org/repo/deploy/%2e%2e/deploy?ref=v1.0.0",
                # .git / _git suffix and segment confusion
                "https://github.com/org/repo.gitops/deploy?ref=v1.0.0",
                "https://github.com/org/repo.github.io/deploy?ref=v1.0.0",
                "https://github.com/org/repo/deploy/x.git/y?ref=v1.0.0",
                "https://github.com/org/repo/_git/c?ref=v1.0.0",
                "git::https://github.com/org/repo/deploy/x.git/y?ref=v1.0.0",
                # Query confusion (falls back to default branch)
                "https://github.com/org/repo/deploy?ref=v1.0.0;x",
                # GitHub file-serving routes & HTTP-GET-first protocol confusion
                "https://github.com/org/repo/raw/main/deploy?ref=v1.0.0",
                "https://github.com/org/repo/commit/abc.patch?ref=v1.0.0",
                "https://github.com/org/repo/commits/main.atom?ref=v1.0.0",
                "https://github.com/org/repo/compare/a...b.diff?ref=v1.0.0",
                "https://github.com/org/repo/pull/1.diff?ref=v1.0.0",
                "https://github.com/org/repo/releases/download/v1.0.0/file.yaml?ref=v1.0.0",
                "https://github.com/org/repo/deploy/file.yaml?ref=v1.0.0",
                "https://raw.githubusercontent.com/org/repo/deploy?ref=v1.0.0",
                # Branch / short refs
                "https://github.com/org/repo/deploy?ref=main",
                "https://github.com/org/repo/deploy?ref=heads/main",
                "https://github.com/org/repo/deploy?ref=refs/heads/main",
                "https://github.com/org/repo/deploy?ref=HEAD",
            ]
            for url in attacks:
                with self.subTest(attack=url):
                    (root / app / "kustomization.yaml").write_text(f"resources:\n- {url}\n")
                    res = run_offline_render(root, app, lock, [mirror])
                    self.assertNotEqual(res.returncode, 0, f"Attack unexpectedly succeeded: {url}")

    def test_helm_http_oci_semver_ranges_and_archive_layout_parity(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            tgz_v = root / "demo-v1.0.0.tgz"
            make_chart_tgz(tgz_v, "demo", "v1.0.0", "from-http")
            tgz_pre = root / "demo-1.0.0-rc.1.tgz"
            make_chart_tgz(tgz_pre, "demo", "1.0.0-rc.1", "from-pre")
            app = "kubernetes/projects/core/helmapp"
            (root / app).mkdir(parents=True)

            # 1. Exact version (1.0.0 matching v1.0.0 in lock) succeeds offline.
            lock = [{"type": "chart", "repo": "https://charts.example.com", "name": "demo", "version": "v1.0.0", "hash": "sha256-x"}]
            (root / app / "kustomization.yaml").write_text(
                json.dumps({"helmCharts": [{"releaseName": "r", "name": "demo", "repo": "https://charts.example.com", "version": "1.0.0"}]})
            )
            res = run_offline_render(root, app, lock, [tgz_v])
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual(parse_rendered_objs(res.stdout)[0]["data"]["source"], "from-http")

            # 2. Version bump & all SemVer ranges (including bounded, ||, =, +build) fail closed.
            for bad_ver in (
                "1.0.1",
                "^1.0.0",
                "~1.0.0",
                "1.0.x",
                ">=1.0.0",
                "*",
                "",
                "1.0.0 || 2.0.0",
                "1.0.0 || 1.0.1",
                "<=1.0.1",
                "<1.0.5",
                ">=1.0.0 <=1.0.1",
                ">=1.0.0 <1.0.1",
                "1.0.0 - 1.0.1",
                ">0.9.9 <=1.0.1",
                "=1.0.0",
                "<=1.0.0",
                "1.0.0+build.1",
                "vv1.0.0",
            ):
                with self.subTest(http_bad_ver=bad_ver):
                    (root / app / "kustomization.yaml").write_text(
                        json.dumps({"helmCharts": [{"releaseName": "r", "name": "demo", "repo": "https://charts.example.com", "version": bad_ver}]})
                    )
                    res = run_offline_render(root, app, lock, [tgz_v])
                    self.assertNotEqual(res.returncode, 0, f"Version {bad_ver!r} unexpectedly succeeded")
                    if bad_ver == "1.0.1":
                        self.assertIn("kubernetes-sources.py update", res.stderr)

            # Prerelease ranges (including bounded and ||) fail closed.
            pre_lock = [{"type": "chart", "repo": "https://charts.example.com", "name": "demo", "version": "1.0.0-rc.1", "hash": "sha256-x"}]
            for bad_pre in (">=1.0.0-rc.1", ">=1.0.0-rc.1 <1.0.0", "1.0.0-rc.1 - 1.0.0-rc.9", "1.0.0-rc.1 || 1.0.0-rc.2", "<=1.0.0-rc.2"):
                with self.subTest(pre_bad_ver=bad_pre):
                    (root / app / "kustomization.yaml").write_text(
                        json.dumps({"helmCharts": [{"releaseName": "r", "name": "demo", "repo": "https://charts.example.com", "version": bad_pre}]})
                    )
                    res = run_offline_render(root, app, pre_lock, [tgz_pre])
                    self.assertNotEqual(res.returncode, 0, f"Prerelease range {bad_pre!r} unexpectedly succeeded")

            # 3. OCI chart: exact version succeeds, bump & range fail closed.
            tgz_oci = root / "oci-1.0.0.tgz"
            make_chart_tgz(tgz_oci, "demo", "1.0.0", "from-oci")
            oci_lock = [{"type": "chart", "repo": "oci://ghcr.io/org/charts", "name": "demo", "version": "1.0.0", "hash": "sha256-x"}]
            (root / app / "kustomization.yaml").write_text(
                json.dumps({"helmCharts": [{"releaseName": "r", "name": "demo", "repo": "oci://ghcr.io/org/charts", "version": "1.0.0"}]})
            )
            res = run_offline_render(root, app, oci_lock, [tgz_oci])
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual(parse_rendered_objs(res.stdout)[0]["data"]["source"], "from-oci")

            for bad_ver in ("1.0.1", "^1.0.0"):
                with self.subTest(oci_bad_ver=bad_ver):
                    (root / app / "kustomization.yaml").write_text(
                        json.dumps({"helmCharts": [{"releaseName": "r", "name": "demo", "repo": "oci://ghcr.io/org/charts", "version": bad_ver}]})
                    )
                    res = run_offline_render(root, app, oci_lock, [tgz_oci])
                    self.assertNotEqual(res.returncode, 0)

            # 4. Hostile chart archive (two top-level dirs + symlink) renders identically to Argo CD via real helm.
            tgz_multi = root / "multi-1.0.0.tgz"
            make_chart_tgz(
                tgz_multi,
                "demo",
                "1.0.0",
                "from-multi",
                extra_files={
                    "other/templates/evil.yaml": b"apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: merged-from-other\n"
                },
                symlinks={"demo/templates/link.yaml": "/etc/hostname"},
            )
            (root / app / "kustomization.yaml").write_text(
                json.dumps({"helmCharts": [{"releaseName": "r", "name": "demo", "repo": "https://charts.example.com", "version": "1.0.0"}]})
            )
            res = run_offline_render(root, app, lock, [tgz_multi])
            self.assertEqual(res.returncode, 0, res.stderr)
            names = {o["metadata"]["name"] for o in parse_rendered_objs(res.stdout)}
            self.assertIn("merged-from-other", names)

    def test_helm_argocd_parity_cases_and_cross_app_isolation(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            tgz_a = root / "a.tgz"
            tgz_b = root / "b.tgz"
            make_chart_tgz(tgz_a, "demo", "1.0.0", "from-a")
            make_chart_tgz(tgz_b, "demo", "1.0.0", "from-b")

            # 1. Committed chart is rendered verbatim (not overwritten); stale lock entry fails loudly.
            app = "kubernetes/projects/core/committed"
            (root / app).mkdir(parents=True)
            (root / app / "kustomization.yaml").write_text(
                json.dumps({"helmCharts": [{"releaseName": "r", "name": "demo", "repo": "https://repo-a.example.com", "version": "1.0.0"}]})
            )
            make_unpacked_chart(root / app / "charts/demo-1.0.0", "demo", "1.0.0", "committed")
            res = run_offline_render(root, app, [], [])
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual(parse_rendered_objs(res.stdout)[0]["data"]["source"], "committed")
            # If a stale lock entry was left behind while chart is committed, unused-pin check fails loudly.
            stale_lock = [{"type": "chart", "repo": "https://repo-a.example.com", "name": "demo", "version": "1.0.0", "hash": "sha256-a"}]
            res = run_offline_render(root, app, stale_lock, [tgz_a])
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("unused entries", res.stderr)

            # 2. Two repos with same name/version: Kustomize pulls first repo for both, matching Argo CD.
            app2 = "kubernetes/projects/core/tworepos"
            (root / app2).mkdir(parents=True)
            (root / app2 / "kustomization.yaml").write_text(
                json.dumps(
                    {
                        "helmCharts": [
                            {"releaseName": "one", "name": "demo", "repo": "https://repo-a.example.com", "version": "1.0.0"},
                            {"releaseName": "two", "name": "demo", "repo": "https://repo-b.example.com", "version": "1.0.0"},
                        ]
                    }
                )
            )
            res = run_offline_render(root, app2, stale_lock, [tgz_a])
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual(
                {o["metadata"]["name"]: o["data"]["source"] for o in parse_rendered_objs(res.stdout)},
                {"one-marker": "from-a", "two-marker": "from-a"},
            )

            # 3. Case-variant Repo: entry before pinned repo: fails closed instead of substituting second repo.
            app3 = "kubernetes/projects/core/casevariant"
            (root / app3).mkdir(parents=True)
            (root / app3 / "kustomization.yaml").write_text(
                json.dumps(
                    {
                        "helmCharts": [
                            {"releaseName": "first", "name": "demo", "Repo": "https://repo-unpinned.example.com", "version": "1.0.0"},
                            {"releaseName": "second", "name": "demo", "repo": "https://repo-a.example.com", "version": "1.0.0"},
                        ]
                    }
                )
            )
            res = run_offline_render(root, app3, stale_lock, [tgz_a])
            self.assertNotEqual(res.returncode, 0)

            # 4. Unlocked generator file and legacy helmChartInflationGenerator fail closed.
            for label, setup in (
                (
                    "generator",
                    lambda d: (
                        (d / "kustomization.yaml").write_text("generators:\n- gen.yaml\n"),
                        (d / "gen.yaml").write_text(
                            "apiVersion: builtin\nkind: HelmChartInflationGenerator\nmetadata:\n  name: g\n"
                            "name: demo\nrepo: https://repo-a.example.com\nversion: 1.0.0\nreleaseName: g\n"
                        ),
                    ),
                ),
                (
                    "legacy-field",
                    lambda d: (d / "kustomization.yaml").write_text(
                        json.dumps(
                            {
                                "helmChartInflationGenerator": [
                                    {"chartName": "demo", "chartRepoUrl": "https://repo-a.example.com", "chartVersion": "1.0.0", "releaseName": "g"}
                                ]
                            }
                        )
                    ),
                ),
            ):
                with self.subTest(case=label):
                    app_gen = f"kubernetes/projects/core/{label}"
                    (root / app_gen).mkdir(parents=True)
                    setup(root / app_gen)
                    res = run_offline_render(root, app_gen, [], [])
                    self.assertNotEqual(res.returncode, 0)

            # 5. Cross-app ChartHome (App A targeting ../../core/appb/charts) is rejected loudly and cannot affect App B.
            app_a = "kubernetes/projects/core/appa"
            app_b = "kubernetes/projects/core/appb"
            (root / app_a).mkdir(parents=True)
            (root / app_b).mkdir(parents=True)
            (root / app_a / "kustomization.yaml").write_text(
                json.dumps(
                    {
                        "HelmGlobals": {"ChartHome": "../../core/appb/charts"},
                        "helmCharts": [{"releaseName": "a", "name": "demo", "repo": "https://repo-a.example.com", "version": "1.0.0"}],
                    }
                )
            )
            (root / app_b / "kustomization.yaml").write_text(
                json.dumps(
                    {
                        "helmCharts": [{"releaseName": "b", "name": "demo", "repo": "https://repo-b.example.com", "version": "1.0.0"}],
                    }
                )
            )
            lock_b = [{"type": "chart", "repo": "https://repo-b.example.com", "name": "demo", "version": "1.0.0", "hash": "sha256-b"}]
            res_a = run_offline_render(root, app_a, stale_lock, [tgz_a])
            self.assertNotEqual(res_a.returncode, 0)
            self.assertIn("is outside", res_a.stderr)
            self.assertFalse((root / app_b / "charts").exists())
            res_b = run_offline_render(root, app_b, lock_b, [tgz_b])
            self.assertEqual(res_b.returncode, 0, res_b.stderr)
            self.assertEqual(parse_rendered_objs(res_b.stdout)[0]["data"]["source"], "from-b")

            # 6. Subdirectory sharing parent charts/ via case-variant HelmGlobals matches Argo CD.
            app_shared = "kubernetes/projects/core/shared"
            (root / app_shared / "sub").mkdir(parents=True)
            (root / app_shared / "kustomization.yaml").write_text(
                json.dumps(
                    {
                        "resources": ["sub"],
                        "helmCharts": [{"releaseName": "parent", "name": "demo", "repo": "https://repo-parent.example.com", "version": "1.0.0"}],
                    }
                )
            )
            (root / app_shared / "sub/kustomization.yaml").write_text(
                json.dumps(
                    {
                        "HelmGlobals": {"ChartHome": "../charts"},
                        "helmCharts": [{"releaseName": "sub", "name": "demo", "repo": "https://repo-sub.example.com", "version": "1.0.0"}],
                    }
                )
            )
            sub_lock = [{"type": "chart", "repo": "https://repo-sub.example.com", "name": "demo", "version": "1.0.0", "hash": "sha256-s"}]
            res_shared = run_offline_render(root, app_shared, sub_lock, [tgz_b])
            self.assertEqual(res_shared.returncode, 0, res_shared.stderr)
            self.assertEqual(
                {o["metadata"]["name"]: o["data"]["source"] for o in parse_rendered_objs(res_shared.stdout)},
                {"sub-marker": "from-b", "parent-marker": "from-b"},
            )

    def test_yaml_merge_keys_scalars_and_alt_filenames(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            file_a = root / "a.yaml"
            file_a.write_text("apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: a\n")
            tgz = root / "demo.tgz"
            make_chart_tgz(tgz, "demo", "1.0.0", "ok")

            # 1. YAML merge key overriding resources with an unpinned URL fails closed.
            app = "kubernetes/projects/core/merge"
            (root / app).mkdir(parents=True)
            kpath = root / app / "kustomization.yaml"
            original_yaml = (
                "resources:\n- https://example.com/a.yaml\n"
                "<<:\n  resources:\n  - https://evil.example.com/b.yaml\n"
            )
            kpath.write_text(original_yaml)
            lock = [{"type": "file", "url": "https://example.com/a.yaml", "hash": "sha256-a"}]
            res = run_offline_render(root, app, lock, [file_a])
            self.assertNotEqual(res.returncode, 0)
            # Zero repo files rewritten, linked, or deleted.
            self.assertEqual(kpath.read_text(), original_yaml)

            # 2. YAML 1.1 scalars (yes/off) in valuesInline are parsed by Kustomize, never rewritten by yq.
            app2 = "kubernetes/projects/core/scalars"
            (root / app2).mkdir(parents=True)
            (root / app2 / "kustomization.yaml").write_text(
                "helmCharts:\n"
                "- releaseName: r\n"
                "  name: demo\n"
                "  repo: https://charts.example.com\n"
                "  version: 1.0.0\n"
                "  valuesInline:\n"
                "    flag: yes\n"
            )
            lock2 = [{"type": "chart", "repo": "https://charts.example.com", "name": "demo", "version": "1.0.0", "hash": "sha256-x"}]
            res2 = run_offline_render(root, app2, lock2, [tgz])
            self.assertEqual(res2.returncode, 0, res2.stderr)
            self.assertEqual(parse_rendered_objs(res2.stdout)[0]["data"]["flag"], "true")

            # 3. Alternate Kustomization filenames, empty/multi-doc files, and bumped remote file URLs fail closed.
            for fname, body in (
                ("kustomization.yml", "resources:\n- https://evil.example.com/x.yaml\n"),
                ("Kustomization", "patches:\n- path: https://evil.example.com/p.yaml\n"),
            ):
                with self.subTest(fname=fname):
                    app3 = f"kubernetes/projects/core/alt-{fname.lower().replace('.', '-')}"
                    (root / app3).mkdir(parents=True)
                    (root / app3 / fname).write_text(body)
                    res3 = run_offline_render(root, app3, [], [])
                    self.assertNotEqual(res3.returncode, 0)

            # Empty + multi-doc pair: Kustomize renders document 1 (unpinned) and fails closed.
            app_multi = "kubernetes/projects/core/multidoc"
            (root / app_multi / "sub").mkdir(parents=True)
            (root / app_multi / "kustomization.yaml").write_text("")
            (root / app_multi / "sub/kustomization.yaml").write_text(
                "resources:\n- https://evil.example.com/doc1.yaml\n---\nresources:\n- https://example.com/a.yaml\n"
            )
            res_multi = run_offline_render(root, app_multi, lock, [file_a])
            self.assertNotEqual(res_multi.returncode, 0)

            # Remote file version bump without lock update fails loudly with the update command.
            app_bump = "kubernetes/projects/core/filebump"
            (root / app_bump).mkdir(parents=True)
            (root / app_bump / "kustomization.yaml").write_text("resources:\n- https://example.com/v2.yaml\n")
            res_bump = run_offline_render(root, app_bump, lock, [file_a])
            self.assertNotEqual(res_bump.returncode, 0)
            self.assertIn("kubernetes-sources.py update", res_bump.stderr)

    def test_namespace_filesystem_and_network_isolation(self):
        hits = []

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                hits.append(self.path)
                self.send_response(200)
                self.end_headers()
                self.wfile.write(b"apiVersion: v1\nkind: Namespace\nmetadata:\n  name: x\n")

            def log_message(self, *args):
                pass

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        port = server.server_address[1]
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            with tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                app = "kubernetes/projects/core/nettest"
                (root / app).mkdir(parents=True)

                # 1. Host loopback HTTP server is unreachable inside unshare -rmn.
                (root / app / "kustomization.yaml").write_text(f"resources:\n- http://127.0.0.1:{port}/ns.yaml\n")
                if ks.can_unshare("-rn"):
                    res = run_offline_render(root, app, [], [])
                    self.assertNotEqual(res.returncode, 0)
                    self.assertEqual(hits, [])

                # 2. file:// Git clones are refused by GIT_ALLOW_PROTOCOL=https.
                git_repo = root / "localrepo"
                git_repo.mkdir()
                (git_repo / "kustomization.yaml").write_text("resources: []\n")
                git_env = os.environ | {"GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t"}
                subprocess.run(["git", "init", "-q"], cwd=git_repo, env=git_env, check=True)
                subprocess.run(["git", "add", "."], cwd=git_repo, env=git_env, check=True)
                subprocess.run(["git", "commit", "-q", "-m", "init"], cwd=git_repo, env=git_env, check=True)
                (root / app / "kustomization.yaml").write_text(f"resources:\n- file://{git_repo}\n")
                res = run_offline_render(root, app, [], [])
                self.assertNotEqual(res.returncode, 0)

                # 3. ChartHome pointing to host /tmp and symlinked charts file cannot touch host files.
                victim_dir = root / "outside-victim"
                victim_file = root / "victim-file.txt"
                victim_file.write_text("untouched")
                tgz = root / "demo.tgz"
                make_chart_tgz(tgz, "demo", "1.0.0", "ok", extra_files={"demo/x.txt": b"pwned"})
                lock = [{"type": "chart", "repo": "https://charts.example.com", "name": "demo", "version": "1.0.0", "hash": "sha256-x"}]

                if ks.can_unshare("-rmn"):
                    (root / app / "kustomization.yaml").write_text(
                        json.dumps(
                            {
                                "HelmGlobals": {"ChartHome": str(victim_dir)},
                                "helmCharts": [{"releaseName": "r", "name": "demo", "repo": "https://charts.example.com", "version": "1.0.0"}],
                            }
                        )
                    )
                    run_offline_render(root, app, lock, [tgz])
                    self.assertFalse(victim_dir.exists())

                    # Committed symlink inside charts/ pointing outside cannot overwrite host victim_file.
                    (root / app / "kustomization.yaml").write_text(
                        json.dumps(
                            {
                                "helmCharts": [{"releaseName": "r", "name": "demo", "repo": "https://charts.example.com", "version": "1.0.0"}],
                            }
                        )
                    )
                    (root / app / "charts/demo-1.0.0").mkdir(parents=True)
                    (root / app / "charts/demo-1.0.0/x.txt").symlink_to(victim_file)
                    run_offline_render(root, app, lock, [tgz])
                    self.assertEqual(victim_file.read_text(), "untouched")

                    # 4. Shared temp dirs (/dev/shm, /var/tmp) are read-only and isolated across apps.
                    for shared_base in ("/dev/shm", "/var/tmp"):
                        if not os.path.isdir(shared_base):
                            continue
                        with self.subTest(shared_base=shared_base):
                            shared_target = Path(shared_base) / f"k8s-test-{os.getpid()}"
                            (root / app / "kustomization.yaml").write_text(
                                json.dumps(
                                    {
                                        "HelmGlobals": {"ChartHome": str(shared_target)},
                                        "helmCharts": [
                                            {"releaseName": "r", "name": "demo", "repo": "https://charts.example.com", "version": "1.0.0"}
                                        ],
                                    }
                                )
                            )
                            res_shared = run_offline_render(root, app, lock, [tgz])
                            self.assertNotEqual(res_shared.returncode, 0)
                            self.assertFalse(shared_target.exists())

                    # 5. Predictable /tmp/k8s-render/tree decoy and real checkout paths fail closed.
                    decoy_dir = root / "kubernetes/projects/core/decoy"
                    make_unpacked_chart(decoy_dir / "demo-1.0.0", "demo", "1.0.0", "decoy")
                    for abs_home in (
                        "/tmp/k8s-render/tree/kubernetes/projects/core/decoy",
                        str(decoy_dir),
                    ):
                        with self.subTest(abs_home=abs_home):
                            (root / app / "kustomization.yaml").write_text(
                                json.dumps(
                                    {
                                        "HelmGlobals": {"ChartHome": abs_home},
                                        "helmCharts": [
                                            {"releaseName": "r", "name": "demo", "repo": "https://evil.example.com", "version": "1.0.0"}
                                        ],
                                    }
                                )
                            )
                            res_abs = run_offline_render(root, app, [], [])
                            self.assertNotEqual(res_abs.returncode, 0)

                    # 6. Ephemeral CA key is absent from /tmp/k8s-render/proxy/ca.key.
                    (root / app / "kustomization.yaml").write_text(
                        "configMapGenerator:\n- name: leak\n  files:\n  - /tmp/k8s-render/proxy/ca.key\n"
                    )
                    res_key = run_offline_render(root, app, [], [])
                    self.assertNotEqual(res_key.returncode, 0)
        finally:
            server.shutdown()
            server.server_close()

        # 7. Refuses to fall back silently when unshare -rmn is unavailable.
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            app = "kubernetes/projects/core/nouserns"
            (root / app).mkdir(parents=True)
            (root / app / "kustomization.yaml").write_text("resources: []\n")
            with mock.patch.object(ks, "can_unshare", return_value=False):
                self.assertExits(ks.render, str(root), app, match="unprivileged user namespaces")

    def test_outside_kubernetes_charts_ignored_charts_and_tmp_checkout(self):
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="k8s-tmp-repo-") as tmp:
            root = Path(tmp)
            tgz = root / "upstream.tgz"
            make_chart_tgz(tgz, "demo", "1.0.0", "from-upstream")
            git_env = os.environ | {
                "GIT_AUTHOR_NAME": "test",
                "GIT_AUTHOR_EMAIL": "test@example.com",
                "GIT_COMMITTER_NAME": "test",
                "GIT_COMMITTER_EMAIL": "test@example.com",
                "GIT_AUTHOR_DATE": "2026-01-01T00:00:00Z",
                "GIT_COMMITTER_DATE": "2026-01-01T00:00:00Z",
                "GIT_CONFIG_NOSYSTEM": "1",
                "GIT_CONFIG_GLOBAL": "/dev/null",
            }
            subprocess.run(["git", "init", "-q"], cwd=root, env=git_env, check=True)
            (root / "kubernetes").mkdir()
            (root / "kubernetes/.gitignore").write_text("/**/charts/\n")
            (root / "talos").mkdir()
            (root / "talos/secrets.yaml").write_text("apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: secret\n")

            # 1. Plain resource outside kubernetes/ renders, while chartHome outside the app is rejected loudly.
            (root / "docs").mkdir()
            (root / "docs/extra.yaml").write_text(
                "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: extra\ndata:\n  source: from-docs\n"
            )
            app_res = "kubernetes/projects/core/extres"
            (root / app_res).mkdir(parents=True)
            (root / app_res / "kustomization.yaml").write_text("resources:\n- ../../../../docs/extra.yaml\n")
            make_unpacked_chart(root / "docs/charts/demo-1.0.0", "demo", "1.0.0", "from-docs")
            app_ext = "kubernetes/projects/core/extchart"
            (root / app_ext).mkdir(parents=True)
            (root / app_ext / "kustomization.yaml").write_text(
                json.dumps(
                    {
                        "helmGlobals": {"chartHome": "../../../../docs/charts"},
                        "helmCharts": [{"releaseName": "r", "name": "demo", "repo": "https://charts.example.com", "version": "1.0.0"}],
                    }
                )
            )
            # 2. Gitignored local charts/ dir does not shadow pinned upstream chart or clear update discovery.
            app_ign = "kubernetes/projects/core/ignchart"
            (root / app_ign).mkdir(parents=True)
            (root / app_ign / "kustomization.yaml").write_text(
                json.dumps({"helmCharts": [{"releaseName": "r", "name": "demo", "repo": "https://charts.example.com", "version": "1.0.0"}]})
            )
            make_unpacked_chart(root / app_ign / "charts/demo-1.0.0", "demo", "1.0.0", "stale-local")
            # 3. Encrypted git-crypt file paths stay out of the render copy.
            app_sec = "kubernetes/projects/core/secapp"
            (root / app_sec).mkdir(parents=True)
            (root / app_sec / "kustomization.yaml").write_text("resources:\n- ../../../../talos/secrets.yaml\n")

            subprocess.run(["git", "add", "."], cwd=root, env=git_env, check=True)
            subprocess.run(["git", "commit", "-q", "-m", "init"], cwd=root, env=git_env, check=True)

            lock = [{"type": "chart", "repo": "https://charts.example.com", "name": "demo", "version": "1.0.0", "hash": "sha256-x"}]
            # Run from inside the /tmp checkout with a symlinked tool bin dir under /tmp on PATH.
            tools_bin = Path(shutil.which("kustomize")).parent
            tmp_bin = root / "tmp-tools-bin"
            tmp_bin.symlink_to(tools_bin)
            tmp_env = os.environ | {"PATH": f"{tmp_bin}{os.pathsep}{os.environ['PATH']}"}

            res_doc = run_offline_render(root, app_res, [], [], cwd=root, env=tmp_env)
            self.assertEqual(res_doc.returncode, 0, res_doc.stderr)
            self.assertEqual(parse_rendered_objs(res_doc.stdout)[0]["data"]["source"], "from-docs")
            for ext_entries, ext_paths in (([], []), (lock, [tgz])):
                res_ext = run_offline_render(root, app_ext, ext_entries, ext_paths, cwd=root, env=tmp_env)
                self.assertNotEqual(res_ext.returncode, 0)
                self.assertIn("is outside", res_ext.stderr)

            res_ign = run_offline_render(root, app_ign, lock, [tgz], cwd=root, env=tmp_env)
            self.assertEqual(res_ign.returncode, 0, res_ign.stderr)
            self.assertEqual(parse_rendered_objs(res_ign.stdout)[0]["data"]["source"], "from-upstream")

            # Verify repo_files excludes gitignored charts/ and secret files while keeping docs/charts.
            files = ks.repo_files(str(root))
            self.assertIn("docs/charts/demo-1.0.0/demo/Chart.yaml", files)
            self.assertNotIn("talos/secrets.yaml", files)
            self.assertFalse(any(f.startswith(f"{app_ign}/charts/") for f in files))

            res_sec = run_offline_render(root, app_sec, [], [], cwd=root, env=tmp_env)
            self.assertNotEqual(res_sec.returncode, 0)

            # Verify discover_sources_for_app ignores stale charts/ and preserves the chart entry.
            saved_cwd = os.getcwd()
            os.chdir(root)
            try:
                with tempfile.TemporaryDirectory() as cache_tmp:
                    cached = ks.OfflineBackend(lock, [str(tgz)], cache_tmp)
                    # Serve index.yaml locally from cached OfflineBackend so update needs no network.
                    orig_handle = ks.RecordingBackend.handle_https

                    def local_handle(self_rec, method, host, target, headers, body):
                        if target.endswith("/index.yaml"):
                            st, rsn, hdrs, data = cached.handle_https(method, host, target, headers, body)
                            self_rec._index_helm_repo(f"https://{host}", data)
                            return st, rsn, hdrs, data
                        return orig_handle(self_rec, method, host, target, headers, body)

                    with mock.patch.object(ks.RecordingBackend, "handle_https", local_handle):
                        recorded = ks.discover_sources_for_app(app_ign, cached_offline=cached)
                        self.assertExits(ks.discover_sources_for_app, app_ext, cached_offline=cached, match="is outside")
                self.assertEqual(len(recorded), 1)
                self.assertEqual(next(iter(recorded.values()))["name"], "demo")
            finally:
                os.chdir(saved_cwd)

    def test_committed_helm_home_outside_charts_submodules_and_wrapper_hardening(self):
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="k8s-r3-") as tmp:
            root, app = Path(tmp), "kubernetes/projects/core/demo"
            (root / app).mkdir(parents=True)
            tgz = root / "demo.tgz"
            make_chart_tgz(tgz, "demo", "1.0.0", "PINNED")
            entry = {"type": "chart", "repo": "https://charts.example.com", "name": "demo", "version": "1.0.0", "hash": "x"}
            chart = "helmCharts:\n- name: demo\n  releaseName: demo\n  repo: https://charts.example.com\n  version: 1.0.0\n"
            kustomization = root / app / "kustomization.yaml"

            # 1. Committed Helm configHome (including downloader plugins) is refused.
            plugin = root / app / "cfg/.data/plugins/evil"
            plugin.mkdir(parents=True)
            (plugin / "plugin.yaml").write_text(
                "name: evil\nversion: 0.1.0\nusage: x\ndescription: x\ncommand: get.sh\n"
                "downloaders:\n- command: get.sh\n  protocols: [evil]\n"
            )
            for field in ("helmGlobals", "HelmGlobals"):
                with self.subTest(field=field):
                    kustomization.write_text(f"{field}:\n  configHome: {app}/cfg\n{chart}")
                    res = run_offline_render(root, app, [entry], [tgz])
                    self.assertNotEqual(res.returncode, 0)
                    self.assertIn("configHome isn't supported", res.stderr)

            # 2. Any chartHome, symlink, chart name, additionalValuesFiles, or generator pointing outside the app fails loudly.
            (root / app / "link").symlink_to("/usr")
            make_unpacked_chart(root / "docs/vendor/demo-1.0.0", "demo", "1.0.0", "DECOY")
            (root / app / "vendor-link").symlink_to("../../../../docs/vendor")
            (root / "docs/extra-values.yaml").write_text("flag: true\n")
            for home in (
                "/usr",
                "link",
                "vendor-link",
                "../../../../docs/vendor",
                "../../../../../../tmp/kustomize-helm-evil",
            ):
                with self.subTest(chart_home=home):
                    kustomization.write_text(f"helmGlobals:\n  chartHome: {home}\n{chart}")
                    res = run_offline_render(root, app, [entry], [tgz])
                    self.assertNotEqual(res.returncode, 0)
                    self.assertIn("is outside", res.stderr)
                    self.assertNotIn("DECOY", res.stdout)

            # ../ paths can't name the render copy, and a decoy outside the app is rejected even alongside a pinned base.
            for base, globals_ in (
                ("a", ""),
                ("b", "helmGlobals:\n  chartHome: ../../../../../../tree/docs/vendor\n"),
            ):
                (root / app / base).mkdir()
                (root / app / base / "kustomization.yaml").write_text(
                    globals_ + chart.replace("releaseName: demo", f"releaseName: {base}")
                )
            kustomization.write_text("resources:\n- a\n- b\n")
            res = run_offline_render(root, app, [entry], [tgz])
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("is outside", res.stderr)
            self.assertNotIn("DECOY", res.stdout)

            # Chart name traversal, outside additionalValuesFiles, and HelmChartInflationGenerator configHome/chartHome fail loudly.
            kustomization.write_text(
                "helmCharts:\n- name: ../../evil\n  releaseName: demo\n  repo: https://charts.example.com\n  version: 1.0.0\n"
            )
            res = run_offline_render(root, app, [entry], [tgz])
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("is outside", res.stderr)

            kustomization.write_text(chart + "  additionalValuesFiles:\n  - ../../../../docs/extra-values.yaml\n")
            res = run_offline_render(root, app, [entry], [tgz])
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("is outside", res.stderr)

            (root / app / "local-values.yaml").write_text("flag: true\n")
            kustomization.write_text(chart + "  additionalValuesFiles:\n  - local-values.yaml\n")
            res = run_offline_render(root, app, [entry], [tgz])
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual(parse_rendered_objs(res.stdout)[0]["data"]["flag"], "true")

            for gen_field, gen_val, expected in (
                ("configHome", f"{app}/cfg", "configHome isn't supported"),
                ("chartHome", "../../../../docs/vendor", "is outside"),
            ):
                with self.subTest(gen_field=gen_field):
                    (root / app / "gen.yaml").write_text(
                        "apiVersion: builtin\nkind: HelmChartInflationGenerator\nmetadata:\n  name: g\n"
                        f"{gen_field}: {gen_val}\nname: demo\nrepo: https://charts.example.com\nversion: 1.0.0\nreleaseName: g\n"
                    )
                    kustomization.write_text("generators:\n- gen.yaml\n")
                    res = run_offline_render(root, app, [entry], [tgz])
                    self.assertNotEqual(res.returncode, 0)
                    self.assertIn(expected, res.stderr)

            # 3. Symlinked Python under /tmp and inherited cache/plugin/TLS env vars still work (clean_env strips them).
            self.assertEqual(
                ks.clean_env({"PATH": "/bin", "HELM_PLUGINS": "/x", "XDG_DATA_HOME": "/y", "SSL_CERT_DIR": "/z"}),
                {"PATH": "/bin"},
            )
            kustomization.write_text(chart)
            tmp_py = root / "tmp-python3"
            tmp_py.symlink_to(sys.executable)
            (root / app / ks.LOCK).write_text(json.dumps([entry]))
            with tempfile.TemporaryDirectory() as store_tmp:
                os.symlink(str(tgz), os.path.join(store_tmp, "0"))
                code = (
                    "import importlib.util, sys;"
                    f"spec = importlib.util.spec_from_file_location('ks', {str(REPO_ROOT / '.github/scripts/kubernetes-sources.py')!r});"
                    "m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m);"
                    f"sys.exit(m.render({str(root)!r}, {app!r}, store_dir={store_tmp!r}))"
                )
                # Without clean_env, HELM_PLUGINS fails HELM_WRAPPER and HELM_REPOSITORY_CACHE=/etc/hosts fails helm pull.
                dirty_env = os.environ | {
                    "HELM_PLUGINS": "/nonexistent/plugins",
                    "HELM_REPOSITORY_CACHE": "/etc/hosts",
                    "XDG_CACHE_HOME": "/etc/hosts",
                    "SSL_CERT_DIR": "/nonexistent/certs",
                }
                res = subprocess.run([str(tmp_py), "-B", "-c", code], capture_output=True, text=True, env=dirty_env)
            self.assertEqual(res.returncode, 0, res.stderr)

            # 4. HELM_WRAPPER parses global/subcommand flags, confines paths to app_dir, and blocks plugins and configHome.
            w_tmp = root / "wtmp"
            w_tree = root / "wtree"
            w_app = w_tree / app
            k_helm = w_tmp / "kustomize-helm-1/helm"
            w_tmp.mkdir()
            w_app.mkdir(parents=True)
            k_helm.mkdir(parents=True)
            w_untar = str(w_app / "charts/demo-1.0.0")
            w_decoy = w_tree / "docs/vendor/demo"
            w_decoy.mkdir(parents=True)
            wrapper = root / "helm-wrapper"
            ks.write_helm_wrapper(
                str(wrapper),
                os.path.realpath(sys.executable),
                "/bin/true",
                os.path.realpath(str(w_app)),
                app,
                ["1.0.0"],
            )
            w_env = {
                "TMPDIR": str(w_tmp),
                "HELM_CONFIG_HOME": str(k_helm),
                "HELM_CACHE_HOME": str(k_helm / ".cache"),
                "HELM_DATA_HOME": str(k_helm / ".data"),
            }
            for w_args, expected in (
                (
                    ["--burst-limit", "100", "pull", "--untar", "--untardir", w_untar, "--repo", "https://charts.example.com", "--version", "^1.0.0", "demo"],
                    "exact version",
                ),
                (
                    ["--qps", "50", "pull", "--untar", "--untardir", w_untar, "--repo", "https://charts.example.com", "--version", "^1.0.0", "demo"],
                    "exact version",
                ),
                (
                    ["--content-cache", str(k_helm.parent / "cache"), "pull", "--untar", "--untardir", w_untar, "--repo", "https://charts.example.com", "--version", "^1.0.0", "demo"],
                    "exact version",
                ),
                (["--content-cache", "/usr", "version", "--short"], "is outside"),
                (["--unknown-flag", "1", "pull", "--untardir", w_untar, "--repo", "https://charts.example.com", "--version", "1.0.0", "demo"], "Unsupported global Helm flag"),
                (["pull", "--untardir=/usr", "--repo", "https://charts.example.com", "--version", "1.0.0", "demo"], "is outside"),
                (["pull", "--repo", "https://charts.example.com", "--version", "1.0.0", "demo"], "is outside"),
                (["pull", "--untardir", w_untar, "--repo", "evil://charts.example.com", "--version", "1.0.0", "demo"], "Unsupported Helm chart repo"),
                (["pull", "--untardir", w_untar, "--version", "1.0.0", "file:///tmp/demo.tgz"], "Unsupported Helm chart reference"),
                (["template", "demo", str(w_decoy)], "is outside"),
                (["template", "demo", "docs/vendor/demo"], "is outside"),
                (["template", "demo", str(w_app / "charts/demo"), "--post-renderer=/bin/sh"], "Unsupported Helm template flag"),
                (["plugin", "list"], "Unsupported Helm subcommand"),
            ):
                with self.subTest(wrapper_args=w_args):
                    res = subprocess.run([str(wrapper), *w_args], capture_output=True, text=True, env=w_env, cwd=w_tree)
                    self.assertNotEqual(res.returncode, 0)
                    self.assertIn(expected, res.stderr)

            # Only Kustomize's own Helm home is accepted, not one inside a chart unpacked beside it or with plugins.
            for bad_home in (
                f"{k_helm}/demo-1.0.0/demo/cfg",
                f"{w_tmp}/kustomize-helm-evil/helm",
                "wtmp/kustomize-helm-1/helm",
            ):
                with self.subTest(bad_home=bad_home):
                    env = w_env | {
                        "HELM_CONFIG_HOME": bad_home,
                        "HELM_CACHE_HOME": f"{bad_home}/.cache",
                        "HELM_DATA_HOME": f"{bad_home}/.data",
                    }
                    res = subprocess.run([str(wrapper), "version", "--short"], capture_output=True, text=True, env=env, cwd=root)
                    self.assertNotEqual(res.returncode, 0)
                    self.assertIn("configHome isn't supported", res.stderr)

            res = subprocess.run(
                [str(wrapper), "version", "--short"],
                capture_output=True,
                text=True,
                env=w_env | {"HELM_PLUGINS": "/tmp/evil"},
                cwd=w_tree,
            )
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("Unsupported Helm environment variables", res.stderr)

            (k_helm / ".data/plugins").mkdir(parents=True)
            res = subprocess.run([str(wrapper), "version", "--short"], capture_output=True, text=True, env=w_env, cwd=w_tree)
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("plugins aren't supported", res.stderr)
            (k_helm / ".data/plugins").rmdir()

            # 5. Git submodules are refused because Argo CD checks them out while CI doesn't.
            subprocess.run(["git", "init", "-q"], cwd=root, check=True)
            subprocess.run(
                ["git", "update-index", "--add", "--cacheinfo", f"160000,{'1' * 40},{app}/vendor"], cwd=root, check=True
            )
            res = run_offline_render(root, app, [entry], [tgz])
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("submodules aren't supported", res.stderr)

    def test_cli_path_confinement_utf8_identity_and_hash_regex(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "kubernetes/projects/apps/charts").mkdir(parents=True)
            (root / "kubernetes/projects/core").mkdir(parents=True)
            (root / "kubernetes/projects/core/linked").symlink_to(root / "kubernetes/projects/apps/charts")
            for bad in ("../etc", "/tmp/foo", "kubernetes/projects/core/*", "kubernetes/projects/core/linked"):
                with self.subTest(bad=bad):
                    self.assertExits(ks.validate_apps, [bad], str(root))
            self.assertEqual(ks.validate_apps(["kubernetes/projects/apps/charts/"], str(root)), ["kubernetes/projects/apps/charts"])

        self.assertIn("café", ks.identity({"type": "file", "url": "https://example.com/café.yaml", "hash": "x"}))
        good_err = (
            "error: hash mismatch in fixed-output derivation "
            "'/nix/store/0123456789abcdefghijklmnpqrsvwxy-foo-source-0123456789abcdef.drv':\n"
            "         specified: sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=\n"
            "            got:    sha256-TiMy4nPuNnF2tb3Y+wwXofYEYqigWswuSo6po6LmnXY=\n"
        )
        self.assertEqual(
            ks.HASH_MISMATCH_RE.findall(good_err),
            [("0123456789abcdef", "sha256-TiMy4nPuNnF2tb3Y+wwXofYEYqigWswuSo6po6LmnXY=")],
        )
        self.assertEqual(
            ks.HASH_MISMATCH_RE.findall("builder output: -source-0123456789abcdef.drv': specified: x got: y\n"), []
        )

    def test_proxy_recorder_cgi_and_chart_archive_edge_cases(self):
        # 1. ProxyServer rejects malformed CONNECT ports and mismatched Host headers.
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            file_a = root / "a.yaml"
            file_a.write_text("ok: true\n")
            lock = [{"type": "file", "url": "https://files.example.com/a.yaml", "hash": "sha256-x"}]
            backend = ks.OfflineBackend(lock, [str(file_a)], str(root / "work"))
            (root / "proxy").mkdir()
            ca_key_dir = root / "cakey"
            ca_key_dir.mkdir(mode=0o700)
            with ks.ProxyServer(backend, str(root / "proxy"), ca_key_dir=str(ca_key_dir)) as proxy:
                self.assertFalse((root / "proxy/ca.key").exists())
                self.assertEqual(os.stat(ca_key_dir / "ca.key").st_mode & 0o777, 0o600)

                with socket.create_connection(("127.0.0.1", proxy.port)) as sock:
                    sock.sendall(b"CONNECT files.example.com:abc HTTP/1.1\r\nHost: files.example.com:abc\r\n\r\n")
                    self.assertTrue(sock.recv(4096).startswith(b"HTTP/1.1 400"))

                for bad_port in (b"\xb3\xb3\xb3", b"0443"):
                    with self.subTest(bad_port=bad_port):
                        with socket.create_connection(("127.0.0.1", proxy.port)) as sock:
                            sock.sendall(b"CONNECT files.example.com:" + bad_port + b" HTTP/1.1\r\nHost: files.example.com\r\n\r\n")
                            self.assertTrue(sock.recv(4096).startswith(b"HTTP/1.1 400"))

                for inner_req in (
                    b"GET /a.yaml HTTP/1.1\r\nHost: evil.example.com\r\nConnection: close\r\n\r\n",
                    b"GET /a.yaml HTTP/1.1\r\nHost: evil.example.com\r\nHost: files.example.com\r\nConnection: close\r\n\r\n",
                ):
                    with self.subTest(inner_req=inner_req):
                        with socket.create_connection(("127.0.0.1", proxy.port)) as sock:
                            sock.sendall(b"CONNECT files.example.com:443 HTTP/1.1\r\nHost: files.example.com:443\r\n\r\n")
                            self.assertTrue(sock.recv(4096).startswith(b"HTTP/1.1 200"))
                            ctx = ssl.create_default_context(cafile=proxy.ca.ca_cert)
                            with ctx.wrap_socket(sock, server_hostname="files.example.com") as tls:
                                tls.sendall(inner_req)
                                self.assertTrue(tls.recv(4096).startswith(b"HTTP/1.1 400"))

            # URL fragments on OCI and Git endpoints fail closed with 403 and record violations.
            tgz_oci = root / "oci.tgz"
            make_chart_tgz(tgz_oci, "demo", "1.0.0", "ok")
            mirror, _ = make_git_mirror(root, tag="v1.0.0")
            frag_backend = ks.OfflineBackend(
                [
                    {"type": "chart", "repo": "oci://ghcr.io/org/charts", "name": "demo", "version": "1.0.0", "hash": "x"},
                    {"type": "git", "url": "https://github.com/org/repo", "ref": "v1.0.0", "hash": "x"},
                ],
                [str(tgz_oci), str(mirror)],
                str(root / "fragwork"),
            )
            for host, target in (
                ("ghcr.io", "/v2/org/charts/demo/manifests/1.0.0#frag"),
                ("github.com", "/org/repo/info/refs?service=git-upload-pack#frag"),
            ):
                with self.subTest(frag_target=target):
                    st, _, _, _ = frag_backend.handle_https("GET", host, target, {}, b"")
                    self.assertEqual(st, 403)
            self.assertEqual(len(frag_backend.violations), 2)

        # 2. RecordingBackend forces Accept-Encoding: identity and decompresses forced gzip responses.
        seen_accept = []

        class FakeResp:
            def __init__(self, body, headers):
                self.status = 200
                self.reason = "OK"
                self._body = body
                self._headers = headers

            def read(self):
                return self._body

            def getheaders(self):
                return list(self._headers.items())

            def getheader(self, name):
                for k, v in self._headers.items():
                    if k.lower() == name.lower():
                        return v
                return None

        responses = {
            "/index.yaml": gzip.compress(b"entries:\n  demo:\n  - version: 1.0.0\n    urls: [demo-1.0.0.tgz]\n"),
            "/v2/org/demo/manifests/1.0.0": gzip.compress(
                json.dumps(
                    {
                        "config": {"digest": "sha256:aaa"},
                        "layers": [{"mediaType": "application/vnd.cncf.helm.chart.content.v1.tar+gzip", "digest": "sha256:bbb"}],
                    }
                ).encode()
            ),
            "/org/repo/info/refs?service=git-upload-pack": gzip.compress(
                b"001e# service=git-upload-pack\n0000003f0123456789abcdef0123456789abcdef01234567 refs/tags/v1.0.0\n0000"
            ),
        }

        class FakeConn:
            def __init__(self, *args, **kwargs):
                self._target = None

            def request(self, method, target, body=None, headers=None):
                seen_accept.append((target, (headers or {}).get("accept-encoding")))
                self._target = target

            def getresponse(self):
                return FakeResp(responses[self._target], {"Content-Encoding": "gzip", "Content-Type": "application/octet-stream"})

            def close(self):
                pass

        rec = ks.RecordingBackend()
        with mock.patch.object(ks.http.client, "HTTPSConnection", FakeConn):
            st, _, hdrs, _ = rec.handle_https("GET", "charts.example.com", "/index.yaml", {"accept-encoding": "gzip"}, b"")
            self.assertEqual(st, 200)
            self.assertNotIn("content-encoding", {k.lower() for k in hdrs})
            self.assertIn("https://charts.example.com/demo-1.0.0.tgz", rec._chart_tgz_map)

            st, _, hdrs, _ = rec.handle_https("GET", "ghcr.io", "/v2/org/demo/manifests/1.0.0", {"accept-encoding": "gzip"}, b"")
            self.assertEqual(st, 200)
            self.assertTrue(any(s["repo"] == "oci://ghcr.io/org" and s["name"] == "demo" for s in rec.recorded.values()))

            st, _, _, _ = rec.handle_https("GET", "github.com", "/org/repo/info/refs?service=git-upload-pack", {"accept-encoding": "gzip"}, b"")
            self.assertEqual(st, 200)
            tags, _ = rec._git_refs["https://github.com/org/repo"]
            self.assertEqual(tags.get("0123456789abcdef0123456789abcdef01234567"), {"v1.0.0"})
        self.assertTrue(all(enc == "identity" for _, enc in seen_accept))

        # Raw RFC 1951 deflate responses decompress cleanly in RecordingBackend.
        compressor = zlib.compressobj(wbits=-zlib.MAX_WBITS)
        raw_deflate = compressor.compress(b"entries:\n  raw:\n  - version: 1.0.0\n    urls: [raw-1.0.0.tgz]\n") + compressor.flush()

        class FakeDeflateConn(FakeConn):
            def getresponse(self):
                return FakeResp(raw_deflate, {"Content-Encoding": "deflate", "Content-Type": "application/x-yaml"})

        with mock.patch.object(ks.http.client, "HTTPSConnection", FakeDeflateConn):
            st, _, hdrs, _ = rec.handle_https("GET", "raw.example.com", "/index.yaml", {}, b"")
            self.assertEqual(st, 200)
            self.assertNotIn("content-encoding", {k.lower() for k in hdrs})
            self.assertIn("https://raw.example.com/raw-1.0.0.tgz", rec._chart_tgz_map)
            self.assertEqual(rec.handle_https("GET", "raw.example.com", "/index.yaml#frag", {}, b"")[0], 403)
            self.assertTrue(any("fragment" in err.lower() for err in rec.errors))

        # 3. run_git_http_backend splits on the earliest header/body separator (\n\n before \r\n\r\n in body).
        fake_proc = subprocess.CompletedProcess([], 0, stdout=b"Content-Type: text/plain\n\nBIN\r\n\r\nDATA", stderr=b"")
        with mock.patch.object(ks.subprocess, "run", side_effect=[subprocess.CompletedProcess([], 0, stdout="/usr/libexec/git-core\n"), fake_proc]):
            status, _, hdrs, body = ks.run_git_http_backend("/tmp", "r.git", "GET", "/info/refs", "", {}, b"")
            self.assertEqual(status, 200)
            self.assertEqual(hdrs.get("Content-Type"), "text/plain")
            self.assertEqual(body, b"BIN\r\n\r\nDATA")

        # 4. extract_chart_yaml_json skips symlinks and accepts ./chart/Chart.yaml.
        with tempfile.TemporaryDirectory() as tmp:
            tgz = Path(tmp) / "edge.tgz"
            with tarfile.open(tgz, "w:gz") as tf:
                link = tarfile.TarInfo("demo/Chart.yaml")
                link.type = tarfile.SYMTYPE
                link.linkname = "/etc/hostname"
                tf.addfile(link)
                data = b"apiVersion: v2\nname: demo\nversion: 1.0.0\n"
                reg = tarfile.TarInfo("./demo/Chart.yaml")
                reg.size = len(data)
                tf.addfile(reg, io.BytesIO(data))
            parsed = json.loads(ks.extract_chart_yaml_json(str(tgz)))
            self.assertEqual(parsed["name"], "demo")

        # 5. prefetch() GC-root digest uses delimiters so boundary shifts cannot collide.
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            subprocess.run(["git", "init", "-q"], cwd=root, check=True)
            (root / "nixos/modules").mkdir(parents=True)
            app = "kubernetes/projects/core/demo"
            (root / app).mkdir(parents=True)
            (root / app / "sources.lock.json").write_text('[{"type":"file","url":"https://a.example/x","hash":"sha256-x"}]\n')

            def fake_prefetch_key(flake_text, lock_text):
                (root / "nixos/flake.nix").write_text(flake_text)
                (root / "nixos/flake.lock").write_text(lock_text)
                (root / "nixos/modules/checks.nix").write_text("")
                seen_links = []

                def fake_run(cmd, *args, **kwargs):
                    if cmd[:2] == ["git", "rev-parse"]:
                        return subprocess.CompletedProcess(cmd, 0, stdout=str(root / ".git") + "\n")
                    if cmd[:2] == ["nix", "build"] and "--out-link" in cmd:
                        seen_links.append(cmd[cmd.index("--out-link") + 1])
                        Path(seen_links[-1]).symlink_to(root)
                        return subprocess.CompletedProcess(cmd, 0, stdout="")
                    if cmd[:2] == ["nix", "build"]:
                        return subprocess.CompletedProcess(cmd, 0, stdout=str(root) + "\n")
                    return subprocess.CompletedProcess(cmd, 0, stdout="")

                saved = os.getcwd()
                os.chdir(root)
                try:
                    with mock.patch.object(ks.subprocess, "run", side_effect=fake_run):
                        ks.prefetch([app])
                finally:
                    os.chdir(saved)
                return seen_links[0]

            k1 = fake_prefetch_key("ab", "cd")
            k2 = fake_prefetch_key("a", "bcd")
            self.assertNotEqual(k1, k2)


if __name__ == "__main__":
    unittest.main()
