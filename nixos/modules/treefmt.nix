{ inputs, ... }:
{
  imports = [ inputs.treefmt-nix.flakeModule ];
  perSystem =
    { lib, pkgs, ... }:
    let
      yamlfmtSettings = {
        formatter = {
          type = "basic";
          retain_line_breaks_single = true;
        };
      };
      yamlfmtConfig = name: settings: "-conf=${(pkgs.formats.yaml { }).generate "${name}.yaml" settings}";
    in
    {
      treefmt = {
        # Format the whole repository. The flake's source is the whole Git
        # repository, so the flake check can see files outside nixos/.
        projectRoot = inputs.self.sourceInfo.outPath;
        # Only the root has a .gitattributes, and .git is a file in worktrees.
        projectRootFile = ".gitattributes";

        settings.global.excludes = [
          # Encrypted with git-crypt.
          "talos/secrets.yaml"
          "network/terraform.tfvars"
          # Vendored Helm charts and generated manifests.
          "kubernetes/**/charts/**"
          "kubernetes/projects/core/monitoring/kube-prometheus/build.yaml"
          "kubernetes/projects/core/monitoring-crds/prometheus-operator-crds.yaml"
        ];

        programs.nixfmt.enable = true;

        # docs/ is left out: mdformat escapes characters such as `<` in ways
        # that Python-Markdown, which Zensical uses, renders literally.
        programs.mdformat = {
          enable = true;
          plugins = ps: [ ps.mdformat-gfm ];
          settings = {
            number = true;
            wrap = "keep";
          };
        };
        settings.formatter.mdformat.excludes = [ "docs/**" ];

        programs.shfmt = {
          enable = true;
          indent_size = 2;
        };
        settings.formatter.shfmt.options = [ "-ci" ];

        programs.terraform = {
          enable = true;
          package = pkgs.opentofu;
        };

        programs.yamlfmt = {
          enable = true;
          settings = lib.recursiveUpdate yamlfmtSettings { formatter.indentless_arrays = true; };
        };
        settings.formatter.yamlfmt.excludes = [
          ".github/**"
          # Copied from upstream charts and examples. Keeping them verbatim
          # keeps upstream diffs readable.
          "kubernetes/**/values.yaml"
          "kubernetes/**/*.values.yaml"
          "kubernetes/projects/apps/minecraft/gate/files/config.yaml"
          "kubernetes/projects/core/rook-ceph/cluster.yaml"
        ];

        # GitHub workflows indent their sequences.
        settings.formatter.yamlfmt-github = {
          command = lib.getExe pkgs.yamlfmt;
          options = [ (yamlfmtConfig "yamlfmt-github" yamlfmtSettings) ];
          includes = [
            ".github/**/*.yaml"
            ".github/**/*.yml"
          ];
        };
      };
    };
}
