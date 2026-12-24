{
  lib,
  clangStdenv,
  callPackage,
  apple-sdk_15,
  makeWrapper,
  patchelf,
  curl,
  fontconfig,
  freetype,
  gdk-pixbuf,
  glib,
  harfbuzz,
  libglvnd,
  librsvg,
  libxcb,
  libxkbcommon,
  vulkan-loader,
  wayland,
  wgpu-native,
}: let
  source = callPackage ./source.nix {stdenv = clangStdenv;};
  linux = clangStdenv.hostPlatform.isLinux;
  linked = lib.optionals linux [fontconfig freetype harfbuzz libxcb libxkbcommon wayland wgpu-native];
  # Opened at run time with dlopen: nothing in the ELF's NEEDED list names them.
  dlopened = [curl gdk-pixbuf glib libglvnd vulkan-loader];
in
  clangStdenv.mkDerivation {
    pname = "nanolight";
    inherit (source) version src;

    nativeBuildInputs = [source.blood] ++ lib.optionals linux [makeWrapper patchelf];
    buildInputs = lib.optional (!linux) apple-sdk_15;
    env = {BLOOD_CC = "${source.cc linked}/bin/cc";} // lib.optionalAttrs (!linux) {MACOSX_DEPLOYMENT_TARGET = "14.0";};

    postConfigure = source.configure;
    buildPhase = ''
      runHook preBuild
      BLOOD_CPU=generic blood build nl.main.main -o nanolight
      runHook postBuild
    '';

    doCheck = true;
    checkPhase = ''
      runHook preCheck
      blood test
      runHook postCheck
    '';

    installPhase =
      ''
        runHook preInstall
      ''
      + (
        if linux
        then ''
          install -D nanolight $out/libexec/nanolight
        ''
        else ''
          app=$out/Applications/Nanolight.app/Contents
          install -D nanolight $app/MacOS/nanolight
          install -Dm644 macos/AppIcon.icns $app/Resources/AppIcon.icns
          substitute macos/Info.plist $app/Info.plist --replace-fail @version@ ${source.version}
          mkdir $out/bin
          ln -s $app/MacOS/nanolight $out/bin/nanolight
        ''
      )
      + ''
        runHook postInstall
      '';

    # An rpath, not LD_LIBRARY_PATH: the launcher's children must not inherit the store's libraries.
    # It is added after fixup, whose patchelf pass would shrink it away. The two needed ones are
    # wgpu-native's to open, which has no rpath of ours, and finds what is loaded.
    postFixup = lib.optionalString linux ''
      patchelf --add-rpath ${lib.makeLibraryPath dlopened} \
        --add-needed libvulkan.so.1 --add-needed libEGL.so.1 $out/libexec/nanolight
      # A file of its own: X11 knows the window by the program's name. It is told
      # gdk-pixbuf's kinds of images, SVG with them.
      makeWrapper $out/libexec/nanolight $out/bin/nanolight \
        --set GDK_PIXBUF_MODULE_FILE ${librsvg}/${gdk-pixbuf.binaryDir}/loaders.cache
    '';

    meta = {
      description = "A launcher for macOS, Linux and Windows";
      license = lib.licenses.mit;
      mainProgram = "nanolight";
      platforms = lib.platforms.linux ++ ["aarch64-darwin"];
    };
  }
