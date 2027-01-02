# Tools for the repository's prek hooks (prek.toml). Hooks run them through
# .github/scripts/check-tools.sh, which builds `check-tools` once and reuses
# it, and CI runs prek inside the default devShell, so both use these versions.
{
  perSystem =
    { config, pkgs, ... }:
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
          "/csi.ceph.io"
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
        hash = "sha256-QM0+9nWDusYYabbhLkxSnKpjG25NMnxi5E8NNcWKFz8=";
      };

      kubeconform-schemas = pkgs.linkFarm "kubeconform-schemas" {
        kubernetes = "${kubernetesSchemas}/v${kubernetesVersion}-standalone-strict";
        crds-catalog = crdsCatalog;
      };
    in
    {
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
            pkgs.opentofu
            pkgs.prek
            pkgs.python3
            pkgs.shellcheck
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
