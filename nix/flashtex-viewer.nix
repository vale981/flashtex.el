{
  stdenvNoCC,
  python3,
  gtk4,
  gobject-introspection,
  wrapGAppsHook4,
}:
let
  python = python3.withPackages (ps: [
    ps.pygobject3
    ps.pymupdf
  ]);
in
stdenvNoCC.mkDerivation {
  pname = "flashtex-viewer";
  version = "0.1";

  dontUnpack = true;
  nativeBuildInputs = [
    gobject-introspection
    wrapGAppsHook4
  ];
  buildInputs = [ gtk4 ];

  installPhase = ''
    mkdir -p $out/bin
    sed '1s|^#!.*|#!${python.interpreter}|' ${../viewer/flashtex-viewer.py} > $out/bin/flashtex-viewer
    chmod 755 $out/bin/flashtex-viewer
  '';

  meta.mainProgram = "flashtex-viewer";
}
