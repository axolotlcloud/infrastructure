# Tools for the repository's prek hooks (prek.toml). Hooks run them through
# .github/scripts/check-tools.sh, which builds `check-tools` once and reuses
# it, and CI runs prek inside the default devShell, so both use these versions.
{
  perSystem =
    { config, pkgs, ... }:
    let
      # Upstream release binaries, so builds match Argo CD v3.0.12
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
        version = "5.6.0";
        url = "https://github.com/kubernetes-sigs/kustomize/releases/download/kustomize%2Fv${version}/kustomize_v${version}_linux_amd64.tar.gz";
        sha256 = "54e4031ddc4e7fc59e408da29e7c646e8e57b8088c51b84b3df0864f47b5148f";
      };

      helm = release rec {
        pname = "helm";
        version = "3.17.1";
        url = "https://get.helm.sh/helm-v${version}-linux-amd64.tar.gz";
        sha256 = "3b66f3cd28409f29832b1b35b43d9922959a32d795003149707fea84cbcd4469";
        path = "linux-amd64/helm";
      };

      kubeconform = release rec {
        pname = "kubeconform";
        version = "0.8.0";
        url = "https://github.com/yannh/kubeconform/releases/download/v${version}/kubeconform-linux-amd64.tar.gz";
        sha256 = "9bc2bffbf71f261128533edaf912153948b7ff238f9a531ae6d34466ec287883";
      };
    in
    {
      packages = {
        inherit kustomize helm kubeconform;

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
