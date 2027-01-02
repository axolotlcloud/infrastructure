# Tools for the repository's prek hooks (prek.toml). Hooks run them through
# .github/scripts/check-tools.sh, which builds `check-tools` once and reuses
# it, and CI runs prek inside the default devShell, so both use these versions.
{
  perSystem =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      # Upstream release binaries, so builds match Argo CD v3.6.7
      # (hack/tool-versions.sh) rather than whatever nixpkgs ships.
      release =
        {
          pname,
          version,
          url,
          sha256,
          path ? pname,
        }:
        pkgs.stdenvNoCC.mkDerivation {
          inherit pname version;
          src = pkgs.fetchurl { inherit url sha256; };
          sourceRoot = ".";
          installPhase = "install -Dm755 ${path} $out/bin/${pname}";
        };

      kustomize = release rec {
        pname = "kustomize";
        version = "5.8.3";
        url = "https://github.com/kubernetes-sigs/kustomize/releases/download/kustomize%2Fv${version}/kustomize_v${version}_linux_amd64.tar.gz";
        sha256 = "cb9e31198d3f63b44848bd0afc4c8efc56e6cfef9c93a4a39a211940e6decd61";
      };

      helm = release rec {
        pname = "helm";
        version = "4.3.3";
        url = "https://get.helm.sh/helm-v${version}-linux-amd64.tar.gz";
        sha256 = "6cdf79e68da335e67f615c89c9ff090ff4733dbfef5ee8fd5f93ffbdd7460656";
        path = "linux-amd64/helm";
      };

      kubeconform = release rec {
        pname = "kubeconform";
        version = "0.8.0";
        url = "https://github.com/yannh/kubeconform/releases/download/v${version}/kubeconform-linux-amd64.tar.gz";
        sha256 = "9bc2bffbf71f261128533edaf912153948b7ff238f9a531ae6d34466ec287883";
      };

      # A Kubernetes bump updates kubernetesVersion, kubernetesSchemas.rev, and
      # kubernetesSchemas.hash together.
      kubernetesVersion = "1.34.13";

      # To refresh: bump rev (`git ls-remote https://github.com/yannh/kubernetes-json-schema HEAD`),
      # clear hash, and run `nix build --no-link ./nixos#kubeconform-schemas`.
      kubernetesSchemas = pkgs.fetchFromGitHub {
        owner = "yannh";
        repo = "kubernetes-json-schema";
        rev = "d1c4696e4196b30341bd6831f1eaead0585ce936"; # 2026-12-17
        sparseCheckout = [ "/v${kubernetesVersion}-standalone-strict" ];
        hash = "sha256-+GOE67HSoSsfzlThB2fB/lZAkJmbTl3YnrrrZw5I7Zg=";
      };

      # To refresh or add a group: bump rev (`git ls-remote https://github.com/datreeio/CRDs-catalog HEAD`)
      # or update sparseCheckout, clear hash, and run `nix build --no-link ./nixos#kubeconform-schemas`.
      crdsCatalog = pkgs.fetchFromGitHub {
        owner = "datreeio";
        repo = "CRDs-catalog";
        rev = "04af58d740718c4dc719441bf39fb284c784f4a8"; # 2026-11-22
        sparseCheckout = [
          "/argocd-image-updater.argoproj.io"
          "/argoproj.io"
          "/barmancloud.cnpg.io"
          "/bitnami.com"
          "/cdi.kubevirt.io"
          "/ceph.rook.io"
          "/cert-manager.io"
          "/cilium.io"
          "/extensions.istio.io"
          "/external-secrets.io"
          "/gateway.networking.k8s.io"
          "/grafana.integreatly.org"
          "/groupsnapshot.storage.k8s.io"
          "/kubevirt.io"
          "/kyverno.io"
          "/monitoring.coreos.com"
          "/objectbucket.io"
          "/pkg.crossplane.io"
          "/policies.kyverno.io"
          "/postgresql.cnpg.io"
          "/redis.redis.opstreelabs.in"
          "/snapshot.storage.k8s.io"
        ];
        hash = "sha256-QvBt4Tg+pK0oG6gMusbJuUs09udA/hEtMQ8dntmd2PM=";
      };

      kubeconform-schemas = pkgs.linkFarm "kubeconform-schemas" {
        kubernetes = "${kubernetesSchemas}/v${kubernetesVersion}-standalone-strict";
        crds-catalog = crdsCatalog;
      };

      # Fetches an entry of an app's sources.lock.json. The name hashes all
      # fields except hash so any change forces a re-fetch.
      fetchSource =
        source:
        let
          id = builtins.hashString "sha256" (builtins.toJSON (removeAttrs source [ "hash" ]));
          validChartName = builtins.match "[A-Za-z0-9][A-Za-z0-9._-]*" source.name != null;
          validChartVersion =
            builtins.match "v?[0-9]+\\.[0-9]+\\.[0-9]+(-[0-9A-Za-z.-]+)?(\\+[0-9A-Za-z.-]+)?" source.version
            != null;
          repoParts = lib.splitString "/" source.repo;
          validChartRepo =
            builtins.match "(https|oci)://[^/@[:space:]?#]+(/.*)?" source.repo != null
            && !lib.elem "." repoParts
            && !lib.elem ".." repoParts
            && (!lib.hasPrefix "oci://" source.repo || !lib.hasSuffix "/" source.repo);
          validFileUrl =
            builtins.match "https://[^/@[:space:]?#]+/[^[:space:]#]+" source.url != null
            && !lib.hasSuffix "/info/refs" source.url
            && !lib.hasSuffix "/git-upload-pack" source.url;
          isCommitSha = builtins.match "[0-9a-f]{40}" source.ref != null;
          tagName = lib.removePrefix "refs/tags/" source.ref;
          isTagRef =
            builtins.match "[A-Za-z0-9][A-Za-z0-9._/-]*" tagName != null
            && tagName != "HEAD"
            && !lib.any (prefix: lib.hasPrefix prefix tagName) [
              "heads/"
              "pull/"
              "refs/"
              "remotes/"
              "tags/"
            ]
            && !lib.hasInfix ".." source.ref
            && !lib.hasInfix "//" source.ref
            && !lib.hasSuffix "/" source.ref;
          gitParts = lib.splitString "/" (lib.removePrefix "https://github.com/" source.url);
          validGit =
            builtins.match "https://github\\.com/[^/@[:space:]?#]+/[^/@[:space:]?#]+" source.url != null
            && !lib.elem "." gitParts
            && !lib.elem ".." gitParts
            && !lib.hasInfix ".git" (lib.toLower (lib.removePrefix "https://github.com/" source.url))
            && !lib.elem "_git" (lib.splitString "/" (lib.toLower source.url))
            && (isCommitSha || isTagRef);
          label =
            {
              file = baseNameOf source.url;
              git = "${baseNameOf source.url}-${source.ref}";
              chart = "${source.name}-${source.version}";
            }
            .${source.type};
          name = lib.strings.sanitizeDerivationName "${label}-source-${builtins.substring 0 16 id}";
          hash = if source.hash == "" then lib.fakeHash else source.hash;
          chartRef =
            if lib.hasPrefix "oci://" source.repo then "${source.repo}/${source.name}" else source.name;
          pullArgs =
            lib.optionals (!lib.hasPrefix "oci://" source.repo) [
              "--repo"
              source.repo
            ]
            ++ [
              "--version"
              source.version
              "--destination"
              "pulled"
              "--"
              chartRef
            ];
        in
        {
          file =
            assert lib.assertMsg validFileUrl "Invalid file URL: ${source.url}";
            pkgs.fetchurl {
              inherit name hash;
              inherit (source) url;
            };
          # Deterministic shallow bare mirror served to real git via Smart HTTP.
          git =
            assert lib.assertMsg validGit "Invalid git source: ${source.url} (${source.ref})";
            pkgs.runCommand name
              {
                nativeBuildInputs = [
                  pkgs.git
                  pkgs.cacert
                ];
                impureEnvVars = lib.fetchers.proxyImpureEnvVars;
                outputHashMode = "recursive";
                outputHash = hash;
              }
              ''
                export HOME=$TMPDIR
                export GIT_CONFIG_NOSYSTEM=1
                export GIT_CONFIG_GLOBAL=/dev/null
                url=${lib.escapeShellArg source.url}
                ref=${lib.escapeShellArg source.ref}
                git init --bare -q work.git
                if [[ $ref =~ ^[0-9a-f]{40}$ ]]; then
                  for attempt in 1 2 3; do
                    if git -C work.git fetch -q --depth=1 --no-tags "$url" "$ref"; then
                      break
                    fi
                    [[ $attempt -lt 3 ]] || exit 1
                    sleep $((attempt * 5))
                  done
                  mkdir -p "$out/objects/pack" "$out/refs/pinned"
                  git -C work.git rev-parse FETCH_HEAD > "$out/refs/pinned/$ref"
                  git -C work.git update-ref "refs/pinned/$ref" FETCH_HEAD
                else
                  tag=''${ref#refs/tags/}
                  if git ls-remote "$url" "refs/$tag" "refs/heads/$tag" | grep -q .; then
                    echo "Ref $ref matches a branch or other ref in $url; pin a commit SHA or unambiguous tag" >&2
                    exit 1
                  fi
                  for attempt in 1 2 3; do
                    if git -C work.git fetch -q --depth=1 --no-tags "$url" "refs/tags/$tag:refs/tags/$tag"; then
                      break
                    fi
                    [[ $attempt -lt 3 ]] || exit 1
                    sleep $((attempt * 5))
                  done
                  mkdir -p "$out/objects/pack" "$(dirname "$out/refs/tags/$tag")"
                  git -C work.git rev-parse "refs/tags/$tag" > "$out/refs/tags/$tag"
                fi
                if [[ -f work.git/shallow ]]; then
                  LC_ALL=C sort -u work.git/shallow > "$out/shallow"
                fi
                printf 'ref: refs/heads/__unpinned__\n' > "$out/HEAD"
                printf '[core]\n\trepositoryformatversion = 0\n\tfilemode = true\n\tbare = true\n[uploadpack]\n\tallowReachableSHA1InWant = true\n[http]\n\tuploadpack = true\n' > "$out/config"
                git -C work.git rev-list --objects --all | awk '{print $1}' | LC_ALL=C sort -u | \
                  git -C work.git -c pack.threads=1 -c pack.compression=0 -c pack.writeReverseIndex=false \
                    pack-objects -q --window=0 --depth=0 ../pack-out >/dev/null
                mv pack-out-*.pack pack-out-*.idx "$out/objects/pack/"
                for f in "$out/objects/pack"/pack-out-*; do
                  mv "$f" "''${f/pack-out-/pack-}"
                done
              '';
          # Raw chart archive; real helm pull --untar unpacks it at render time.
          chart =
            assert lib.assertMsg validChartRepo "Invalid chart repo: ${source.repo}";
            assert lib.assertMsg validChartName "Invalid chart name: ${source.name}";
            assert lib.assertMsg validChartVersion "Invalid chart version: ${source.version}";
            pkgs.runCommand name
              {
                nativeBuildInputs = [
                  helm
                  pkgs.cacert
                ];
                impureEnvVars = lib.fetchers.proxyImpureEnvVars;
                outputHashMode = "flat";
                outputHash = hash;
              }
              ''
                export HOME=$TMPDIR
                mkdir pulled
                for attempt in 1 2 3; do
                  if helm pull ${lib.escapeShellArgs pullArgs}; then
                    mv pulled/*.tgz "$out"
                    exit
                  fi
                  sleep $((attempt * 5))
                done
                exit 1
              '';
        }
        .${source.type};

      # Pinned remote sources per app, keyed by "<project>/<app>".
      projectsDir = ../../kubernetes/projects;
      lockEntry =
        lock:
        let
          rel = lib.removePrefix "${toString projectsDir}/" (toString lock);
          parts = lib.splitString "/" rel;
          project = builtins.elemAt parts 0;
          app = builtins.elemAt parts 1;
          key = "${project}/${app}";
          drvName = lib.strings.sanitizeDerivationName "kubernetes-sources-${project}-${app}";
        in
        assert lib.assertMsg (
          builtins.length parts == 3 && builtins.elemAt parts 2 == "sources.lock.json"
        ) "Unexpected lock file path: kubernetes/projects/${rel}";
        lib.nameValuePair key (
          pkgs.linkFarm drvName (
            lib.imap0 (i: source: {
              name = toString i;
              path = fetchSource source;
            }) (lib.importJSON lock)
          )
        );
      kubernetes-sources = lib.listToAttrs (
        map lockEntry (
          lib.filter (path: baseNameOf path == "sources.lock.json") (
            lib.filesystem.listFilesRecursive projectsDir
          )
        )
      );
    in
    {
      legacyPackages = { inherit kubernetes-sources; };

      packages = {
        inherit
          kustomize
          helm
          kubeconform
          kubeconform-schemas
          ;

        check-tools = pkgs.buildEnv {
          name = "check-tools";
          paths = [
            # Same as `nix fmt`.
            config.treefmt.build.wrapper
            kustomize
            helm
            kubeconform
            pkgs.actionlint
            pkgs.bash
            pkgs.coreutils
            pkgs.findutils
            pkgs.git
            pkgs.gitleaks
            pkgs.gnugrep
            pkgs.openssl
            pkgs.opentofu
            pkgs.prek
            pkgs.python3
            pkgs.shellcheck
            pkgs.util-linux
            pkgs.uv
            pkgs.yq-go
            pkgs.zizmor
          ];
        };
      };

      devShells.default = pkgs.mkShellNoCC {
        packages = [ config.packages.check-tools ];
        # check-tools.sh uses these tools instead of building its own copy.
        CHECK_TOOLS = config.packages.check-tools;
      };
    };
}
