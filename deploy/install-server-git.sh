#!/bin/sh
set -eu

version=2.55.1
sha256=7bc345dba23c9089fa71bcf4e793d13d204fdc99b96abc118b3a29c18159eb16
archive=git-$version.tar.xz
prefix=/opt/moonhub-git

case "$1" in
  download)
    curl -fsSL --proto '=https' --retry 3 -o "$archive" "https://www.kernel.org/pub/software/scm/git/$archive"
    echo "$sha256  $archive" | sha256sum -c -
    ;;
  install)
    echo "$sha256  $archive" | sha256sum -c -
    tar -xf "$archive"
    cd "git-$version"
    make -j2 prefix="$prefix" sysconfdir=/etc INSTALL_STRIP=-s NO_INSTALL_HARDLINKS=1 \
      NO_RUST=1 NO_GETTEXT=1 NO_TCLTK=1 USE_LIBPCRE2=1 install
    install -Dm644 COPYING "$prefix/share/doc/git/COPYING"
    ;;
  activate)
    for cmd in git git-shell git-upload-pack git-upload-archive git-receive-pack; do
      test -x "$prefix/bin/$cmd"
      ln -sf "$prefix/bin/$cmd" "/usr/bin/$cmd"
    done
    test "$(git --version)" = "git version $version"
    test "$(/usr/bin/git --exec-path)" = "$prefix/libexec/git-core"
    test -x "$prefix/libexec/git-core/git-remote-https"
    for exe in "$prefix/bin/git" "$prefix/bin/git-shell" "$prefix/libexec/git-core/git-remote-https"; do
      libs=$(ldd "$exe")
      case "$libs" in *'not found'*) echo "$libs" >&2; exit 1;; esac
    done
    git lfs version
    dir=$(mktemp -d)
    trap 'rm -rf "$dir"' EXIT
    git init -q -b main "$dir"
    cd "$dir"
    cmp .git/hooks/pre-commit.sample "$prefix/share/git-core/templates/hooks/pre-commit.sample"
    echo test >file
    git add file
    git -c user.name=Test -c user.email=test@example.invalid commit -qm test
    git lfs ls-files --json HEAD >/dev/null
    git grep -P '^test$' HEAD -- file
    tree=$(git merge-tree --write-tree --merge-base=HEAD HEAD HEAD)
    test "$tree" = "$(git rev-parse 'HEAD^{tree}')"
    ;;
  *) exit 2 ;;
esac
