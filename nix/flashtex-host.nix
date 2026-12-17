{
  lib,
  rustPlatform,
  fetchFromGitHub,
  makeWrapper,
  texlive,
}:
let
  # The FlashTeX revision, shared with the Makefile.
  source = builtins.fromJSON (builtins.readFile ./flashtex-source.json);
in
rustPlatform.buildRustPackage {
  pname = "flashtex-host";
  version = "0.2.0-unstable-2026-12-13";

  src = fetchFromGitHub {
    owner = "flash-tex";
    repo = "flashtex";
    inherit (source) rev hash;
  };

  inherit (source) cargoHash;

  # Without it, a document using microtype never converges
  # after an edit, so every keystroke re-typesets the rest of the document.
  patches = map (p: ../patches + "/${p}") (builtins.attrNames (builtins.readDir ../patches));

  cargoBuildFlags = [
    "-p"
    "flashtex-engine"
    "--bin"
    "flashtex-host"
  ];
  doCheck = false;

  # tikv-jemalloc-sys must build its own prefixed jemalloc.
  preBuild = ''
    unset JEMALLOC_OVERRIDE
  '';

  nativeBuildInputs = [ makeWrapper ];

  # The host looks for its string pool beside its own executable.  Its
  # vendored kpathsea finds texmf.cnf only through TEXMFCNF, which the Nix
  # TeX Live wrappers set for their own binaries.
  postInstall = ''
    install -m 644 crates/flashtex-engine/pdftex.pool $out/bin/
    wrapProgram $out/bin/flashtex-host \
      --prefix PATH : ${texlive}/bin \
      --set-default TEXMFCNF ${texlive}/share/texmf-var/web2c
  '';

  meta = {
    description = "Incremental pdfTeX engine host speaking display-list-v3";
    homepage = "https://github.com/flash-tex/flashtex";
    license = lib.licenses.gpl2Plus;
    mainProgram = "flashtex-host";
  };
}
