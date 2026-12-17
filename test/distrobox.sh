#!/bin/sh
# Install flashtex.el's programs without Nix in a fresh distrobox and run
# test/e2e.el there, headless.
#
#   test/distrobox.sh debian|arch|fedora [WORKDIR]
#
# METHOD=make (the default) installs with `make install`, METHOD=emacs with
# `flashtex-install` from Emacs (test/install.el).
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

case $distro in
  debian)
    image=docker.io/library/debian:trixie
    install="sudo apt-get update -q && sudo DEBIAN_FRONTEND=noninteractive apt-get install -qy --no-install-recommends \
      git ca-certificates build-essential rustup emacs-nox texlive-latex-recommended texlive-latex-extra \
      texlive-fonts-recommended python3 python3-gi gir1.2-gtk-4.0 python3-fitz weston \
      && rustup toolchain install stable --profile minimal && rustup default stable" ;;
  arch)
    image=docker.io/library/archlinux:latest
    install="sudo pacman -Syu --noconfirm --needed git base-devel rust emacs-nox texlive-basic texlive-latex \
      texlive-latexrecommended texlive-latexextra texlive-fontsrecommended python python-gobject gtk4 \
      python-pymupdf weston" ;;
  fedora)
    image=registry.fedoraproject.org/fedora:latest
    install="sudo dnf install -qy git gcc gcc-c++ make cargo emacs-nox texlive-scheme-medium python3 \
      python3-gobject gtk4 python3-pymupdf weston" ;;
  *) echo "unknown distribution: $distro" >&2; exit 2 ;;
esac

name=flashtex-test-$distro
distrobox rm --force "$name" >/dev/null 2>&1 || true
distrobox create --yes --name "$name" --image "$image" --home "$home"
# (env -i: nothing of the host's session, such as its Wayland display, leaks in)
distrobox enter --clean-path "$name" -- env -i HOME="$home" PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin TERM=dumb sh -euc "
  $install
  cd '$repo'
  if [ $method = emacs ]; then
    emacs --batch -l test/install.el
  else
    make BUILD='$work/build-$distro' PREFIX=\$HOME/.local install
    export PATH=\$HOME/.local/bin:\$PATH
  fi
  export XDG_RUNTIME_DIR=\$(mktemp -d)
  weston --backend=headless --socket=wl-e2e >/dev/null 2>&1 &
  sleep 2
  WAYLAND_DISPLAY=wl-e2e GSK_RENDERER=cairo emacs --batch -l test/e2e.el
"
