# flashtex.el

Live pdfLaTeX preview for Emacs, built on the incremental
[FlashTeX](https://github.com/flash-tex/flashtex) engine. While typing, the
engine typesets only the pages an edit changes, and a native viewer draws
each changed page as soon as the engine sends it: usually tens of
milliseconds after the keystroke, whatever the length of the document.

This is a third-party client. It is not part of FlashTeX and not affiliated
with its authors.

![demo](assets/demo.gif)


## How it works

- `flashtex-mode` starts a FlashTeX engine host (`flashtex-host`) for the
  document and sends it the buffer's unsaved edits as byte-level changes, not whole
  files. The host keeps the document's state between compiles, restarts
  typesetting just before the edit, and stops once its state matches the
  previous run.
- The host writes the edits it receives to disk, so it works on a private
  copy of the project directory in `/tmp`. The original files are never
  touched.
- The host streams each typeset page as a display list (glyphs, rules,
  paths, images, with the source line of every glyph). `flashtex-viewer`
  turns a page's display list into a one-page PDF in memory and renders it
  with MuPDF right away. The compile's full PDF is only needed for pages the
  display list cannot describe.
- The source lines in the display lists give forward and inverse search,
  as SyncTeX does, without a `.synctex` file.

## Installation

The preview consists of three parts: the engine host (`flashtex-host`,
FlashTeX's engine with the patches in `patches/`), the viewer
(`flashtex-viewer`), and the Emacs package. Requirements: Linux, Emacs 30.1
or later, and TeX Live.

### Without Nix

The dependencies, by distribution:

| | Packages |
|---|---|
| Debian 13, Ubuntu | `git build-essential rustup emacs texlive-latex-recommended texlive-latex-extra texlive-fonts-recommended python3-gi gir1.2-gtk-4.0 python3-fitz`, then `rustup default stable` |
| Arch | `git base-devel rust emacs texlive-basic texlive-latex texlive-latexrecommended texlive-latexextra texlive-fontsrecommended python-gobject gtk4 python-pymupdf` |
| Fedora | `git gcc gcc-c++ make cargo emacs texlive-scheme-medium python3-gobject gtk4 python3-pymupdf` |

FlashTeX needs a recent stable Rust: Debian's and Ubuntu's `cargo` packages
are too old, hence `rustup` there. The TeX Live packages listed are a
minimum; documents may need more. The engine reads TeX Live through the
`kpsewhich` on `PATH`. The engine host and the viewer are built and
installed into `~/.local` with:

```sh
git clone https://github.com/vale981/flashtex.el
cd flashtex.el
make            # fetches FlashTeX, applies patches/, builds the engine host
make install    # or: make PREFIX=/usr/local install
```

`make` downloads FlashTeX's sources (a few hundred MB) and its Rust
dependencies, and takes a few minutes. `~/.local/bin` has to be on `PATH`,
also for Emacs.

The Emacs package installs with `package-vc`:

```elisp
(package-vc-install "https://github.com/vale981/flashtex.el")
```

with straight.el:

```elisp
(use-package flashtex
  :straight (:host github :repo "vale981/flashtex.el"))
```

or from the checkout, added to `load-path`, with `(require 'flashtex)`.

The programs also install from Emacs: when `flashtex-mode` cannot find
them, it offers to install them, as `M-x flashtex-install` does. That
downloads the prebuilt programs of the release matching the package version
(x86_64 and aarch64 Linux, built on Ubuntu 22.04, so glibc 2.35 or later),
checks their SHA-256 and unpacks them into `~/.emacs.d/flashtex/`
(`flashtex-install-directory`), where flashtex.el looks when the programs
are not on `PATH`. Only the viewer's Python modules and TeX Live are needed
then. Without a release for the version or architecture, or with a prefix
argument (`C-u M-x flashtex-install`), it builds them from source with the
Makefile instead, in a compilation buffer. Either way it first checks for
what it needs and names what is missing.

`test/distrobox.sh debian|arch|fedora` runs these installations (`METHOD=make`,
`build` or `download`) in a fresh [distrobox](https://distrobox.it)
container and checks that edits reach the viewer.

### With Nix

The repository is a Nix flake. It provides:

- `overlays.default`, with `flashtex-host` and `flashtex-viewer`;
- `lib.emacsPackage`, which builds `flashtex.el` with a given Emacs, so it
  is byte- and native-compiled against it.

With Home Manager, for example:

```nix
{ inputs, pkgs, ... }:
let
  flashtex = inputs.flashtex;
  system = pkgs.stdenv.hostPlatform.system;
in
{
  home.packages = [
    # The engine reads TeX files through the TeX Live it is built with.
    (flashtex.packages.${system}.flashtex-host.override {
      texlive = pkgs.texliveFull;
    })
    flashtex.packages.${system}.flashtex-viewer
  ];
  programs.emacs.extraPackages = epkgs: [ (flashtex.lib.emacsPackage epkgs) ];
}
```

## Usage

`M-x flashtex-mode` in a LaTeX buffer starts the preview and opens the
viewer. Other files of the same document (`\include`d chapters with
`TeX-master` set) join the running preview when they are opened, with
`flashtex-attach` on `hack-local-variables-hook`:

```elisp
(use-package flashtex
  :commands (flashtex-mode flashtex-attach)
  :hook (hack-local-variables . flashtex-attach))
```

| Command or key | What it does |
|---|---|
| `C-c C-v` (`flashtex-forward-search`) | Show the text at point in the viewer and highlight its line |
| Ctrl+click in the viewer | Go to the source of the text clicked |
| `M-x flashtex-viewer` | Open the viewer again after closing it |
| `M-x flashtex-preview-mode` | Show the buffer's formulas and figures typeset, in the buffer |
| `C-c C-x` (`flashtex-menu`) | A menu of the preview and its options with their current values: what the buffer shows typeset, the viewer's crop, the compile delay, external tools and the rest |
| `M-x flashtex-show-log` | Show the last compile's errors and warnings |
| `M-x flashtex-resync` | Copy the project again, where Emacs cannot watch it for changes |

The mode line shows ⚡, with the number of errors when the last compile had
some. The viewer's title shows the compile status.

Files that change on disk, such as a `.bib` file exported by Zotero or
saved from another buffer, reach the preview by themselves; build products
(`.aux`, `.log` and the like) are left out. The preview compiles in a
copy of the project and writes its own `.aux`, `.bbl` and `.log` files,
those of the latest compile, to `(flashtex-output-directory)`.

### The document in the buffer

`flashtex-preview-mode` shows parts of the buffer as the engine typesets
them, in place of their source. `flashtex-preview-kinds` says which, and
`C-c C-x` (`flashtex-menu`) shows which are on and switches each in a
buffer (`flashtex-preview-toggle` does the same without the menu):

- `formulas`: `$...$`, `\(...\)`, `\[...\]`, `$$...$$` and the
  environments `equation`, `align`, `gather`, `multline`, `flalign`,
  `alignat`, `eqnarray` and `displaymath`, starred or not;
- `figures`: the environments `figure`, `table`, `wrapfigure`,
  `sidewaysfigure` and `sidewaystable`, starred or not;
- `references`: `\ref`, `\eqref`, `\pageref`, `\autoref`, `\nameref`,
  `\cref`, `\Cref`, `\vref` and `\Vref`;
- `citations`: `\cite` and the commands whose names contain `cite`
  (`\citep`, `\textcite`, `\parencite`, ...);
- `text`: every other paragraph of the document's body, from blank line to
  blank line, so that the whole document reads typeset.

By default formulas and figures are shown. Each part shows its source
while point is in it, followed by its image, which follows the typing
(below the source, for a displayed formula, a figure or a paragraph), and
only its image again once point leaves it. The formulas in a paragraph
point is in stay typeset, except for the one point is in. The images follow the
edits as the viewer does: a part is drawn again when the engine sends its
page anew, in the colors of the default face and at the size of the
default font, so `text-scale-adjust`, a font change and a theme change
redraw them.

The images come from the display list, not from a separate LaTeX run: a
part is drawn exactly as it is typeset in the document, with its number,
fonts and macros, and a paragraph with its footnotes. `flashtex-viewer
--render`, started for the first buffer that turns the mode on, draws them
without a window. A paragraph that TeX broke across pages or columns is
stacked into one image. Glyphs of fonts the display list does not embed
(bitmap fonts) are left out of the images, and a part made of nothing else
keeps its source.

### The viewer

The viewer scrolls continuously through the document and takes its keys,
colors and recoloring from `~/.config/zathura/zathurarc`, then from its own
`~/.config/flashtex/viewerrc`, whose settings take precedence. Both files
use zathurarc's syntax; the viewer reads zathura's default keys, the `map`
and `unmap` lines (of normal mode), and the options `default-bg`,
`recolor`, `recolor-lightcolor`, `recolor-darkcolor`, `highlight-color`,
`highlight-active-color`, `highlight-transparency`, `inputbar-bg`,
`inputbar-fg`, `incremental-search`,
`adjust-open`, `page-padding`, `scroll-step` and `zoom-step`. It
understands the shortcut functions `navigate`, `goto`, `scroll`, `zoom`,
`adjust_window`, `recolor`, `focus_inputbar` (for `/` and `?` only),
`search`, `abort` and `quit`. For example, to keep zathura's settings but
give the preview other colors and keys:

```
# ~/.config/flashtex/viewerrc
set recolor true
set highlight-active-color "#ff8800"
map <C-s> focus_inputbar /
unmap c
```

`/` and `?` search the document forward and backward, as in zathura:
the hits are highlighted as you type (unless `incremental-search` is
`false`), `Return` closes the input bar, `n` and `N` go to the next and
previous hit, and `Esc` clears the highlights. The search ignores case and
wraps around the document.

`c` cycles the crop: none, the ink of all pages (`margins`), or the text
block alone (`body`), without running heads, page numbers and margin notes.
All pages are cut to the same box, so the text size stays the same while
scrolling.

### Telling the preview apart

The preview's copy of the project contains an empty `flashtex-preview.tex`,
which exists nowhere else. A document or package can test for it to typeset
something differently in the preview. This is worth doing for anything that
writes positions to the `.aux` file and needs another pass to settle (margin
comments drawn with `remember picture`, `zref-savepos`): every edit moves
them, so the engine has to run several passes per keystroke. For example, to
leave out review comments in the preview only:

```latex
\IfFileExists{flashtex-preview.tex}{\PassOptionsToPackage{final}{mycomments}}{}
\usepackage{mycomments}
```

### Options

| Option | Default | |
|---|---|---|
| `flashtex-preview-scale` | `1.0` | The size of the previews in the buffer: at 1, 10pt text is as large as the default font |
| `flashtex-preview-kinds` | `(formulas figures)` | What the buffer shows typeset: any of `formulas`, `figures`, `references`, `citations` and `text` |
| `flashtex-crop` | `off` | The viewer's crop when it opens: `off`, `margins` or `body` |
| `flashtex-follow-edits` | `t` | Keep the text at point in view while typing |
| `flashtex-tikz-externalize` | `nil` | Let `\tikzexternalize` run. It needs shell escape, which the preview does not allow, so by default TikZ pictures are typeset in place |
| `flashtex-external-tools` | `"auto"` | Run bibtex, biber and makeindex when the document needs them |
| `flashtex-delay` | `0` | Seconds to wait after a change before compiling |
| `flashtex-excluded-directories` | `.git` and others | Directories left out of the project copy |
| `flashtex-host-program`, `flashtex-viewer-program` | | The executables |

`*flashtex-stats*` logs one line per compile: the time from the keystroke
to the edited page on screen, the viewer's drawing time, the engine's time,
and where the engine restarted and converged.

## The engine patches

`patches/flashtex-older-rust.patch` replaces a Rust library function that is
only stable in recent Rust releases (`isolate_lowest_one`) with the
equivalent `x & x.wrapping_neg()`, so distribution Rust packages can build
the engine.

`patches/flashtex-math-sources.patch` gives the glyphs of a formula the
source position of the symbol they were made from. The engine records,
for every node it allocates, where it is reading; a formula's glyphs are
only made once the whole formula has been read, so all of them pointed to
its end (`$`, `\]`, `\end{equation}`): Ctrl+click on a symbol went to the
formula's last line, and forward search from the other lines of a
multi-line equation found nothing. The patch has the nodes made from each
noad take the position of that noad, as words that the hyphenator rebuilds
take their first letter's. It changes no output.

`patches/flashtex-unsourced.patch` gives the material that has no place
in the source, such as the running heads and page numbers that the output
routine makes, no source position in the display list. It used to take
the position of the text drawn before it, so a page number belonged to
the paragraph above it, in the previews in the buffer, and Ctrl+click on it
went to that paragraph's line. A ligature's character, which pdfTeX ships
from a scratch node, keeps the ligature's position.

`patches/flashtex-convergence.patch` lets more edits converge: the engine
stops once its state matches the previous run's, instead of re-typesetting
the rest of the document.

- Scratch variables that pdfTeX sets before every use held stale values
  that the convergence test compared: character protrusion's
  (`last_leftmost_char`, `last_rightmost_char`, `hlist_stack`) and the
  glue pointer `g` of page output. The patch leaves them out of the
  comparison. This part changes no output and is meant to go upstream.
- An image that is read but not written yet (a figure in a float that has
  not been placed) made every later state differ. The patch compares such
  images by their entries and their files' content hashes, as a restored
  checkpoint already treats them. This changes no output.
- Font expansion creates a font instance for each expansion ratio when a
  line first needs it, so an edit that changes a line's ratio changed the
  fonts of the rest of the document. The patch creates all ratios of a
  font when microtype sets it up, initializes them together with the font
  for PDF output, and merges the sets of characters each instance has used
  instead of requiring them to grow. The PDF looks the same, but its font
  numbering differs from pdfTeX's, and it may embed a few glyphs it no
  longer draws. It is then no longer byte-identical to a scratch compile,
  which FlashTeX's own tests require. That is why this part is not
  upstream.

## Recording demos

`emacs -Q -l demo/demo.el` opens a copy of `demo/demo.tex` with a live
preview, and `M-x flashtex-demo` plays a scene for a screen recorder:
typing, forward search, formulas, figures, the whole document,
references and citations, and text scaling. Each scene starts from the
demo document, names itself in the header line and types through the
command loop as a person would. The viewer's own keys (search, Ctrl+click)
are not scripted.

## Limitations

- pdfLaTeX only. FlashTeX's XeTeX host is not packaged here.
- Shell escape is off in the preview.
- amsmath's `align`, `gather`, `multline` and their kin read their body as
  a macro argument before typesetting it, so their glyphs point to the
  line of `\end{align}`, as with SyncTeX. Math typed directly in the file
  (`$...$`, `\[...\]`, `equation`) maps symbol by symbol; the argument of
  a macro such as `\frac{a}{b}` maps to the end of the macro call.
- Some documents still fail to converge on some edits: an edit then
  re-typesets every later page. The edited page still arrives first.
- Linux only so far.

## Acknowledgements

- [TeXpresso](https://github.com/let-def/texpresso) by Frédéric Bour, the
  incremental TeX preview this package grew out of.
- [Doppio TeXPresso](https://github.com/PhotonYan/Doppio-TeXPresso), the VS
  Code extension (itself based on Dominik Peters's
  [TeXpresso extension](https://github.com/DominikPeters/texpresso-vscode))
  that showed how to drive FlashTeX's engine host as a live preview, and
  started this project.
- [FlashTeX](https://github.com/flash-tex/flashtex), whose engine does the
  typesetting, and whose documented display-list protocol made a client in
  Emacs possible.

This package, including the viewer and the engine patch, was developed with
[Claude](https://claude.ai), an AI model by Anthropic, in Claude Code.

## License

GPL-3.0-or-later. FlashTeX's engine, which the patch in `patches/` modifies,
is GPL-2.0-or-later.
