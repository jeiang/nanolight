{
  lib,
  clangStdenv,
  callPackage,
}: let
  source = callPackage ./source.nix {stdenv = clangStdenv;};
in
  clangStdenv.mkDerivation {
    pname = "nanolight-server";
    inherit (source) version src;

    nativeBuildInputs = [source.blood];
    env.BLOOD_CC = "${source.cc []}/bin/cc";

    postConfigure = source.configure;
    buildPhase = ''
      runHook preBuild
      BLOOD_CPU=generic blood build nl.server_main.main -o nanolight-server
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      install -D nanolight-server $out/bin/nanolight-server
      runHook postInstall
    '';

    meta = {
      description = "Sync server for Nanolight";
      license = lib.licenses.mit;
      mainProgram = "nanolight-server";
      platforms = lib.platforms.linux ++ ["aarch64-darwin"];
    };
  }
