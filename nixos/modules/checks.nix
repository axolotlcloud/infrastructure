# Tools for the repository's prek hooks (prek.toml). Hooks run them through
# .github/scripts/check-tools.sh, which builds `check-tools` once and reuses
# it, and CI runs prek inside the default devShell, so both use these versions.
{
  perSystem =
    { config, pkgs, ... }:
    let
      # Upstream release binaries, so builds match Argo CD v3.5.13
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
        version = "4.2.1";
        url = "https://get.helm.sh/helm-v${version}-linux-amd64.tar.gz";
        sha256 = "479dca836e5b45e8bd222400c5591b0e3a647378f03ff96597180db97c17fdae";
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
