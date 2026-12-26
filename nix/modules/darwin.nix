self: {
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.programs.nanolight;
  user = config.system.primaryUser;
  configPath = "/etc/nanolight/config.toml";
  storeApp = "${cfg.package}/Applications/Nanolight.app";
  installedApp = "/Applications/Nanolight.app";
  stamp = "/var/db/nanolight/app-source";
  signed = cfg.codesignIdentity != null;
  label = config.launchd.user.agents.nanolight.serviceConfig.Label;
  exe =
    if signed
    then "${installedApp}/Contents/MacOS/nanolight"
    else lib.getExe cfg.package;
in {
  imports = [(import ./client-options.nix self)];

  options.programs.nanolight = {
    codesignIdentity = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "Apple Development: Jane Doe (ABCDE12345)";
      description = ''
        A signing identity in the primary user's login keychain. When set, the app is
        copied to /Applications/Nanolight.app and signed there with it, and the launch
        agent and the nanolight command run that copy. The Accessibility grant then
        survives rebuilds, because macOS ties it to the signature. When null, the app
        from the Nix store runs with its ad-hoc signature, and the grant is lost on each
        rebuild.
      '';
    };
    disableSpotlightShortcut = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Turn off Spotlight's Command-Space shortcut (symbolic hotkey 64), which Nanolight's default hotkey uses.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = !(signed || cfg.disableSpotlightShortcut) || user != null;
        message = "programs.nanolight needs system.primaryUser to sign the app or to change Spotlight's shortcut.";
      }
    ];

    # The package's app would be a second Nanolight, without the Accessibility grant, in /Applications/Nix Apps.
    environment.systemPackages = [
      (
        if signed
        then pkgs.linkFarm "nanolight" {"bin/nanolight" = exe;}
        else cfg.package
      )
    ];
    environment.etc."nanolight/config.toml".source = cfg.configFile;

    launchd.user.agents.nanolight.serviceConfig = import ./launch-agent.nix {inherit exe configPath;};

    system.activationScripts.postActivation.text = lib.concatStrings [
      (lib.optionalString signed ''
        if [ "$(cat ${stamp} 2>/dev/null)" != ${lib.escapeShellArg "${storeApp} ${cfg.codesignIdentity}"} ] || ! sudo -u ${user} codesign --verify ${installedApp} 2>/dev/null; then
          echo "signing ${installedApp} with ${cfg.codesignIdentity}..." >&2
          rm -rf ${installedApp}
          cp -R ${storeApp} ${installedApp}
          chown -R ${user} ${installedApp}
          chmod -R u+w ${installedApp}
          # -H: codesign finds the login keychain through the user's HOME; root's has none.
          if sudo -H -u ${user} codesign --force --deep --sign ${lib.escapeShellArg cfg.codesignIdentity} ${installedApp}; then
            mkdir -p "$(dirname ${stamp})"
            echo ${lib.escapeShellArg "${storeApp} ${cfg.codesignIdentity}"} > ${stamp}
            uid=$(id -u ${user})
            launchctl kickstart -k "gui/$uid/"${lib.escapeShellArg label} \
              || echo "warning: could not restart ${label}; relaunch it to run the signed copy" >&2
          else
            echo "warning: codesign failed; is the identity in ${user}'s login keychain?" >&2
          fi
        fi
      '')
      (lib.optionalString cfg.disableSpotlightShortcut ''
        # XML: the `{ … }` form stores every value as a string, which the app reads as no entry.
        sudo -u ${user} defaults write com.apple.symbolichotkeys AppleSymbolicHotKeys -dict-add 64 \
          '<dict><key>enabled</key><false/><key>value</key><dict><key>parameters</key><array><integer>32</integer><integer>49</integer><integer>1048576</integer></array><key>type</key><string>standard</string></dict></dict>'
        # activateSettings -u no longer reloads symbolic hotkeys; this sets the live one too.
        launchctl asuser "$(id -u ${user})" sudo -u ${user} /usr/bin/osascript -l JavaScript \
          -e 'ObjC.import("CoreGraphics"); ObjC.bindFunction("CGSSetSymbolicHotKeyEnabled", ["int", ["int", "bool"]]); $.CGSSetSymbolicHotKeyEnabled(64, false)' \
          >/dev/null || true
      '')
    ];
  };
}
