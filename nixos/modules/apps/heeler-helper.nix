# Heeler Host Helper for Agent Notifications, Live Activities, and Usage.
# Packaged from a pinned release tag instead of letting the iOS app install it.
{ ... }:
let
  mkHeelerHostHelper =
    pkgs:
    pkgs.stdenvNoCC.mkDerivation rec {
      pname = "heeler-host-helper";
      version = "0.5.27";

      # Pinned to the released App Store tag (Heeler 0.1.30 / Host Helper 0.5.27).
      src = pkgs.fetchFromGitHub {
        owner = "ZingerLittleBee";
        repo = "Heeler";
        tag = "builds/0.1.30/94";
        sparseCheckout = [ "/plugin/helper" ];
        hash = "sha256-MjVTER6eA/FYU7jj3cq1Yx22CmX2hPBuPTDpnbZ/W9s=";
      };

      dontBuild = true;
      dontPatchShebangs = true;

      installPhase = ''
        runHook preInstall
        mkdir -p $out/share/heeler/host-helper/app
        cp -r plugin/helper/. $out/share/heeler/host-helper/app/
        runHook postInstall
      '';

      nativeInstallCheckInputs = [ pkgs.nodejs ];
      doInstallCheck = true;

      # Verify version, manifest SHA-256 hashes, and ESM syntax on the installed tree.
      installCheckPhase = ''
        runHook preInstallCheck
        node -e '
          const crypto = require("node:crypto");
          const fs = require("node:fs");
          const path = require("node:path");
          const root = path.join(process.env.out, "share/heeler/host-helper/app");
          const version = JSON.parse(fs.readFileSync(path.join(root, "version.json"), "utf8")).version;
          const manifest = JSON.parse(fs.readFileSync(path.join(root, "manifest.json"), "utf8"));
          if (version !== process.env.version || manifest.version !== process.env.version) {
            throw new Error("version mismatch: " + version + " / " + manifest.version + " != " + process.env.version);
          }
          const actual = new Map();
          const walk = (dir, prefix) => {
            for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
              const rel = prefix ? prefix + "/" + entry.name : entry.name;
              const full = path.join(dir, entry.name);
              if (entry.isDirectory()) walk(full, rel);
              else if (entry.isFile() && rel !== "manifest.json") {
                actual.set(rel, crypto.createHash("sha256").update(fs.readFileSync(full)).digest("hex"));
              }
            }
          };
          walk(root, "");
          if (actual.size !== manifest.files.length) {
            throw new Error("file count mismatch: " + actual.size + " != " + manifest.files.length);
          }
          for (const file of manifest.files) {
            if (actual.get(file.path) !== file.sha256) {
              throw new Error("hash mismatch for " + file.path);
            }
          }
        '
        node --check "$out/share/heeler/host-helper/app/main.js"
        node --check "$out/share/heeler/host-helper/app/usage-query.js"
        node --check "$out/share/heeler/host-helper/app/extensions/heeler-session.js"
        runHook postInstallCheck
      '';
    };
in
{
  perSystem =
    { pkgs, ... }:
    {
      packages.heeler-host-helper = mkHeelerHostHelper pkgs;
    };

  den.aspects.dennis.homeManager =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      heeler-host-helper = mkHeelerHostHelper pkgs;
      helperDir = "${config.home.homeDirectory}/.local/share/heeler/host-helper";
      appDir = "${helperDir}/app";
    in
    {
      # Copy regular files (not symlinks) so Heeler's `find -type f` integrity
      # check passes and Node's import.meta.url resolves state outside /nix/store.
      home.activation.heelerHostHelper =
        lib.hm.dag.entryBetween [ "reloadSystemd" ] [ "writeBoundary" ]
          ''
            if [[ ! -v DRY_RUN ]]; then
              (
                set -euo pipefail
                shopt -s nullglob
                umask 077
                helper_dir="${helperDir}"
                app_dir="${appDir}"
                remove_path() {
                  local p="$1"
                  [ -e "$p" ] || [ -L "$p" ] || return 0
                  if [ ! -L "$p" ] && [ -d "$p" ]; then
                    ${pkgs.findutils}/bin/find "$p" -type d -exec ${pkgs.coreutils}/bin/chmod u+w {} + 2>/dev/null || true
                  fi
                  ${pkgs.coreutils}/bin/rm -rf -- "$p"
                }
                ${pkgs.coreutils}/bin/mkdir -p -m 0700 "$(${pkgs.coreutils}/bin/dirname "$helper_dir")" "$helper_dir"
                ${pkgs.coreutils}/bin/chmod 0700 "$helper_dir"
                for stale in "$helper_dir"/.nix-app-new.* "$helper_dir"/.nix-app-old.*; do
                  remove_path "$stale"
                done
                tmp_new=$(${pkgs.coreutils}/bin/mktemp -d "$helper_dir/.nix-app-new.XXXXXX")
                cleanup() {
                  if [ -n "$tmp_new" ]; then
                    remove_path "$tmp_new"
                  fi
                }
                trap cleanup EXIT
                ${pkgs.coreutils}/bin/cp -r --no-preserve=mode "${heeler-host-helper}/share/heeler/host-helper/app/." "$tmp_new/"
                ${pkgs.findutils}/bin/find "$tmp_new" -type d -exec ${pkgs.coreutils}/bin/chmod 0700 {} +
                ${pkgs.findutils}/bin/find "$tmp_new" -type f -exec ${pkgs.coreutils}/bin/chmod 0400 {} +
                if [ -e "$app_dir" ] || [ -L "$app_dir" ]; then
                  ${pkgs.coreutils}/bin/mv -T --exchange -- "$tmp_new" "$app_dir"
                else
                  ${pkgs.coreutils}/bin/mv -T -- "$tmp_new" "$app_dir"
                  tmp_new=""
                fi
              )
            fi
          '';

      # Overwrite unit and wants links if Heeler's Update or Repair replaces them.
      xdg.configFile."systemd/user/heeler-host-helper.service".force = true;
      xdg.configFile."systemd/user/default.target.wants/heeler-host-helper.service".force = true;

      # Pi names its conversation for Heeler's Chat through this extension.
      home.file.".pi/agent/extensions/heeler-session.js" = {
        source = "${heeler-host-helper}/share/heeler/host-helper/app/extensions/heeler-session.js";
        force = true;
      };

      systemd.user.services.heeler-host-helper = {
        Unit = {
          Description = "Heeler Host Helper";
          StartLimitIntervalSec = 10;
          StartLimitBurst = 5;
          # Triggers a restart via sd-switch when the packaged helper changes.
          X-Restart-Triggers = [ "${heeler-host-helper}" ];
        };
        Service = {
          # Quoted paths match Heeler's ExecStart unit parser for Node detection.
          ExecStart = ''"${pkgs.nodejs}/bin/node" "${appDir}/main.js"'';
          Restart = "always";
          RestartSec = 1;
          UMask = "0077";
          NoNewPrivileges = true;
        };
        Install = {
          WantedBy = [ "default.target" ];
        };
      };
    };
}
