#!/usr/bin/env python3
"""Pin, prefetch, and render Kubernetes apps offline through native tool transports.

An app with remote sources has a sources.lock.json pinning each file, Git mirror,
and Helm chart by hash in nixos/modules/checks.nix. Offline rendering runs
kustomize, git, and helm (through an exact-version check on pull) against a local
TLS-terminating HTTPS proxy that serves only the app's pinned Nix store outputs
and refuses everything else.

  update [--refresh] [APP...]
      Discover each app's remote sources by running kustomize through a
      recording proxy, fetch Nix hashes, and write sources.lock.json.
  prefetch [APP...]
      Realize ./nixos#kubernetes-sources."<project>/<app>" into GC roots.
  render [--allow-unused] ROOT APP
      Render APP from ROOT offline in an isolated namespace to stdout.

Run from the repository root through .github/scripts/check-tools.sh.
"""

import argparse
import fcntl
import gzip
import hashlib
import http.client
import json
import os
import re
import shutil
import socket
import socketserver
import ssl
import struct
import subprocess
import sys
import tarfile
import tempfile
import threading
import zlib
from urllib.parse import parse_qs, urljoin, urlsplit

LOCK = "sources.lock.json"
MODULE = "nixos/modules/checks.nix"
FLAKE_FILES = ("nixos/flake.nix", "nixos/flake.lock", MODULE)
UPDATE = ".github/scripts/check-tools.sh .github/scripts/kubernetes-sources.py update"
GIT_HOSTS = frozenset({"github.com"})
# GitHub serves file contents on these routes, where Kustomize uses HTTP over Git.
GITHUB_FILE_ROUTES = frozenset(
    {
        "archive",
        "assets",
        "blob",
        "commit",
        "commits",
        "compare",
        "files",
        "pull",
        "raw",
        "releases",
        "suites",
        "tarball",
        "zipball",
    }
)
APP_RE = re.compile(r"^kubernetes/projects/([A-Za-z0-9][A-Za-z0-9._-]*)/([A-Za-z0-9][A-Za-z0-9._-]*)$")
HOST_RE = re.compile(r"^[A-Za-z0-9.-]+$")
CHART_NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*$")
CHART_VERSION_RE = re.compile(r"^v?([0-9]+)\.([0-9]+)\.([0-9]+)(?:-([0-9A-Za-z.-]+))?(?:\+([0-9A-Za-z.-]+))?$")
COMMIT_SHA_RE = re.compile(r"^[0-9a-f]{40}$")
GIT_REF_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._/-]*$")
HASH_MISMATCH_RE = re.compile(
    r"error: hash mismatch in fixed-output derivation '/nix/store/[0-9a-z]{32}-[^\n]*-source-([0-9a-f]{16})\.drv':"
    r"\s+specified:\s+sha256-A{43}=\s+got:\s+(sha256-[A-Za-z0-9+/]{43}=)"
)
OCI_MANIFEST_RE = re.compile(r"^/v2/(.+)/manifests/([^/]+)$")
OCI_REALM_RE = re.compile(r'realm="([^"]+)"')
# Encrypted git-crypt files stay out of render copies.
SECRET_FILES = ("talos/secrets.yaml", "network/terraform.tfvars")
# Short names that Git resolves to something other than a tag.
NON_TAG_PREFIXES = ("heads/", "pull/", "refs/", "remotes/", "tags/")
# Host cache, plugin, and TLS env vars that must not leak into offline renders.
STRIP_ENV_PREFIXES = ("HELM_", "XDG_")
STRIP_ENV_EXACT = ("SSL_CERT_DIR",)
# Runs helm for Kustomize, rejecting configHome, plugins, unknown commands or
# flags, unpinned chart versions, and any chart or values path outside the app.
HELM_WRAPPER = """#!{python} -I
import os, re, sys

args = sys.argv[1:]
tmp = os.path.realpath(os.environ["TMPDIR"])
app_dir = {app_dir!r}
app = {app!r}
allowed = {allowed!r}


def in_dir(path, base):
    real = os.path.realpath(path)
    return real != base and os.path.commonpath([base, real]) == base


# Kustomize passes configHome on as written, so only its own random directory matches.
cfg = os.environ.get("HELM_CONFIG_HOME", "")
if (
    not re.fullmatch(re.escape(tmp) + r"/kustomize-helm-[0-9]+/helm", cfg)
    or os.path.realpath(cfg) != cfg
    or os.environ.get("HELM_CACHE_HOME") != cfg + "/.cache"
    or os.environ.get("HELM_DATA_HOME") != cfg + "/.data"
    or os.path.realpath(cfg + "/.cache") != cfg + "/.cache"
    or os.path.realpath(cfg + "/.data") != cfg + "/.data"
):
    sys.exit("helmGlobals.configHome isn't supported")
extra_helm = sorted(
    k
    for k in os.environ
    if k.startswith("HELM_")
    and k not in ("HELM_CONFIG_HOME", "HELM_CACHE_HOME", "HELM_DATA_HOME", "HELM_NO_PLUGINS")
)
if extra_helm:
    sys.exit(f"Unsupported Helm environment variables: {{', '.join(extra_helm)}}")
if os.path.lexists(os.path.join(cfg, ".data", "plugins")):
    sys.exit("Helm plugins aren't supported")
kustomize_dir = os.path.dirname(cfg)

i = 0
bool_flags = ("--debug", "-h", "--help", "--kube-insecure-skip-tls-verify")
value_flags = (
    "--burst-limit", "--color", "--colour", "--content-cache",
    "--kube-apiserver", "--kube-as-group", "--kube-as-user", "--kube-ca-file",
    "--kube-context", "--kube-tls-server-name", "--kube-token", "--kubeconfig",
    "-n", "--namespace", "--qps", "--registry-config", "--repository-cache", "--repository-config",
)
path_global_flags = (
    "--content-cache", "--kube-ca-file", "--kubeconfig",
    "--registry-config", "--repository-cache", "--repository-config",
)
while i < len(args) and args[i].startswith("-"):
    flag = args[i]
    name, has_eq, val = flag.partition("=")
    if not has_eq and flag in value_flags:
        if i + 1 >= len(args):
            sys.exit(f"Missing value for global Helm flag: {{flag}}")
        val = args[i + 1]
        i += 2
    elif flag in bool_flags or (has_eq and name in (*bool_flags, *value_flags)):
        i += 1
    else:
        sys.exit(f"Unsupported global Helm flag: {{flag}}")
    if name in path_global_flags and not in_dir(val, kustomize_dir) and not in_dir(val, app_dir):
        sys.exit(f"Helm path {{val}} is outside {{app}}")

if i >= len(args):
    sys.exit("Missing Helm subcommand")
subcmd = args[i]
rest = args[i + 1 :]


def parse_subcmd(argv, sub_bool, sub_val):
    opts, pos, j = [], [], 0
    while j < len(argv):
        arg = argv[j]
        if arg == "--":
            pos.extend(argv[j + 1 :])
            break
        if arg.startswith("-"):
            name, has_eq, val = arg.partition("=")
            if not has_eq and arg in sub_val:
                if j + 1 >= len(argv):
                    sys.exit(f"Missing value for Helm {{subcmd}} flag: {{arg}}")
                opts.append((name, argv[j + 1]))
                j += 2
            elif arg in sub_bool or (has_eq and name in sub_bool):
                opts.append((name, val if has_eq else ""))
                j += 1
            elif has_eq and name in sub_val:
                opts.append((name, val))
                j += 1
            else:
                sys.exit(f"Unsupported Helm {{subcmd}} flag: {{arg}}")
        else:
            pos.append(arg)
            j += 1
    return opts, pos


if subcmd == "version":
    _, pos = parse_subcmd(rest, ("--short",), ())
    if pos:
        sys.exit(f"Unexpected arguments to helm version: {{pos}}")
elif subcmd == "pull":
    opts, pos = parse_subcmd(rest, ("--untar", "--devel"), ("--untardir", "--repo", "--version"))
    version = untardir = repo = None
    for name, val in opts:
        if name == "--version":
            if version is not None:
                sys.exit("Duplicate --version flag passed to helm pull")
            version = val
        elif name == "--untardir":
            if untardir is not None:
                sys.exit("Duplicate --untardir flag passed to helm pull")
            untardir = val
        elif name == "--repo":
            if repo is not None:
                sys.exit("Duplicate --repo flag passed to helm pull")
            repo = val
    if not untardir or not in_dir(untardir, app_dir):
        sys.exit(f"Helm chartHome/untardir {{untardir!r}} is outside {{app}}")
    if len(pos) != 1:
        sys.exit(f"Unexpected positional arguments to helm pull: {{pos}}")
    chart_ref = pos[0]
    if repo is not None:
        if not repo.startswith("https://"):
            sys.exit(f"Unsupported Helm chart repo: {{repo}}")
        if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", chart_ref):
            sys.exit(f"Invalid Helm chart name: {{chart_ref}}")
    elif not chart_ref.startswith("oci://") or ".." in chart_ref.split("/"):
        sys.exit(f"Unsupported Helm chart reference: {{chart_ref}}")
    if allowed is not None and (not version or version not in allowed):
        sys.exit(f"Helm chart version {{version!r}} isn't an exact version in sources.lock.json")
elif subcmd == "template":
    opts, pos = parse_subcmd(
        rest,
        ("--include-crds", "--skip-tests", "--no-hooks", "--debug", "--devel"),
        ("--namespace", "-n", "--name-template", "-f", "--values", "--api-versions", "-a", "--kube-version"),
    )
    if len(pos) not in (1, 2):
        sys.exit(f"Unexpected positional arguments to helm template: {{pos}}")
    chart_path = pos[-1]
    if not in_dir(chart_path, app_dir) or not os.path.isdir(os.path.realpath(chart_path)):
        sys.exit(f"Helm chart path {{chart_path}} is outside {{app}}")
    for name, val in opts:
        if name in ("-f", "--values"):
            real = os.path.realpath(val)
            if not in_dir(real, app_dir) and os.path.dirname(real) != kustomize_dir:
                sys.exit(f"Helm values file {{val}} is outside {{app}}")
else:
    sys.exit(f"Unsupported Helm subcommand: {{subcmd}}")

os.execv({helm!r}, ["helm", *args])
"""
SIOCSIFFLAGS = 0x8914
IFF_UP = 0x1
IFF_RUNNING = 0x8

