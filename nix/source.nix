# What a build reads, and what it is built with: Nanolight's sources, the
# compiler, the packages of package.lock, and a C compiler Blood takes.
{
  lib,
  stdenv,
  callPackage,
  runCommand,
  stdenvNoCC,
  writeShellScript,
  apple-sdk_15,
  cacert,
  git,
}: let
  blood = callPackage ./blood.nix {};

  root = ../.;
  only = files:
    lib.fileset.toSource {
      inherit root;
      fileset = lib.fileset.unions files;
    };

  # The build after the last release, which a Nix build says it is.
  buildFile = ../src/core/build.blood;
  stamped = builtins.head (builtins.match ''.*VERSION: str = "([^"]+)".*'' (builtins.readFile buildFile));

  # The fetched packages, as Blood keeps them for a build without a network.
  packages = stdenvNoCC.mkDerivation {
    name = "nanolight-packages";
    src = only [
      ../workspace.blood
      ../package.lock
      (lib.fileset.fileFilter (file: file.name == "package.blood") ../src)
      ../tools/package.blood
    ];
    nativeBuildInputs = [blood cacert git];
    dontConfigure = true;
    dontInstall = true;
    dontFixup = true;
    buildPhase = ''
      export HOME=$TMPDIR BLOOD_PKG_CACHE=$out
      blood pkg fetch
      # The clone they came from differs each time, and what is noted of their
      # C code on each system.
      rm -r $out/git $out/ffi-symbols
    '';
    outputHashMode = "recursive";
    outputHash = "sha256-G92MFgT+Xo09eZ3+jMRKHlquywMYgCntRFaBTx1CzOg=";
  };
in rec {
  inherit blood packages;
  version = lib.removeSuffix "-dev" stamped;

  src = only [../src ../tools ../macos ../workspace.blood ../package.lock ../LICENSE];

  # Blood lets a fetched package include what lies in the system's folders, in
  # the macOS SDK, or beside the C compiler, and nothing else. So what is
  # elsewhere is copied there: clang's own headers, and those of `libraries` and
  # the C library, or the ones nixpkgs links into the SDK.
  cc = libraries: let
    clang = stdenv.cc;
    headers =
      if stdenv.hostPlatform.isLinux
      then map (library: "${lib.getDev library}/include/.") (libraries ++ [clang.libc])
      else ["${apple-sdk_15.sdkroot}/usr/include/cups"];
    # -U__ELF__: as tools/linux-cc says. Off Linux it is not defined.
    script = writeShellScript "cc" ''
      here=$(dirname "$0")/..
      exec ${clang}/bin/clang -Qunused-arguments -U__ELF__ \
        -nobuiltininc -isystem $here/lib/clang/include -isystem $here/include \
        ${lib.concatMapStringsSep " " (library: "-L${lib.getLib library}/lib") libraries} "$@"
    '';
  in
    runCommand "nanolight-cc" {} ''
      mkdir -p $out/bin $out/lib/clang $out/include
      cp ${script} $out/bin/cc
      cp -rL ${clang}/resource-root/include $out/lib/clang/include
      for from in ${lib.escapeShellArgs headers}; do
        cp -rL --no-preserve=mode,ownership $from $out/include/
      done
      # Included by their own names.
      for folder in freetype2 harfbuzz; do
        if [ -d $out/include/$folder ]; then cp -r $out/include/$folder/. $out/include/; fi
      done
    '';

  # A build's steps before it compiles: offline, with Nix's own mark on it.
  configure = ''
    export HOME=$TMPDIR BLOOD_PKG_CACHE=${packages} BLOOD_OFFLINE=1
    substituteInPlace src/core/build.blood \
      --replace-fail '"${stamped}"' '"${version}"' \
      --replace-fail 'NIX: bool = false' 'NIX: bool = true'
  '';
}
