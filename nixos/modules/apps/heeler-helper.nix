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
      # Sync regular files (not symlinks) so Heeler's `find -type f` integrity
      # check passes and Node's import.meta.url resolves state outside /nix/store.
      home.activation.heelerHostHelper =
        lib.hm.dag.entryBetween [ "reloadSystemd" ] [ "writeBoundary" ]
          ''
            if [[ ! -v DRY_RUN ]]; then
              (
                set -euo pipefail
                umask 077
                helper_dir="${helperDir}"
                app_dir="${appDir}"
                ${pkgs.coreutils}/bin/mkdir -p -m 0700 "$(${pkgs.coreutils}/bin/dirname "$helper_dir")" "$helper_dir"
                ${pkgs.coreutils}/bin/chmod 0700 "$helper_dir"
                tmp_new=$(${pkgs.coreutils}/bin/mktemp -d "$helper_dir/.nix-app-new.XXXXXX")
                tmp_old=""
                cleanup() {
                  if [ -n "$tmp_new" ] && [ -e "$tmp_new" ]; then
                    ${pkgs.coreutils}/bin/chmod -R u+w "$tmp_new" 2>/dev/null || true
                    ${pkgs.coreutils}/bin/rm -rf -- "$tmp_new"
                  fi
                  if [ -n "$tmp_old" ] && [ -e "$tmp_old" ]; then
                    ${pkgs.coreutils}/bin/chmod -R u+w "$tmp_old" 2>/dev/null || true
                    ${pkgs.coreutils}/bin/rm -rf -- "$tmp_old"
                  fi
                }
                trap cleanup EXIT
                ${pkgs.coreutils}/bin/cp -r --no-preserve=mode "${heeler-host-helper}/share/heeler/host-helper/app/." "$tmp_new/"
                ${pkgs.findutils}/bin/find "$tmp_new" -type d -exec ${pkgs.coreutils}/bin/chmod 0700 {} +
                ${pkgs.findutils}/bin/find "$tmp_new" -type f -exec ${pkgs.coreutils}/bin/chmod 0400 {} +
                if [ -e "$app_dir" ] || [ -L "$app_dir" ]; then
                  tmp_old="$helper_dir/.nix-app-old.$$"
                  ${pkgs.coreutils}/bin/rm -rf -- "$tmp_old"
                  ${pkgs.coreutils}/bin/mv -- "$app_dir" "$tmp_old"
                fi
                if ! ${pkgs.coreutils}/bin/mv -- "$tmp_new" "$app_dir"; then
                  if [ -n "$tmp_old" ] && [ -e "$tmp_old" ] && [ ! -e "$app_dir" ]; then
                    ${pkgs.coreutils}/bin/mv -- "$tmp_old" "$app_dir" || true
                    tmp_old=""
                  fi
                  exit 1
                fi
                tmp_new=""
              )
            fi
          '';

      systemd.user.services.heeler-host-helper = {
        Unit = {
          Description = "Heeler Host Helper";
          StartLimitIntervalSec = 10;
          StartLimitBurst = 5;
          # Triggers a restart via sd-switch when the packaged helper changes.
          X-Heeler-Host-Helper = "${heeler-host-helper}";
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
