# Reads the config.toml each client module writes with Nanolight's own parser
# (tools/main.blood's check-config), so a key the app would refuse or ignore fails the
# flake instead of falling back to the defaults at run time. The tool must also
# refuse a misspelled key and a wrongly typed value.
{
  self,
  nixpkgs,
  pkgs,
}: let
  lib = nixpkgs.lib;
  evals = import ./evals.nix {inherit self nixpkgs pkgs;};
  source = pkgs.callPackage ../source.nix {stdenv = pkgs.clangStdenv;};
  written = [
    evals.nixos.config.environment.etc."nanolight/config.toml".source
    evals.darwin.config.environment.etc."nanolight/config.toml".source
    evals.home.config.xdg.configFile."nanolight/config.toml".source
  ];
  refused = [evals.misspelledKey evals.wrongType];
in
  pkgs.clangStdenv.mkDerivation {
    pname = "nanolight-config-parse";
    inherit (source) version src;

    nativeBuildInputs = [source.blood];
    env.BLOOD_CC = "${source.cc []}/bin/cc";

    postConfigure = source.configure;
    buildPhase = ''
      runHook preBuild
      blood build nl.tools.main -o nanolight-tools
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      ./nanolight-tools check-config ${lib.escapeShellArgs written}
      for f in ${lib.escapeShellArgs refused}; do
        if ./nanolight-tools check-config "$f"; then
          echo "$f: accepted, but the app would not take all of it" >&2
          exit 1
        fi
      done
      touch $out
      runHook postInstall
    '';
  }