# Git exports these to hooks, which would redirect Git and Nix to the index.
for _var in ("GIT_DIR", "GIT_INDEX_FILE", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_PREFIX"):
    os.environ.pop(_var, None)


def has_control_or_space(value):
    return any(c.isspace() or ord(c) < 32 or ord(c) == 127 for c in value)


def app_key(app):
    return app.removeprefix("kubernetes/projects/")


def installable(app):
    return f'./nixos#kubernetes-sources."{app_key(app)}"'


def identity(source):
    """Identifies a source without its hash, matching checks.nix."""
    return json.dumps(
        {k: v for k, v in source.items() if k != "hash"},
        ensure_ascii=False,
        sort_keys=True,
        separators=(",", ":"),
    )


def discover_apps(root="."):
    projects_dir = os.path.join(root, "kubernetes/projects")
    if not os.path.isdir(projects_dir):
        return []
    found = []
    for project in sorted(os.scandir(projects_dir), key=lambda e: e.name):
        if project.is_symlink() or not project.is_dir():
            continue
        for app in sorted(os.scandir(project.path), key=lambda e: e.name):
            if app.is_symlink() or not app.is_dir():
                continue
            found.append(f"kubernetes/projects/{project.name}/{app.name}")
    return found


def repo_files(root):
    """Lists tracked and non-ignored files in a Git checkout, or None outside Git."""
    if not os.path.exists(os.path.join(root, ".git")):
        return None
    staged = subprocess.run(["git", "-C", root, "ls-files", "-z", "--stage"], check=True, stdout=subprocess.PIPE).stdout
    # Argo CD checks submodules out, but CI doesn't.
    if any(entry.startswith(b"160000 ") for entry in staged.split(b"\0")):
        sys.exit("Git submodules aren't supported by offline rendering.")
    out = subprocess.run(
        ["git", "-C", root, "ls-files", "-z", "--cached", "--others", "--exclude-standard"],
        check=True,
        stdout=subprocess.PIPE,
    ).stdout
    return [f for f in os.fsdecode(out).split("\0") if f and f not in SECRET_FILES]


def copy_tree(src, dst, files):
    """Copies the checkout tree without gitignored files or git-crypt secrets."""
    if files is None:
        ignore = {os.path.join(src, f) for f in SECRET_FILES}
        shutil.copytree(
            src,
            dst,
            symlinks=True,
            ignore=lambda d, names: [n for n in names if os.path.join(d, n) in ignore or n == ".git"],
        )
        return
    os.makedirs(dst, exist_ok=True)
    for rel in files:
        path = os.path.join(src, rel)
        if os.path.lexists(path) and (os.path.islink(path) or not os.path.isdir(path)):
            dst_path = os.path.join(dst, rel)
            os.makedirs(os.path.dirname(dst_path), exist_ok=True)
            shutil.copy2(path, dst_path, follow_symlinks=False)


def validate_apps(apps, root="."):
    if not os.path.isdir(root):
        sys.exit(f"Root directory not found: {root}")
    projects_real = os.path.realpath(os.path.join(root, "kubernetes/projects"))
    validated = []
    for raw in apps:
        app = raw.rstrip("/")
        if not APP_RE.fullmatch(app):
            sys.exit(f"Invalid app path: {raw}\nExpected kubernetes/projects/<project>/<app>.")
        app_path = os.path.join(root, app)
        project_path = os.path.dirname(app_path)
        if os.path.islink(project_path) or os.path.islink(app_path) or not os.path.isdir(app_path):
            sys.exit(f"App directory not found or is a symlink: {app}")
        if os.path.commonpath([projects_real, os.path.realpath(app_path)]) != projects_real:
            sys.exit(f"App path escapes kubernetes/projects: {app}")
        validated.append(app)
    return validated


def lock_path(app, root="."):
    if not APP_RE.fullmatch(app):
        sys.exit(f"Invalid app path: {app}")
    path = os.path.join(root, app, LOCK)
    if os.path.islink(path):
        sys.exit(f"{path}: refusing symlinked lock file")
    projects_real = os.path.realpath(os.path.join(root, "kubernetes/projects"))
    parent_real = os.path.realpath(os.path.join(root, app))
    if os.path.commonpath([projects_real, parent_real]) != projects_real:
        sys.exit(f"{path}: lock path escapes kubernetes/projects")
    return path


def read_lock(app, root="."):
    path = lock_path(app, root)
    try:
        with open(path) as file:
            data = json.load(file)
    except FileNotFoundError:
        return []
    if not isinstance(data, list):
        sys.exit(f"{path}: expected a JSON array")
    return data


def write_lock(app, sources):
    path = lock_path(app, ".")
    if sources:
        with open(path, "w") as file:
            file.write(json.dumps(sources, indent=2) + "\n")
        # Nix only sees files that Git knows about.
        subprocess.run(["git", "add", "--intent-to-add", path], check=True)
    elif os.path.exists(path):
        os.remove(path)
        subprocess.run(["git", "reset", "--quiet", "--", path], check=True)


def validate_git_ref(ref):
    if COMMIT_SHA_RE.fullmatch(ref):
        return True
    tag = ref.removeprefix("refs/tags/")
    return bool(
        GIT_REF_RE.fullmatch(tag)
        and tag != "HEAD"
        and not tag.startswith(NON_TAG_PREFIXES)
        and ".." not in ref
        and "//" not in ref
        and not ref.endswith("/")
    )


def validate_source(source):
    """Validates a lock entry's fields before writing or serving."""
    if not isinstance(source, dict) or source.get("type") not in ("file", "git", "chart"):
        sys.exit(f"Invalid lock source: {source!r}")
    kind = source["type"]
    if kind == "file":
        url = source.get("url", "")
        parsed = urlsplit(url)
        if (
            not isinstance(url, str)
            or has_control_or_space(url)
            or parsed.scheme != "https"
            or not parsed.hostname
            or parsed.username
            or parsed.password
            or parsed.fragment
            or not parsed.path
            or parsed.path.endswith(("/info/refs", "/git-upload-pack"))
        ):
            sys.exit(f"Invalid file source URL: {url!r}")
    elif kind == "git":
        url, ref = source.get("url", ""), source.get("ref", "")
        parsed = urlsplit(url)
        parts = [p for p in parsed.path.split("/") if p]
        if (
            not isinstance(url, str)
            or has_control_or_space(url)
            or parsed.scheme != "https"
            or parsed.netloc not in GIT_HOSTS
            or len(parts) != 2
            or any(p in (".", "..") for p in parts)
            or ".git" in parsed.path.lower()
            or "_git" in [p.lower() for p in parts]
            or parsed.query
            or parsed.fragment
            or url != f"https://{parsed.netloc}/{parts[0]}/{parts[1]}"
        ):
            sys.exit(f"Invalid git source URL: {url!r}")
        if not isinstance(ref, str) or not validate_git_ref(ref):
            sys.exit(f"Invalid git ref (pin a tag or 40-char commit SHA): {ref!r}")
    else:
        repo, name, version = source.get("repo", ""), source.get("name", ""), source.get("version", "")
        parsed = urlsplit(repo)
        if (
            not isinstance(repo, str)
            or has_control_or_space(repo)
            or parsed.scheme not in ("https", "oci")
            or not parsed.hostname
            or parsed.username
            or parsed.password
            or parsed.query
            or parsed.fragment
            or "?" in repo
            or "#" in repo
            or (parsed.scheme == "oci" and repo.endswith("/"))
            or any(p in (".", "..") for p in parsed.path.split("/") if p)
        ):
            sys.exit(f"Invalid chart repo: {repo!r}")
        if not isinstance(name, str) or not CHART_NAME_RE.fullmatch(name):
            sys.exit(f"Invalid chart name: {name!r}")
        if not isinstance(version, str) or not CHART_VERSION_RE.fullmatch(version):
            sys.exit(f"Invalid chart version (pin an exact SemVer version): {version!r}")


def prefetch(apps):
    """Realizes each locked app's sources into Nix GC roots in the Git directory."""
    locked = [app for app in apps if read_lock(app)]
    if not locked:
        return {}
    common = subprocess.run(
        ["git", "rev-parse", "--path-format=absolute", "--git-common-dir"], check=True, stdout=subprocess.PIPE, text=True
    ).stdout.strip()
    roots = os.path.join(common, "kubernetes-sources")
    os.makedirs(roots, exist_ok=True)
    subprocess.run(["find", roots, "-maxdepth", "1", "-type", "l", "-mtime", "+30", "-delete"], check=True)
    links = {}
    for app in locked:
        digest = hashlib.sha256()
        digest.update(app.encode() + b"\0")
        for path in (*FLAKE_FILES, lock_path(app)):
            with open(path, "rb") as file:
                data = file.read()
            digest.update(f"{len(data)}:".encode() + data + b"\0")
        links[app] = os.path.join(roots, f"{app_key(app).replace('/', '-')}-{digest.hexdigest()[:16]}")
    missing = [app for app in locked if not os.path.exists(links[app])]
    if missing:
        build = subprocess.run(
            ["nix", "build", "--no-link", "--print-out-paths", *map(installable, missing)],
            check=True,
            stdout=subprocess.PIPE,
            text=True,
        )
        built = dict(zip(missing, build.stdout.splitlines(), strict=True))
        for app in missing:
            subprocess.run(["nix", "build", "--out-link", links[app], built[app]], check=True)
    for item in links.values():
        os.utime(item, follow_symlinks=False)
    return {app: os.path.realpath(item) for app, item in links.items()}


class CertAuthority:
    """Ephemeral ECDSA P-256 CA that signs leaf certificates on demand."""

    def __init__(self, directory, cert_path=None):
        self.dir = directory
        self.ca_key = os.path.join(directory, "ca.key")
        self.ca_cert = cert_path or os.path.join(directory, "ca.pem")
        self._lock = threading.Lock()
        self._contexts = {}
        self._serial = 0
        subprocess.run(
            [
                "openssl",
                "req",
                "-x509",
                "-newkey",
                "ec",
                "-pkeyopt",
                "ec_paramgen_curve:prime256v1",
                "-nodes",
                "-keyout",
                self.ca_key,
                "-out",
                self.ca_cert,
                "-days",
                "1",
                "-subj",
                "/CN=kubernetes-sources-proxy",
                "-addext",
                "basicConstraints=critical,CA:TRUE",
                "-addext",
                "keyUsage=critical,keyCertSign,cRLSign",
            ],
            check=True,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        os.chmod(self.ca_key, 0o600)

    def context_for(self, host):
        if not HOST_RE.fullmatch(host):
            raise ValueError(f"Invalid TLS hostname: {host}")
        with self._lock:
            if host in self._contexts:
                return self._contexts[host]
            self._serial += 1
            prefix = os.path.join(self.dir, f"leaf-{self._serial}")
            key_path, csr_path, crt_path, ext_path = (
                f"{prefix}.key",
                f"{prefix}.csr",
                f"{prefix}.pem",
                f"{prefix}.ext",
            )
            with open(ext_path, "w") as file:
                file.write(
                    f"subjectAltName=DNS:{host}\n"
                    "basicConstraints=CA:FALSE\n"
                    "keyUsage=digitalSignature\n"
                    "extendedKeyUsage=serverAuth\n"
                )
            subprocess.run(
                [
                    "openssl",
                    "req",
                    "-newkey",
                    "ec",
                    "-pkeyopt",
                    "ec_paramgen_curve:prime256v1",
                    "-nodes",
                    "-keyout",
                    key_path,
                    "-out",
                    csr_path,
                    "-subj",
                    f"/CN={host}",
                ],
                check=True,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            subprocess.run(
                [
                    "openssl",
                    "x509",
                    "-req",
                    "-in",
                    csr_path,
                    "-CA",
                    self.ca_cert,
                    "-CAkey",
                    self.ca_key,
                    "-set_serial",
                    str(self._serial + 1),
                    "-out",
                    crt_path,
                    "-days",
                    "1",
                    "-extfile",
                    ext_path,
                ],
                check=True,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            ctx.load_cert_chain(crt_path, key_path)
            self._contexts[host] = ctx
            return ctx


def read_http_request(rfile):
    """Reads one HTTP/1.1 request from a buffered stream, or returns None on EOF."""
    line = rfile.readline(65536)
    if not line:
        return None
    parts = line.decode("latin-1").strip().split(" ", 2)
    if len(parts) != 3:
        raise ValueError(f"Malformed HTTP request line: {line!r}")
    method, target, version = parts
    headers = {}
    while True:
        hline = rfile.readline(65536)
        if hline in (b"", b"\r\n", b"\n"):
            break
        key, _, val = hline.decode("latin-1").partition(":")
        k, v = key.strip().lower(), val.strip()
        if k == "host" and k in headers:
            headers[k] = f"{headers[k]}, {v}"
        else:
            headers[k] = v
    body = b""
    if "chunked" in headers.get("transfer-encoding", "").lower():
        chunks = []
        while True:
            size_line = rfile.readline(65536).split(b";", 1)[0].strip()
            size = int(size_line, 16)
            if size == 0:
                while rfile.readline(65536) not in (b"", b"\r\n", b"\n"):
                    pass
                break
            chunks.append(rfile.read(size))
            rfile.read(2)
        body = b"".join(chunks)
    elif "content-length" in headers:
        length = int(headers["content-length"])
        body = rfile.read(length) if length > 0 else b""
    return method, target, version, headers, body


def write_http_response(wfile, status, reason, headers, body, is_head=False):
    out_headers = dict(headers)
    out_headers.setdefault("Content-Length", str(len(body)))
    lines = [f"HTTP/1.1 {status} {reason}"]
    for key, val in out_headers.items():
        lines.append(f"{key}: {val}")
    wfile.write(("\r\n".join(lines) + "\r\n\r\n").encode("latin-1"))
    if not is_head and body:
        wfile.write(body)
    wfile.flush()


def extract_chart_yaml_json(tgz_path):
    """Extracts Chart.yaml from a Helm chart archive and converts it to JSON."""
    with tarfile.open(tgz_path, "r:gz") as tf:
        for member in tf.getmembers():
            if not member.isreg():
                continue
            parts = [p for p in member.name.strip("/").split("/") if p and p != "."]
            if len(parts) == 2 and parts[1] == "Chart.yaml":
                raw = tf.extractfile(member).read()
                out = subprocess.run(
                    ["yq", "-o=json", "-I=0", "."], input=raw, check=True, stdout=subprocess.PIPE
                ).stdout
                return out.strip()
    sys.exit(f"{tgz_path}: Chart.yaml not found in chart archive")


def parse_git_wants(body, headers):
    """Extracts 40-hex commit/tag OIDs from a git-upload-pack request body."""
    raw = gzip.decompress(body) if headers.get("content-encoding", "").lower() == "gzip" else body
    return set(re.findall(rb"want ([0-9a-f]{40})\b", raw))


def run_git_http_backend(git_root, repo_name, method, suffix, query, headers, body):
    """Runs git's native git-http-backend CGI for Smart HTTP serving."""
    exec_path = subprocess.run(["git", "--exec-path"], check=True, stdout=subprocess.PIPE, text=True).stdout.strip()
    backend = os.path.join(exec_path, "git-http-backend")
    env = {
        "PATH": os.environ["PATH"],
        "GIT_PROJECT_ROOT": git_root,
        "GIT_HTTP_EXPORT_ALL": "1",
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_CONFIG_GLOBAL": "/dev/null",
        "REQUEST_METHOD": method,
        "PATH_INFO": f"/{repo_name}{suffix}",
        "QUERY_STRING": query,
        "REMOTE_ADDR": "127.0.0.1",
        "CONTENT_TYPE": headers.get("content-type", ""),
        "CONTENT_LENGTH": str(len(body)),
    }
    if "git-protocol" in headers:
        env["HTTP_GIT_PROTOCOL"] = headers["git-protocol"]
    if "content-encoding" in headers:
        env["HTTP_CONTENT_ENCODING"] = headers["content-encoding"]
    proc = subprocess.run([backend], input=body, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
    if proc.returncode != 0:
        return 500, "Internal Server Error", {}, proc.stderr
    crlf = proc.stdout.find(b"\r\n\r\n")
    lf = proc.stdout.find(b"\n\n")
    sep = b"\r\n\r\n" if crlf != -1 and (lf == -1 or crlf < lf) else b"\n\n"
    head_raw, _, resp_body = proc.stdout.partition(sep)
    status, reason = 200, "OK"
    resp_headers = {}
    for line in head_raw.decode("latin-1").splitlines():
        key, _, val = line.partition(":")
        key, val = key.strip(), val.strip()
        if key.lower() == "status":
            code_str, _, msg = val.partition(" ")
            status, reason = int(code_str), msg or "OK"
        elif key and key.lower() not in ("transfer-encoding", "connection"):
            resp_headers[key] = val
    return status, reason, resp_headers, resp_body


def semver_canaries(version):
    """Generates higher SemVer versions so upward-floating ranges hit a 403 canary."""
    match = CHART_VERSION_RE.fullmatch(version)
    if not match:
        return []
    major, minor, patch, pre, _ = match.groups()
    canaries = ["999999.0.0", f"{major}.999999.0", f"{major}.{minor}.999999"]
    if pre:
        canaries.append(f"{major}.{minor}.{patch}")
    return canaries


class OfflineBackend:
    """Fail-closed HTTPS backend serving only one app's hash-pinned Nix store outputs."""

    def __init__(self, entries, store_paths, work_dir):
        self.entries = entries
        self.used = set()
        self.violations = []
        self._lock = threading.Lock()
        self.allowed_hosts = set()
        self.files = {}
        self.index_pages = {}
        self.chart_tgzs = {}
        self.range_prefixes = {}
        self.oci_endpoints = {}
        self.git_repos = {}
        self.git_root = os.path.join(work_dir, "git")
        os.makedirs(self.git_root, exist_ok=True)

        http_repos = {}
        git_grouped = {}
        for idx, (source, store_path) in enumerate(zip(entries, store_paths, strict=True)):
            validate_source(source)
            kind = source["type"]
            if kind == "file":
                parsed = urlsplit(source["url"])
                self.allowed_hosts.add(parsed.hostname)
                self.files[source["url"]] = (idx, store_path)
            elif kind == "chart":
                repo = source["repo"]
                parsed = urlsplit(repo)
                self.allowed_hosts.add(parsed.hostname)
                if repo.startswith("https://"):
                    repo_base = repo.rstrip("/")
                    http_repos.setdefault(repo_base, []).append((idx, source["name"], source["version"], store_path))
                else:
                    self._add_oci_chart(idx, repo, source["name"], source["version"], store_path)
            else:
                parsed = urlsplit(source["url"])
                self.allowed_hosts.add(parsed.hostname)
                git_grouped.setdefault(source["url"], []).append((idx, source["ref"], store_path))

        for repo_base, charts in http_repos.items():
            self._add_http_repo(repo_base, charts)
        for repo_idx, (repo_url, items) in enumerate(sorted(git_grouped.items())):
            self._add_git_repo(repo_idx, repo_url, items)

    def _add_http_repo(self, repo_base, charts):
        index_entries = {}
        pinned_versions = {}
        for idx, name, version, store_path in charts:
            with open(store_path, "rb") as file:
                digest = hashlib.sha256(file.read()).hexdigest()
            tgz_url = f"{repo_base}/__pinned__/{idx}/{name}-{version}.tgz"
            self.chart_tgzs[tgz_url] = (idx, store_path)
            index_entries.setdefault(name, []).append(
                {"name": name, "version": version, "urls": [tgz_url], "digest": digest}
            )
            pinned_versions.setdefault(name, set()).add(version.lstrip("v"))
        for name, versions in pinned_versions.items():
            added = set()
            for ver in sorted(versions):
                for canary in semver_canaries(ver):
                    if canary not in versions and canary not in added:
                        added.add(canary)
                        index_entries[name].append(
                            {
                                "name": name,
                                "version": canary,
                                "urls": [f"{repo_base}/__unpinned_range__/{name}"],
                            }
                        )
        # JSON is valid YAML 1.2 and avoids all YAML string-escaping pitfalls.
        self.index_pages[f"{repo_base}/index.yaml"] = json.dumps(
            {"apiVersion": "v1", "entries": index_entries}
        ).encode()
        self.range_prefixes[f"{repo_base}/__unpinned_range__/"] = repo_base

    def _add_oci_chart(self, idx, repo, name, version, store_path):
        parsed = urlsplit(repo)
        host = parsed.hostname
        prefix = parsed.path.strip("/")
        chart_path = f"{prefix}/{name}" if prefix else name
        with open(store_path, "rb") as file:
            tgz_bytes = file.read()
        tgz_sha = hashlib.sha256(tgz_bytes).hexdigest()
        cfg_bytes = extract_chart_yaml_json(store_path)
        cfg_sha = hashlib.sha256(cfg_bytes).hexdigest()
        manifest_bytes = json.dumps(
            {
                "schemaVersion": 2,
                "mediaType": "application/vnd.oci.image.manifest.v1+json",
                "config": {
                    "mediaType": "application/vnd.cncf.helm.config.v1+json",
                    "digest": f"sha256:{cfg_sha}",
                    "size": len(cfg_bytes),
                },
                "layers": [
                    {
                        "mediaType": "application/vnd.cncf.helm.chart.content.v1.tar+gzip",
                        "digest": f"sha256:{tgz_sha}",
                        "size": len(tgz_bytes),
                    }
                ],
            }
        ).encode()
        manifest_sha = hashlib.sha256(manifest_bytes).hexdigest()
        manifest_headers = {
            "Content-Type": "application/vnd.oci.image.manifest.v1+json",
            "Docker-Content-Digest": f"sha256:{manifest_sha}",
        }
        self.oci_endpoints[(host, f"/v2/{chart_path}/manifests/{version}")] = (manifest_headers, manifest_bytes, None)
        self.oci_endpoints[(host, f"/v2/{chart_path}/manifests/sha256:{manifest_sha}")] = (
            manifest_headers,
            manifest_bytes,
            None,
        )
        self.oci_endpoints[(host, f"/v2/{chart_path}/blobs/sha256:{cfg_sha}")] = (
            {"Content-Type": "application/vnd.cncf.helm.config.v1+json"},
            cfg_bytes,
            None,
        )
        self.oci_endpoints[(host, f"/v2/{chart_path}/blobs/sha256:{tgz_sha}")] = (
            {"Content-Type": "application/vnd.cncf.helm.chart.content.v1.tar+gzip"},
            tgz_bytes,
            idx,
        )

    def _add_git_repo(self, repo_idx, repo_url, items):
        repo_name = f"repo-{repo_idx}.git"
        bare = os.path.join(self.git_root, repo_name)
        os.makedirs(os.path.join(bare, "objects/info"), exist_ok=True)
        os.makedirs(os.path.join(bare, "refs"), exist_ok=True)
        with open(os.path.join(bare, "HEAD"), "w") as file:
            file.write("ref: refs/heads/__unpinned__\n")
        with open(os.path.join(bare, "config"), "w") as file:
            file.write(
                "[core]\n\trepositoryformatversion = 0\n\tfilemode = true\n\tbare = true\n"
                "[uploadpack]\n\tallowAnySHA1InWant = true\n\thideRefs = refs/pinned\n[http]\n\tuploadpack = true\n"
            )
        alternates, shallows = [], set()
        for _, _, store_path in items:
            alternates.append(os.path.join(store_path, "objects"))
            shallow_file = os.path.join(store_path, "shallow")
            if os.path.isfile(shallow_file):
                with open(shallow_file) as file:
                    shallows.update(line.strip() for line in file if line.strip())
            refs_src = os.path.join(store_path, "refs")
            for dirpath, _, filenames in os.walk(refs_src):
                for fname in filenames:
                    src = os.path.join(dirpath, fname)
                    rel = os.path.relpath(src, refs_src)
                    dst = os.path.join(bare, "refs", rel)
                    os.makedirs(os.path.dirname(dst), exist_ok=True)
                    shutil.copyfile(src, dst)
        with open(os.path.join(bare, "objects/info/alternates"), "w") as file:
            file.write("\n".join(alternates) + "\n")
        if shallows:
            with open(os.path.join(bare, "shallow"), "w") as file:
                file.write("\n".join(sorted(shallows)) + "\n")
        oid_to_indices = {}
        pinned_refs = set()
        for idx, ref, _ in items:
            if COMMIT_SHA_RE.fullmatch(ref):
                pinned_refs.add(ref)
                ref_name = f"refs/pinned/{ref}"
            else:
                tag = ref.removeprefix("refs/tags/")
                pinned_refs.update((tag, f"refs/tags/{tag}"))
                ref_name = f"refs/tags/{tag}"
            for spec in (ref_name, f"{ref_name}^{{commit}}"):
                oid = subprocess.run(
                    ["git", "-C", bare, "rev-parse", spec], check=True, stdout=subprocess.PIPE, text=True
                ).stdout.strip()
                oid_to_indices.setdefault(oid.encode(), set()).add(idx)
        parsed = urlsplit(repo_url)
        self.git_repos[(parsed.hostname, parsed.path)] = {
            "repo_name": repo_name,
            "pinned_refs": pinned_refs,
            "oid_to_indices": oid_to_indices,
        }

    def record_violation(self, msg):
        with self._lock:
            if msg not in self.violations:
                self.violations.append(msg)

    def allow_connect(self, host, port):
        if port != 443 or host not in self.allowed_hosts:
            self.record_violation(f"Unpinned host: {host}:{port}")
            return False
        return True

    def handle_https(self, method, host, target, headers, body):
        parsed = urlsplit(target)
        path, query = parsed.path, parsed.query
        full_url = f"https://{host}{target}"
        if parsed.fragment:
            self.record_violation(f"Unpinned request: {method} {full_url}")
            return 403, "Forbidden", {"Content-Type": "text/plain"}, b"Request not in sources.lock.json\n"

        if method in ("GET", "HEAD") and full_url in self.files:
            idx, store_path = self.files[full_url]
            if method == "GET":
                with self._lock:
                    self.used.add(idx)
            with open(store_path, "rb") as file:
                data = file.read()
            return 200, "OK", {"Content-Type": "application/octet-stream"}, data

        if method in ("GET", "HEAD") and full_url in self.index_pages:
            return 200, "OK", {"Content-Type": "application/x-yaml"}, self.index_pages[full_url]

        if method in ("GET", "HEAD") and full_url in self.chart_tgzs:
            idx, store_path = self.chart_tgzs[full_url]
            if method == "GET":
                with self._lock:
                    self.used.add(idx)
            with open(store_path, "rb") as file:
                data = file.read()
            return 200, "OK", {"Content-Type": "application/gzip"}, data

        for prefix, repo_base in self.range_prefixes.items():
            if full_url.startswith(prefix):
                chart = full_url.removeprefix(prefix)
                self.record_violation(f"Unpinned SemVer range requested for Helm chart {chart} in {repo_base}")
                return 403, "Forbidden", {"Content-Type": "text/plain"}, b"SemVer ranges are not allowed\n"

        if method in ("GET", "HEAD") and not query and (host, path) in self.oci_endpoints:
            resp_headers, data, idx = self.oci_endpoints[(host, path)]
            if method == "GET" and idx is not None:
                with self._lock:
                    self.used.add(idx)
            return 200, "OK", resp_headers, data

        git_resp = self._handle_git(method, host, path, query, headers, body, full_url)
        if git_resp is not None:
            return git_resp

        self.record_violation(f"Unpinned request: {method} {full_url}")
        return 403, "Forbidden", {"Content-Type": "text/plain"}, b"Request not in sources.lock.json\n"

    def _handle_git(self, method, host, path, query, headers, body, full_url):
        if host not in GIT_HOSTS:
            return None
        for (repo_host, repo_path), info in self.git_repos.items():
            if host != repo_host:
                continue
            for base in (repo_path, f"{repo_path}.git"):
                if path == f"{base}/info/refs" and method == "GET" and query == "service=git-upload-pack":
                    return run_git_http_backend(
                        self.git_root, info["repo_name"], method, "/info/refs", query, headers, body
                    )
                if path == f"{base}/git-upload-pack" and method == "POST" and not query:
                    for oid in parse_git_wants(body, headers):
                        if oid in info["oid_to_indices"]:
                            with self._lock:
                                self.used.update(info["oid_to_indices"][oid])
                    return run_git_http_backend(
                        self.git_root, info["repo_name"], method, "/git-upload-pack", query, headers, body
                    )
                # Kustomize probes HTTP GET on the repo URL before falling back to git.
                if method == "GET" and (path == base or path.startswith(f"{base}/")):
                    subpath = path[len(base) :].strip("/")
                    if self._is_safe_git_probe(subpath, query, info["pinned_refs"]):
                        return 404, "Not Found", {"Content-Type": "text/plain"}, b"Not Found\n"
                    self.record_violation(f"Disallowed Git/HTTP probe: {full_url}")
                    return 403, "Forbidden", {"Content-Type": "text/plain"}, b"Disallowed probe\n"
        return None

    @staticmethod
    def _is_safe_git_probe(subpath, query, pinned_refs):
        if "%" in subpath or "//" in subpath:
            return False
        parts = subpath.split("/") if subpath else []
        if any(p in ("", ".", "..") for p in parts):
            return False
        if ".git" in subpath.lower() or "_git" in [p.lower() for p in parts]:
            return False
        if parts and parts[0].lower() in GITHUB_FILE_ROUTES:
            return False
        if subpath.lower().endswith((".atom", ".diff", ".json", ".patch", ".yaml", ".yml")):
            return False
        parsed_q = parse_qs(query, keep_blank_values=True)
        if set(parsed_q) != {"ref"} or len(parsed_q["ref"]) != 1:
            return False
        ref = parsed_q["ref"][0]
        return query == f"ref={ref}" and ref in pinned_refs


class RecordingBackend:
    """HTTPS proxy for `update`: serves cached pins or forwards upstream and records sources."""

    def __init__(self, cached_offline=None):
        self.cached = cached_offline
        self.recorded = {}
        self.errors = []
        self._lock = threading.Lock()
        self._ssl_ctx = ssl.create_default_context()
        self._chart_tgz_map = {}
        self._ignored_urls = set()
        self._git_refs = {}
        self._git_probes = {}

    def allow_connect(self, host, port):
        if port != 443 or not HOST_RE.fullmatch(host):
            with self._lock:
                self.errors.append(f"Disallowed host/port: {host}:{port}")
            return False
        return True

    def _record(self, source):
        validate_source(source)
        with self._lock:
            self.recorded[identity(source)] = source

    def _upstream_request(self, method, host, target, headers, body, follow_redirects=False):
        cur_host, cur_target = host, target
        req_headers = {
            k: v
            for k, v in headers.items()
            if k not in ("host", "proxy-connection", "connection", "transfer-encoding", "content-length", "accept-encoding")
        }
        req_headers["accept-encoding"] = "identity"
        for _ in range(10):
            conn = http.client.HTTPSConnection(cur_host, 443, context=self._ssl_ctx, timeout=60)
            try:
                conn.request(method, cur_target, body=body if body else None, headers=req_headers)
                resp = conn.getresponse()
                data = resp.read()
                resp_headers = {
                    k: v
                    for k, v in resp.getheaders()
                    if k.lower() not in ("transfer-encoding", "connection", "content-length")
                }
                if follow_redirects and resp.status in (301, 302, 303, 307, 308) and resp.getheader("Location"):
                    loc = urljoin(f"https://{cur_host}{cur_target}", resp.getheader("Location"))
                    parsed = urlsplit(loc)
                    if parsed.scheme != "https" or not parsed.hostname:
                        return 403, "Forbidden", {}, b"Non-HTTPS redirect refused\n"
                    cur_host = parsed.hostname
                    cur_target = parsed.path + (f"?{parsed.query}" if parsed.query else "")
                    req_headers.pop("authorization", None)
                    continue
                encoding = next((v for k, v in resp_headers.items() if k.lower() == "content-encoding"), "").lower().strip()
                if data and encoding in ("gzip", "x-gzip"):
                    data = gzip.decompress(data)
                    resp_headers = {k: v for k, v in resp_headers.items() if k.lower() != "content-encoding"}
                elif data and encoding == "deflate":
                    try:
                        data = zlib.decompress(data)
                    except zlib.error:
                        data = zlib.decompress(data, -zlib.MAX_WBITS)
                    resp_headers = {k: v for k, v in resp_headers.items() if k.lower() != "content-encoding"}
                return resp.status, resp.reason, resp_headers, data
            finally:
                conn.close()
        return 502, "Bad Gateway", {}, b"Too many redirects\n"

    def handle_https(self, method, host, target, headers, body):
        parsed = urlsplit(target)
        path, query = parsed.path, parsed.query
        full_url = f"https://{host}{target}"
        if parsed.fragment:
            with self._lock:
                self.errors.append(f"Disallowed fragment in request: {method} {full_url}")
            return 403, "Forbidden", {"Content-Type": "text/plain"}, b"URL fragments are not allowed\n"

        # 1. Serve unchanged files from existing Nix store cache.
        if self.cached and method == "GET" and full_url in self.cached.files:
            idx, _ = self.cached.files[full_url]
            self._record({k: v for k, v in self.cached.entries[idx].items() if k != "hash"})
            return self.cached.handle_https(method, host, target, headers, body)

        # 2. Serve unchanged OCI chart manifests/blobs from existing Nix store cache.
        if self.cached and method in ("GET", "HEAD") and not query and (host, path) in self.cached.oci_endpoints:
            m = OCI_MANIFEST_RE.fullmatch(path)
            if m and not m.group(2).startswith("sha256:"):
                repo_path, tag = m.group(1), m.group(2)
                prefix, _, name = repo_path.rpartition("/")
                repo = f"oci://{host}/{prefix}" if prefix else f"oci://{host}"
                self._record({"type": "chart", "repo": repo, "name": name, "version": tag})
            return self.cached.handle_https(method, host, target, headers, body)

        # 3. Handle Git Smart HTTP (info/refs and git-upload-pack).
        if path.endswith("/info/refs") and method == "GET" and query == "service=git-upload-pack":
            repo_path = path.removesuffix("/info/refs").removesuffix(".git")
            repo_url = f"https://{host}{repo_path}"
            # Force Git protocol v1 upstream so info/refs advertises all tag/branch OIDs.
            fwd_headers = {k: v for k, v in headers.items() if k != "git-protocol"}
            status, reason, resp_headers, data = self._upstream_request(method, host, target, fwd_headers, body)
            if status == 200:
                self._parse_git_refs(repo_url, data)
            return status, reason, resp_headers, data

        if path.endswith("/git-upload-pack") and method == "POST" and not query:
            repo_path = path.removesuffix("/git-upload-pack").removesuffix(".git")
            repo_url = f"https://{host}{repo_path}"
            fwd_headers = {k: v for k, v in headers.items() if k != "git-protocol"}
            self._record_git_wants(repo_url, parse_git_wants(body, headers))
            return self._upstream_request(method, host, target, fwd_headers, body)

        # 4. Handle HTTP Helm repo index.yaml.
        if method == "GET" and path.endswith("/index.yaml") and not query:
            status, reason, resp_headers, data = self._upstream_request(
                method, host, target, headers, body, follow_redirects=True
            )
            if status == 200:
                repo_base = f"https://{host}{path.removesuffix('/index.yaml')}".rstrip("/")
                self._index_helm_repo(repo_base, data)
            return status, reason, resp_headers, data

        # 5. Handle HTTP Helm chart .tgz download matched from an earlier index.yaml.
        if method == "GET":
            with self._lock:
                chart_info = self._chart_tgz_map.get(full_url)
            if chart_info:
                repo_base, name, version = chart_info
                source = {"type": "chart", "repo": repo_base, "name": name, "version": version}
                self._record(source)
                if self.cached:
                    cached_idx = next(
                        (
                            i
                            for i, e in enumerate(self.cached.entries)
                            if identity(e) == identity(source)
                        ),
                        None,
                    )
                    if cached_idx is not None:
                        for tgz_url, (idx, _) in self.cached.chart_tgzs.items():
                            if idx == cached_idx:
                                return self.cached.handle_https("GET", urlsplit(tgz_url).hostname, urlsplit(tgz_url).path, headers, b"")
                return self._upstream_request(method, host, target, headers, body, follow_redirects=True)

        # 6. Handle OCI registry requests (token auth, manifests, blobs, CDN redirects).
        with self._lock:
            is_ignored = full_url in self._ignored_urls or any(
                full_url.startswith(prefix) for prefix in self._ignored_urls if prefix.endswith("?")
            )
        if path.startswith("/v2/") or is_ignored:
            status, reason, resp_headers, data = self._upstream_request(
                method, host, target, headers, body, follow_redirects=False
            )
            if status == 401:
                www_auth = next((v for k, v in resp_headers.items() if k.lower() == "www-authenticate"), "")
                if m := OCI_REALM_RE.search(www_auth):
                    with self._lock:
                        self._ignored_urls.add(m.group(1) + "?")
                        self._ignored_urls.add(m.group(1))
            elif status in (301, 302, 303, 307, 308):
                loc = next((v for k, v in resp_headers.items() if k.lower() == "location"), "")
                if loc:
                    with self._lock:
                        self._ignored_urls.add(urljoin(full_url, loc))
            elif status == 200 and path.startswith("/v2/"):
                if m := OCI_MANIFEST_RE.fullmatch(path):
                    self._record_oci_manifest(host, m.group(1), m.group(2), data)
            return status, reason, resp_headers, data

        # 7. Plain HTTPS file download (or Kustomize's pre-Git HTTP probe which returns 404).
        if method == "GET":
            if host in GIT_HOSTS:
                parsed_q = parse_qs(query, keep_blank_values=True)
                parts = [p for p in path.split("/") if p]
                if len(parts) >= 2 and "ref" in parsed_q and len(parsed_q["ref"]) == 1:
                    repo_url = f"https://{host}/{parts[0]}/{parts[1].removesuffix('.git')}"
                    with self._lock:
                        self._git_probes.setdefault(repo_url, set()).add(parsed_q["ref"][0])
            status, reason, resp_headers, data = self._upstream_request(
                method, host, target, headers, body, follow_redirects=True
            )
            ctype = next((v for k, v in resp_headers.items() if k.lower() == "content-type"), "").lower()
            if status == 200 and not ctype.startswith("text/html"):
                self._record({"type": "file", "url": full_url})
            return status, reason, resp_headers, data

        return 403, "Forbidden", {}, b"Unsupported request in recording mode\n"

    def _index_helm_repo(self, repo_base, data):
        out = subprocess.run(["yq", "-o=json", "-I=0", "."], input=data, check=True, stdout=subprocess.PIPE).stdout
        doc = json.loads(out)
        entries = doc.get("entries") or {}
        with self._lock:
            for name, versions in entries.items():
                for item in versions or []:
                    ver = str(item.get("version", ""))
                    for raw_url in item.get("urls") or []:
                        resolved = urljoin(f"{repo_base}/", raw_url)
                        self._chart_tgz_map[resolved] = (repo_base, name, ver)

    def _record_oci_manifest(self, host, repo_path, tag, data):
        try:
            doc = json.loads(data)
        except (json.JSONDecodeError, UnicodeDecodeError):
            return
        layers = doc.get("layers") or []
        if not any(layer.get("mediaType") == "application/vnd.cncf.helm.chart.content.v1.tar+gzip" for layer in layers):
            return
        prefix, _, name = repo_path.rpartition("/")
        repo = f"oci://{host}/{prefix}" if prefix else f"oci://{host}"
        if not tag.startswith("sha256:"):
            self._record({"type": "chart", "repo": repo, "name": name, "version": tag})
        with self._lock:
            cfg = doc.get("config", {}).get("digest")
            if cfg:
                self._ignored_urls.add(f"https://{host}/v2/{repo_path}/blobs/{cfg}")
            for layer in layers:
                if dig := layer.get("digest"):
                    self._ignored_urls.add(f"https://{host}/v2/{repo_path}/blobs/{dig}")

    def _parse_git_refs(self, repo_url, data):
        tags, heads = {}, {}
        for oid, ref in re.findall(rb"([0-9a-f]{40}) ([^\x00\r\n]+)", data):
            ref_str = ref.decode("utf-8", errors="ignore")
            oid_str = oid.decode()
            if ref_str.startswith("refs/tags/"):
                tag = ref_str.removeprefix("refs/tags/").removesuffix("^{}")
                tags.setdefault(oid_str, set()).add(tag)
            elif ref_str.startswith("refs/heads/"):
                heads.setdefault(oid_str, set()).add(ref_str.removeprefix("refs/heads/"))
        with self._lock:
            self._git_refs[repo_url] = (tags, heads)

    def _record_git_wants(self, repo_url, wants):
        with self._lock:
            tags, heads = self._git_refs.get(repo_url, ({}, {}))
            probes = set(self._git_probes.get(repo_url, set()))
        for oid_bytes in wants:
            oid = oid_bytes.decode()
            # Prefer an explicit 40-char commit SHA probe, otherwise an advertised tag.
            if oid in probes:
                self._record({"type": "git", "url": repo_url, "ref": oid})
                continue
            matching_tags = tags.get(oid, set())
            probed_tags = {p.removeprefix("refs/tags/") for p in probes}
            chosen = matching_tags & probed_tags
            if chosen:
                self._record({"type": "git", "url": repo_url, "ref": sorted(chosen)[0]})
            elif len(matching_tags) == 1:
                self._record({"type": "git", "url": repo_url, "ref": next(iter(matching_tags))})
            elif oid in heads:
                with self._lock:
                    self.errors.append(
                        f"{repo_url}: ref resolves to branch {sorted(heads[oid])[0]!r}; pin a tag or 40-char commit SHA."
                    )
            else:
                self._record({"type": "git", "url": repo_url, "ref": oid})


class _ProxyTCPServer(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True


class ProxyServer:
    """Local HTTP CONNECT proxy terminating TLS with an ephemeral CA."""

    def __init__(self, backend, ca_dir, ca_key_dir=None):
        self.backend = backend
        self.ca = CertAuthority(ca_key_dir or ca_dir, cert_path=os.path.join(ca_dir, "ca.pem"))
        outer = self

        class Handler(socketserver.StreamRequestHandler):
            def handle(self):
                try:
                    req = read_http_request(self.rfile)
                except Exception:
                    return
                if req is None:
                    return
                method, target, _, _, _ = req
                if method != "CONNECT":
                    if hasattr(outer.backend, "record_violation"):
                        outer.backend.record_violation(f"Disallowed non-HTTPS request: {method} {target}")
                    write_http_response(
                        self.wfile, 403, "Forbidden", {"Connection": "close"}, b"HTTPS CONNECT required\n"
                    )
                    return
                host, sep, port_str = target.rpartition(":")
                if not sep or not host or not (
                    port_str.isascii() and port_str.isdigit() and (len(port_str) == 1 or not port_str.startswith("0"))
                ):
                    if hasattr(outer.backend, "record_violation"):
                        outer.backend.record_violation(f"Malformed CONNECT target: {target}")
                    write_http_response(
                        self.wfile, 400, "Bad Request", {"Connection": "close"}, b"Malformed CONNECT target\n"
                    )
                    return
                port = int(port_str)
                if not outer.backend.allow_connect(host, port):
                    write_http_response(self.wfile, 403, "Forbidden", {"Connection": "close"}, b"Host not pinned\n")
                    return
                self.wfile.write(b"HTTP/1.1 200 Connection Established\r\n\r\n")
                self.wfile.flush()
                try:
                    ctx = outer.ca.context_for(host)
                    tls_sock = ctx.wrap_socket(self.connection, server_side=True)
                except Exception:
                    return
                try:
                    tls_r = tls_sock.makefile("rb")
                    tls_w = tls_sock.makefile("wb")
                    while True:
                        inner = read_http_request(tls_r)
                        if inner is None:
                            break
                        imethod, itarget, _, iheaders, ibody = inner
                        hdr_host = iheaders.get("host", "").lower().removesuffix(":443")
                        if hdr_host != host.lower():
                            if hasattr(outer.backend, "record_violation"):
                                outer.backend.record_violation(f"Host header mismatch: {iheaders.get('host', '')!r} != {host!r}")
                            write_http_response(
                                tls_w, 400, "Bad Request", {"Connection": "close"}, b"Host header mismatch\n"
                            )
                            break
                        status, reason, rheaders, rbody = outer.backend.handle_https(
                            imethod, host, itarget, iheaders, ibody
                        )
                        close = iheaders.get("connection", "").lower() == "close"
                        if close:
                            rheaders = dict(rheaders) | {"Connection": "close"}
                        write_http_response(tls_w, status, reason, rheaders, rbody, is_head=(imethod == "HEAD"))
                        if close:
                            break
                except (BrokenPipeError, ConnectionResetError, ssl.SSLError, ValueError):
                    pass
                finally:
                    tls_sock.close()

        self._server = _ProxyTCPServer(("127.0.0.1", 0), Handler)
        self.port = self._server.server_address[1]
        self._thread = threading.Thread(target=self._server.serve_forever, daemon=True)

    def __enter__(self):
        self._thread.start()
        return self

    def __exit__(self, *args):
        self._server.shutdown()
        self._server.server_close()

    def env(self, home_dir, tmp_dir):
        proxy_url = f"http://127.0.0.1:{self.port}"
        return {
            "HTTPS_PROXY": proxy_url,
            "HTTP_PROXY": proxy_url,
            "NO_PROXY": "",
            "https_proxy": proxy_url,
            "http_proxy": proxy_url,
            "no_proxy": "",
            "SSL_CERT_FILE": self.ca.ca_cert,
            "GIT_SSL_CAINFO": self.ca.ca_cert,
            "GIT_ALLOW_PROTOCOL": "https",
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_CONFIG_GLOBAL": "/dev/null",
            "HELM_NO_PLUGINS": "1",
            "HOME": home_dir,
            "TMPDIR": tmp_dir,
        }


def bring_up_loopback():
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        fcntl.ioctl(sock.fileno(), SIOCSIFFLAGS, struct.pack("16sH", b"lo", IFF_UP | IFF_RUNNING))
    finally:
        sock.close()


def isolate_mounts(hidden):
    """Hides checkouts and shared temp dirs, makes / read-only, and mounts a private /tmp."""
    subprocess.run(["mount", "--make-rprivate", "/"], check=True)
    for path in hidden:
        if not os.path.islink(path) and os.path.isdir(path):
            subprocess.run(["mount", "-t", "tmpfs", "tmpfs", path], check=True)
    subprocess.run(["mount", "-o", "remount,bind,ro=recursive", "/"], check=True)
    subprocess.run(["mount", "-t", "tmpfs", "tmpfs", "/tmp"], check=True)


def can_unshare(flags):
    if not shutil.which("unshare"):
        return False
    return subprocess.run(["unshare", flags, "true"], capture_output=True).returncode == 0


def clean_env(environ):
    return {k: v for k, v in environ.items() if not k.startswith(STRIP_ENV_PREFIXES) and k not in STRIP_ENV_EXACT}


def write_helm_wrapper(path, python_bin, helm_bin, app_dir, app, allowed):
    with open(path, "w") as file:
        file.write(
            HELM_WRAPPER.format(
                python=python_bin,
                helm=helm_bin,
                app_dir=app_dir,
                app=app,
                allowed=allowed,
            )
        )
    os.chmod(path, 0o755)


def render_worker(args):
    """Executes inside the isolated namespace to run kustomize offline."""
    with os.fdopen(args.cfg_fd, "r") as file:
        cfg = json.load(file)
    app = cfg["app"]
    entries = cfg["entries"]
    store_paths = cfg["store_paths"]
    allow_unused = cfg["allow_unused"]
    root_fd = args.root_fd
    python_bin = os.path.realpath(sys.executable)
    os.chdir("/")

    bring_up_loopback()
    work_tmp = None
    ca_key_dir = None
    try:
        isolate_mounts(cfg["hidden"])
        # Random directory names keep absolute and ../ paths into the render copy unpredictable.
        work = work_tmp = tempfile.mkdtemp(prefix="k8s-render-", dir="/tmp")
        ca_key_dir = tempfile.mkdtemp(prefix="k8s-ca-", dir="/tmp")
        os.chmod(ca_key_dir, 0o700)
        tree = os.path.join(work, f"tree-{os.urandom(8).hex()}")
        copy_tree(f"/proc/self/fd/{root_fd}", tree, cfg["files"])
        os.close(root_fd)
        root_fd = None

        # Stage any synthetic store paths opened before mounts were replaced.
        for idx_str, fd in cfg.get("store_fds", {}).items():
            idx = int(idx_str)
            dst = os.path.join(work, "store", idx_str)
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            src_fd = f"/proc/self/fd/{fd}"
            if os.path.isdir(src_fd):
                shutil.copytree(src_fd, dst, symlinks=True)
            else:
                with os.fdopen(fd, "rb") as src, open(dst, "wb") as out:
                    shutil.copyfileobj(src, out)
                fd = None
            if fd is not None:
                os.close(fd)
            store_paths[idx] = dst

        proxy_dir = os.path.join(work, "proxy")
        home_dir = os.path.join(work, "home")
        sub_tmp = os.path.join(work, f"tmp-{os.urandom(8).hex()}")
        for directory in (proxy_dir, home_dir, sub_tmp):
            os.makedirs(directory, exist_ok=True)

        backend = OfflineBackend(entries, store_paths, proxy_dir)
        helm_bin = shutil.which("helm")
        if not helm_bin:
            sys.exit("helm not found on PATH")
        allowed_versions = set()
        for entry in entries:
            if entry["type"] == "chart":
                ver = entry["version"]
                allowed_versions.add(ver)
                if entry["repo"].startswith("https://"):
                    allowed_versions.add(ver.removeprefix("v"))
        helm_wrapper = os.path.join(proxy_dir, "helm")
        write_helm_wrapper(
            helm_wrapper,
            python_bin,
            helm_bin,
            os.path.realpath(os.path.join(tree, app)),
            app,
            sorted(allowed_versions),
        )
        with ProxyServer(backend, proxy_dir, ca_key_dir=ca_key_dir) as proxy:
            env = clean_env(os.environ) | proxy.env(home_dir, sub_tmp)
            build = subprocess.run(
                [
                    "kustomize",
                    "build",
                    "--enable-helm",
                    "--helm-command",
                    helm_wrapper,
                    "--load-restrictor",
                    "LoadRestrictionsNone",
                    os.path.join(tree, app),
                ],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                env=env,
                cwd=tree,
            )

        if backend.violations:
            for msg in backend.violations:
                print(f"{app}: {msg}", file=sys.stderr)
            print(f"Run `{UPDATE} {app}` and commit the result.", file=sys.stderr)
            return 1
        if build.returncode != 0:
            sys.stderr.buffer.write(build.stderr)
            print(f"If a remote source changed, run `{UPDATE} {app}` and commit the result.", file=sys.stderr)
            return build.returncode
        if not allow_unused:
            unused = [entries[i] for i in range(len(entries)) if i not in backend.used]
            if unused:
                print(f"{app}/{LOCK} has unused entries: {len(unused)}", file=sys.stderr)
                print(f"Run `{UPDATE} {app}` and commit the result.", file=sys.stderr)
                return 1
        sys.stdout.buffer.write(build.stdout)
        sys.stdout.buffer.flush()
        return 0
    finally:
        if root_fd is not None:
            os.close(root_fd)
        if work_tmp:
            shutil.rmtree(work_tmp, ignore_errors=True)
        if ca_key_dir:
            shutil.rmtree(ca_key_dir, ignore_errors=True)


def render(root, app, allow_unused=False, lock_root=None, store_dir=None):
    """Renders APP from ROOT offline using its pinned Nix store outputs."""
    app = validate_apps([app], root)[0]
    effective_lock_root = root if lock_root is None else lock_root
    entries = read_lock(app, effective_lock_root)
    if entries:
        if store_dir is None:
            fetched = prefetch([app])
            store_dir = fetched[app]
        store_paths = [os.path.realpath(os.path.join(store_dir, str(i))) for i in range(len(entries))]
    else:
        store_paths = []

    raw_hidden = [
        os.environ.get("HOME"),
        os.environ.get("XDG_RUNTIME_DIR"),
        f"/run/user/{os.getuid()}",
        "/dev/shm",
        "/var/tmp",
        root,
        ".",
    ]
    resolved_hidden = sorted({os.path.realpath(c) for c in raw_hidden if c}, key=lambda p: (len(p), p))
    hidden = []
    for path in resolved_hidden:
        if path in ("/", "/tmp") or path.startswith("/tmp/"):
            continue
        if any(path == h or path.startswith(f"{h}/") for h in hidden):
            continue
        hidden.append(path)

    store_fds = {}
    opened_fds = []
    for i, sp in enumerate(store_paths):
        if sp.startswith("/tmp/") or any(sp == h or sp.startswith(f"{h}/") for h in hidden):
            flags = os.O_RDONLY | (os.O_DIRECTORY if os.path.isdir(sp) else 0)
            fd = os.open(sp, flags)
            os.set_inheritable(fd, True)
            store_fds[str(i)] = fd
            opened_fds.append(fd)

    cfg = {
        "app": app,
        "entries": entries,
        "store_paths": store_paths,
        "store_fds": store_fds,
        "allow_unused": allow_unused,
        "files": repo_files(root),
        "hidden": hidden,
    }
    if not can_unshare("-rmn"):
        sys.exit(
            "unshare -rmn failed; offline rendering requires unprivileged user namespaces"
            " (on Ubuntu 24.04+, set sysctl kernel.apparmor_restrict_unprivileged_userns=0)."
        )
    root_fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY)
    # A pipe would block when the tracked file list exceeds the pipe buffer.
    cfg_fd = os.memfd_create("cfg", 0)
    os.set_inheritable(root_fd, True)
    try:
        data = json.dumps(cfg).encode()
        view = memoryview(data)
        while view:
            view = view[os.write(cfg_fd, view) :]
        os.lseek(cfg_fd, 0, os.SEEK_SET)

        worker_cmd = [
            "unshare",
            "-rmn",
            os.path.realpath(sys.executable),
            os.path.abspath(__file__),
            "_render-worker",
            "--root-fd",
            str(root_fd),
            "--cfg-fd",
            str(cfg_fd),
        ]
        # Resolve PATH symlinks before the worker hides the checkout and /tmp.
        path = os.pathsep.join(os.path.realpath(p) for p in os.environ.get("PATH", "").split(os.pathsep) if p)
        return subprocess.run(
            worker_cmd, pass_fds=(root_fd, cfg_fd, *opened_fds), env=os.environ | {"PATH": path}
        ).returncode
    finally:
        os.close(root_fd)
        os.close(cfg_fd)
        for fd in opened_fds:
            os.close(fd)


def discover_sources_for_app(app, cached_offline=None):
    """Runs unmodified kustomize through a recording proxy to discover an app's remote sources."""
    with tempfile.TemporaryDirectory(prefix="k8s-update-") as tmp:
        tree = os.path.join(tmp, f"tree-{os.urandom(8).hex()}")
        copy_tree(".", tree, repo_files("."))
        proxy_dir = os.path.join(tmp, "proxy")
        home_dir = os.path.join(tmp, "home")
        sub_tmp = os.path.join(tmp, f"tmp-{os.urandom(8).hex()}")
        for directory in (proxy_dir, home_dir, sub_tmp):
            os.makedirs(directory, exist_ok=True)
        helm_bin = shutil.which("helm")
        if not helm_bin:
            sys.exit("helm not found on PATH")
        helm_wrapper = os.path.join(proxy_dir, "helm")
        write_helm_wrapper(
            helm_wrapper,
            os.path.realpath(sys.executable),
            helm_bin,
            os.path.realpath(os.path.join(tree, app)),
            app,
            None,
        )
        backend = RecordingBackend(cached_offline=cached_offline)
        with ProxyServer(backend, proxy_dir) as proxy:
            env = clean_env(os.environ) | proxy.env(home_dir, sub_tmp)
            build = subprocess.run(
                [
                    "kustomize",
                    "build",
                    "--enable-helm",
                    "--helm-command",
                    helm_wrapper,
                    "--load-restrictor",
                    "LoadRestrictionsNone",
                    os.path.join(tree, app),
                ],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.PIPE,
                text=True,
                env=env,
                cwd=tree,
            )
        if backend.errors:
            sys.exit("\n".join(backend.errors))
        if build.returncode != 0:
            sys.exit(f"{app}: kustomize build failed during update:\n{build.stderr}")
        return backend.recorded


def update(apps, refresh):
    before = {app: read_lock(app) for app in apps}
    cached_stores = {}
    if not refresh:
        # Prefetch valid existing locks so unchanged files and OCI charts stay local.
        valid_locked = [app for app in apps if before[app] and all(s.get("hash") for s in before[app])]
        if valid_locked:
            try:
                cached_stores = prefetch(valid_locked)
            except subprocess.CalledProcessError:
                cached_stores = {}

    locks = {}
    with tempfile.TemporaryDirectory(prefix="k8s-cache-") as cache_tmp:
        for app in apps:
            cached_offline = None
            if app in cached_stores:
                store_paths = [
                    os.path.realpath(os.path.join(cached_stores[app], str(i))) for i in range(len(before[app]))
                ]
                cached_offline = OfflineBackend(before[app], store_paths, os.path.join(cache_tmp, app_key(app)))
            discovered = discover_sources_for_app(app, cached_offline=cached_offline)
            hashes = {} if refresh else {identity(s): s["hash"] for s in before[app]}
            locks[app] = [s | {"hash": hashes.get(key, "")} for key, s in sorted(discovered.items())]

    try:
        for app in apps:
            write_lock(app, locks[app])
        pending = [app for app in apps if any(not s["hash"] for s in locks[app])]
        if pending:
            build = subprocess.run(
                ["nix", "build", "--no-link", "--keep-going", *map(installable, pending)],
                stderr=subprocess.PIPE,
                text=True,
            )
            got = dict(HASH_MISMATCH_RE.findall(build.stderr))
            for app in pending:
                for source in locks[app]:
                    source["hash"] = source["hash"] or got.get(
                        hashlib.sha256(identity(source).encode()).hexdigest()[:16], ""
                    )
            missing = {identity(s) for app in pending for s in locks[app] if not s["hash"]}
            if missing:
                sys.exit("\n".join([build.stderr, "Couldn't fetch:", *sorted(missing)]))
        for app in apps:
            write_lock(app, locks[app])
        # Verify updated locks pass strict offline rendering (catches SemVer ranges, etc.).
        prefetch([app for app in apps if locks[app]])
        for app in apps:
            with open(os.devnull, "wb") as devnull:
                proc = subprocess.run(
                    [sys.executable, os.path.abspath(__file__), "render", ".", app],
                    stdout=devnull,
                )
            if proc.returncode != 0:
                sys.exit(f"{app}: offline verification failed after update (check for SemVer ranges or disallowed URLs).")
    except BaseException:
        for app in apps:
            write_lock(app, before[app])
        raise

    for app in apps:
        if locks[app] != before[app]:
            print(f"Updated {app}/{LOCK}")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)

    cmd_update = commands.add_parser("update")
    cmd_update.add_argument("--refresh", action="store_true")
    cmd_update.add_argument("apps", nargs="*")

    cmd_prefetch = commands.add_parser("prefetch")
    cmd_prefetch.add_argument("apps", nargs="*")

    cmd_render = commands.add_parser("render")
    cmd_render.add_argument("--allow-unused", action="store_true")
    cmd_render.add_argument("--lock-root", default=None)
    cmd_render.add_argument("root")
    cmd_render.add_argument("app")

    cmd_worker = commands.add_parser("_render-worker")
    cmd_worker.add_argument("--root-fd", type=int, required=True)
    cmd_worker.add_argument("--cfg-fd", type=int, required=True)

    args = parser.parse_args()
    if args.command == "update":
        apps = validate_apps(args.apps or discover_apps("."), ".")
        update(apps, args.refresh)
    elif args.command == "prefetch":
        apps = validate_apps(args.apps or discover_apps("."), ".")
        prefetch(apps)
    elif args.command == "render":
        sys.exit(render(args.root, args.app, allow_unused=args.allow_unused, lock_root=args.lock_root))
    elif args.command == "_render-worker":
        sys.exit(render_worker(args))


if __name__ == "__main__":
    try:
        main()
    except subprocess.CalledProcessError as error:
        sys.exit(f"{' '.join(map(str, error.cmd[:2]))} failed.")
