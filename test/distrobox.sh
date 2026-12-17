#!/bin/sh
# Install flashtex.el's programs without Nix in a fresh distrobox and run
# test/e2e.el there, headless.
#
#   test/distrobox.sh debian|arch|fedora [WORKDIR]
#
# METHOD=make (the default) installs with `make install`; METHOD=build
# builds and installs with `flashtex-install` from Emacs; METHOD=download
# installs the release at FLASHTEX_RELEASE_URL (default: the package's)
# with `flashtex-install` (test/install.el).
#
# The container gets its own home directory under WORKDIR (default: a new
# temporary directory), so nothing is installed into yours.
set -eu
distro=$1
method=${METHOD:-make}
repo=$(cd "$(dirname "$0")/.." && pwd)
work=${2:-$(mktemp -d)}
home=$work/home-$distro-$method
mkdir -p "$home"

# Each distribution's packages: what running the preview needs, and what
# building the engine needs too (not installed for METHOD=download).
case $distro in
  debian)
    image=docker.io/library/debian:trixie
    runtime="emacs-nox texlive-latex-recommended texlive-latex-extra texlive-fonts-recommended \
      python3 python3-gi gir1.2-gtk-4.0 python3-fitz weston ca-certificates"
    build="git build-essential rustup"
    installer="sudo apt-get update -q && sudo DEBIAN_FRONTEND=noninteractive apt-get install -qy --no-install-recommends"
    after_build="rustup toolchain install stable --profile minimal && rustup default stable" ;;
  arch)
    image=docker.io/library/archlinux:latest
    runtime="emacs-nox texlive-basic texlive-latex texlive-latexrecommended texlive-latexextra \
      texlive-fontsrecommended python python-gobject gtk4 python-pymupdf weston"
    build="git base-devel rust"
    installer="sudo pacman -Syu --noconfirm --needed"
    after_build=true ;;
  fedora)
    image=registry.fedoraproject.org/fedora:latest
    runtime="emacs-nox texlive-scheme-medium python3 python3-gobject gtk4 python3-pymupdf weston"
    build="git gcc gcc-c++ make cargo"
    installer="sudo dnf install -qy"
    after_build=true ;;
  *) echo "unknown distribution: $distro" >&2; exit 2 ;;
esac
if [ "$method" = download ]; then build=; after_build=true; fi
setup="$installer $runtime $build && $after_build"

name=flashtex-test-$distro
distrobox rm --force "$name" >/dev/null 2>&1 || true
distrobox create --yes --name "$name" --image "$image" --home "$home"
# (env -i: nothing of the host's session, such as its Wayland display, leaks in)
distrobox enter --clean-path "$name" -- env -i HOME="$home" PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin TERM=dumb sh -euc "
  $setup
  cd '$repo'
  if [ $method = build ]; then
    FLASHTEX_INSTALL=build emacs --batch -l test/install.el
  elif [ $method = download ]; then
    FLASHTEX_RELEASE_URL='${FLASHTEX_RELEASE_URL:-}' emacs --batch -l test/install.el
  else
    make BUILD='$work/build-$distro' PREFIX=\$HOME/.local install
    export PATH=\$HOME/.local/bin:\$PATH
  fi
  export XDG_RUNTIME_DIR=\$(mktemp -d)
  weston --backend=headless --socket=wl-e2e >/dev/null 2>&1 &
  sleep 2
  WAYLAND_DISPLAY=wl-e2e GSK_RENDERER=cairo emacs --batch -l test/e2e.el
"
