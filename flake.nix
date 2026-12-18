{
  description = "Live pdfLaTeX preview for Emacs on the incremental FlashTeX engine";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
      version = "0.2.0";
    in
    {
      # The engine host (FlashTeX with this repository's patches) and the
      # viewer.  `flashtex-host` reads TeX Live through the `texlive` it is
      # built with: override it with the TeX Live your documents need.
      overlays.default = final: _prev: {
        flashtex-host = final.callPackage ./nix/flashtex-host.nix { texlive = final.texliveSmall; };
        flashtex-viewer = final.callPackage ./nix/flashtex-viewer.nix { };
      };

      # The Emacs package, built (and native-compiled) with the Emacs of
      # `epkgs`: `(emacsPackagesFor myEmacs).emacsWithPackages (epkgs:
      # [ (flashtex.lib.emacsPackage epkgs) ])`.
      lib.emacsPackage =
        epkgs:
        epkgs.trivialBuild {
          pname = "flashtex";
          inherit version;
          src = ./flashtex.el;
        };

      packages = forAllSystems (
        pkgs:
        let
          own = self.overlays.default pkgs pkgs;
        in
        own
        // {
          emacs-flashtex = self.lib.emacsPackage pkgs.emacsPackages;
          default = own.flashtex-viewer;
        }
      );

      checks = forAllSystems (pkgs: {
        byte-compile = pkgs.runCommand "flashtex-byte-compile" { nativeBuildInputs = [ pkgs.emacs ]; } ''
          cp ${./flashtex.el} flashtex.el
          emacs --batch --eval '(setq byte-compile-error-on-warn t)' -f batch-byte-compile flashtex.el
          touch $out
        '';
        viewer-syntax = pkgs.runCommand "flashtex-viewer-syntax" { nativeBuildInputs = [ pkgs.python3 ]; } ''
          python3 -m py_compile ${./viewer/flashtex-viewer.py}
          touch $out
        '';
      });
    };
}
