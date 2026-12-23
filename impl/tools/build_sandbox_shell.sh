#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 TangkunNull https://github.com/TangkunNull/dsh-android
# AGPL-3.0：可商用，但衍生必须开源；闭源商用需取得授权，见 COMMERCIAL.md。

# 交叉编译 Linux 沙箱的 shell 启动垫片，并从同一份 .c 产出一个 host 对照二进制。
#
#   impl/android/runtime/src/main/cpp/sandbox_shell.c
#     -> impl/android/runtime/src/main/jniLibs/arm64-v8a/libdsh-sandbox-shell.so (bionic, 进 APK)
#     -> impl/.artifacts/sandbox-shell-host                                    (glibc, 本机参数断言用)
#
# 产物是 PIE 可执行文件（不是共享库），名字必须是 lib*.so：Android 只允许从
# nativeLibraryDir exec 这个命名的文件，而 dataDir 挂 noexec。
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
impl=$(cd "$here/.." && pwd)

src="$impl/android/runtime/src/main/cpp/sandbox_shell.c"
jni_dir="$impl/android/runtime/src/main/jniLibs/arm64-v8a"
out_so="$jni_dir/libdsh-sandbox-shell.so"
art_dir="$impl/.artifacts"
out_host="$art_dir/sandbox-shell-host"

NDK_ROOT=${ANDROID_NDK_ROOT:-/root/android-ndk/android-ndk-r27c}
TOOLCHAIN="$NDK_ROOT/toolchains/llvm/prebuilt/linux-x86_64"
CC_ANDROID="$TOOLCHAIN/bin/aarch64-linux-android24-clang"
HOST_CC=${HOST_CC:-cc}

CFLAGS=(-O2 -Wall -Wextra -Werror -std=c11)
LDFLAGS_ANDROID=(-fPIE -pie -Wl,-z,max-page-size=16384)

die() { echo "错误：$*" >&2; exit 1; }

[ -f "$src" ] || die "找不到源文件 $src"
[ -x "$CC_ANDROID" ] || die "找不到 NDK 交叉编译器 $CC_ANDROID
  请设置 ANDROID_NDK_ROOT 指向 NDK r27c（或任何带 aarch64-linux-android24-clang 的 NDK），
  例如：ANDROID_NDK_ROOT=/opt/android-ndk ./build_sandbox_shell.sh"
command -v "$HOST_CC" >/dev/null 2>&1 || die "找不到 host 编译器 $HOST_CC（可用 HOST_CC 覆盖）"
command -v file >/dev/null 2>&1 || echo "警告：没有 file 命令，下面跳过 ELF 类型自证" >&2

mkdir -p "$jni_dir" "$art_dir"

build_android() {
  local tmp
  tmp=$(mktemp "$jni_dir/.sandbox-shell.XXXXXX")
  echo "== arm64-v8a (bionic)：$out_so"
  "$CC_ANDROID" "${CFLAGS[@]}" "${LDFLAGS_ANDROID[@]}" "$src" -o "$tmp" || { rm -f "$tmp"; return 1; }
  chmod 0755 "$tmp"
  mv -f "$tmp" "$out_so"
}

build_host() {
  local tmp
  tmp=$(mktemp "$art_dir/.sandbox-shell-host.XXXXXX")
  echo "== host (glibc)：$out_host"
  "$HOST_CC" "${CFLAGS[@]}" "$src" -o "$tmp" || { rm -f "$tmp"; return 1; }
  chmod 0755 "$tmp"
  mv -f "$tmp" "$out_host"
}

build_android
build_host

echo
for f in "$out_so" "$out_host"; do
  if command -v file >/dev/null 2>&1; then
    printf '%s\n' "$(file -b "$f")" | sed "s|^|  类型  |"
  fi
  ls -l "$f" | awk '{ printf "  大小  %s  %s\n", $5, $9 }'
done
[ -s "$out_so" ] || die "产物为空：$out_so"
[ -s "$out_host" ] || die "产物为空：$out_host"

if command -v readelf >/dev/null 2>&1; then
  aligns=$(readelf -lW "$out_so" | awk '/LOAD/ {print $NF}' | sort -u | tr '\n' ' ')
  echo "  LOAD 对齐 $out_so: $aligns"
  case "$aligns" in
    *0x4000*) ;;
    *) die "arm64 产物不是 16 KB 页对齐（$aligns）" ;;
  esac
fi
echo "== 完成"
