#!/usr/bin/env bash
# Check the Ubuntu VM's workflow-tool baseline as the unprivileged job user.
set -Eeuo pipefail

for tool in \
  node npm npx bash curl wget git git-lfs gh \
  ssh sshd scp sftp ssh-agent ssh-add ssh-keygen ssh-keyscan openssl rsync jq tini \
  gcc g++ make clang clang++ clang-format clang-tidy ld.lld llvm-ar cmake ninja meson \
  pkg-config autoconf automake autoreconf libtool libtoolize bison flex ccache \
  python python3 pip3 zip unzip tar gzip bzip2 xz zstd xxd file patch diff \
  find ps setsid rg sudo iptables ip kmod gosu lsmod modprobe; do
  command -v "$tool" >/dev/null || { printf 'Missing Ubuntu VM tool: %s\n' "$tool" >&2; exit 1; }
done

test "$(id -u)" = 10001
sudo -n true
test "$(printf 4d6f6f6e487562 | xxd -r -p)" = MoonHub
test "$(jq -n 42)" = 42
libraries="$(ldconfig -p)"
for library in libnspr4.so libnss3.so libnssutil3.so libsmime3.so libasound.so.2; do
  grep -Fq "$library " <<< "$libraries" || { printf 'Missing Ubuntu VM library: %s\n' "$library" >&2; exit 1; }
done
node --version
/opt/actions/node20/bin/node --version
npm --version
npx --version
git lfs version
gh --version
ssh -V
clang-format --version
clang-tidy --version
ld.lld --version
llvm-ar --version
meson --version
ccache --version
pkg-config --exists openssl zlib python3 alsa
pkg-config --exists gtk+-3.0 x11

work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
mkdir -p "$work/home" "$work/npm-cache"
export HOME="$work/home" npm_config_cache="$work/npm-cache"
cd "$work"
cat > hello.c <<'C'
#include <openssl/ssl.h>
#include <zlib.h>
#include <stdio.h>
int main(void) { puts(OPENSSL_VERSION_TEXT); return zlibVersion() ? 0 : 1; }
C
cat > hello.cpp <<'CPP'
#include <iostream>
#include <vector>
int main() { std::vector<int> values{42}; std::cout << values.at(0) << '\n'; }
CPP
cat > gtk-probe.c <<'C'
#include <gtk/gtk.h>
#include <X11/Xlib.h>
int main(void) { return GTK_MAJOR_VERSION > 0 && sizeof(Display *) > 0 ? 0 : 1; }
C
read -r -a gtk_flags <<< "$(pkg-config --cflags --libs gtk+-3.0 x11)"
cc -Wall -Wextra -Werror gtk-probe.c "${gtk_flags[@]}" -o gtk-probe
for compiler in gcc clang; do
  "$compiler" -Wall -Wextra -Werror hello.c -lssl -lcrypto -lz -o "hello-$compiler"
  "./hello-$compiler" >/dev/null
done
for compiler in g++ clang++; do
  "$compiler" -std=c++17 -Wall -Wextra -Werror hello.cpp -o "hello-$compiler"
  test "$("./hello-$compiler")" = 42
done
cat > CMakeLists.txt <<'CMAKE'
cmake_minimum_required(VERSION 3.20)
project(moonhub_runner_tools LANGUAGES C CXX)
add_executable(probe hello.cpp)
CMAKE
cmake -S . -B build -G Ninja -DCMAKE_C_COMPILER=clang -DCMAKE_CXX_COMPILER=clang++
cmake --build build
test "$(./build/probe)" = 42
python3 -m venv venv
venv/bin/python -m pip --version
venv/bin/python -c 'import ssl, sys; assert sys.prefix != sys.base_prefix'

mkdir -p npm-probe/tool
cd npm-probe
cat > package.json <<'JSON'
{"name":"moonhub-runner-npm-probe","version":"1.0.0","private":true,"scripts":{"test":"node -e \"require('node:assert/strict').equal(require('tool'),42)\""},"dependencies":{"tool":"file:tool"}}
JSON
cat > tool/package.json <<'JSON'
{"name":"tool","version":"1.0.0","main":"index.js","bin":{"runner-tool":"cli.js"}}
JSON
printf 'module.exports = 42;\n' > tool/index.js
printf '#!/usr/bin/env node\nconsole.log("npx-ok");\n' > tool/cli.js
chmod +x tool/cli.js
npm --version
test "$(npm config get cache)" = "$work/npm-cache"
npm install --package-lock-only --offline --ignore-scripts --no-audit --no-fund
npm ci --offline --ignore-scripts --no-audit --no-fund
npm test
test "$(npx --no-install runner-tool)" = npx-ok
cd "$work"
ssh -G -T example.invalid > ssh-config
ssh-keygen -q -t ed25519 -N '' -f id_ed25519
mkdir copied
printf '{"ready":true}\n' > data.json
rsync -a data.json copied/
cmp data.json copied/data.json
zip -q data.zip data.json
unzip -p data.zip data.json | cmp - data.json
for compressor in gzip bzip2 xz zstd; do
  "$compressor" -c data.json > compressed
  "$compressor" -dc compressed | cmp - data.json
done
printf 'LINUX_VM_TOOLS_OK\n'
