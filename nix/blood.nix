# The Blood compiler that workspace.blood pins, from the project's release, as
# tools/get-blood takes it.
#
# Its standard library comes compiled, and sealed to the program's exact bytes.
# On Linux the program is patched to find its C library, so the library is
# sealed again, from its source.
{
  lib,
  stdenv,
  fetchurl,
  fetchgit,
  autoPatchelfHook,
  clang,
}: let
  version = builtins.head (builtins.match ''.*toolchain: "([^"]+)".*'' (builtins.readFile ../workspace.blood));
  file =
    "blood-${version}-"
    + {
      aarch64-darwin = "macos-arm64";
      aarch64-linux = "linux-arm64";
      x86_64-linux = "linux-x86_64";
    }
    .${
      stdenv.hostPlatform.system
    }
    + ".tar.gz";
  # "<sha256>  <file>" lines.
  sums = lib.pipe (builtins.readFile ../tools/get-blood.sha256) [
    (lib.splitString "\n")
    (map (lib.splitString "  "))
    (lib.filter (line: lib.length line == 2))
    (map (line: lib.nameValuePair (lib.last line) (lib.head line)))
    lib.listToAttrs
  ];
  std = fetchgit {
    url = "https://github.com/anomalyco/blood.git";
    rev = "refs/tags/v${version}";
    sparseCheckout = ["std"];
    hash = "sha256-0lyXu7r0vH9D8VWTX/xMid/UIYV3WJirngQfL/dEAI8=";
  };
  linux = stdenv.hostPlatform.isLinux;
in
  stdenv.mkDerivation {
    pname = "blood";
    inherit version;
    src = fetchurl {
      url = "https://github.com/anomalyco/blood/releases/download/v${version}/${file}";
      sha256 = sums.${file};
    };
    sourceRoot = ".";

    nativeBuildInputs = lib.optionals linux [autoPatchelfHook clang];
    dontConfigure = true;
    dontBuild = true;
    # Not a byte is changed but what finds the C library, and that once.
    dontStrip = true;
    dontAutoPatchelf = true;
    dontFixup = !linux;

    installPhase = ''
      runHook preInstall
      mkdir -p $out/bin $out/libexec/blood
      cp -R blood share ${lib.optionalString (!linux) "std-store"} $out/libexec/blood/
      # Blood looks for the library beside the program, not beside a link to it.
      printf '#!%s\nexec %s "$@"\n' ${stdenv.shell} $out/libexec/blood/blood > $out/bin/blood
      chmod +x $out/bin/blood
      runHook postInstall
    '';

    postFixup = lib.optionalString linux ''
      autoPatchelf $out/libexec/blood
      cp -r ${std} source
      chmod -R u+w source
      echo 'Workspace { members: ["std"] }' > source/workspace.blood
      (cd source && HOME=$TMPDIR $out/bin/blood build --std-store $out/libexec/blood/std-store)
    '';

    meta = {
      description = "The Blood language's compiler";
      homepage = "https://github.com/anomalyco/blood";
      mainProgram = "blood";
      platforms = ["aarch64-darwin" "aarch64-linux" "x86_64-linux"];
      license = lib.licenses.mit;
      sourceProvenance = [lib.sourceTypes.binaryNativeCode];
    };
  }
