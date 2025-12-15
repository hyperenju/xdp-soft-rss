#!/usr/bin/env sh
set -euo pipefail

GOARCH="$(go env GOARCH)"
TARGET_ARCH=""
HOST_DEFS=""
INCLUDES=""

if command -v ccache >/dev/null 2>&1; then
	CCACHE_DIR="${CCACHE_DIR:-$PWD/.ccache}"
	CCACHE_TEMPDIR="${CCACHE_TEMPDIR:-$PWD/.ccache-tmp}"
	export CCACHE_DIR CCACHE_TEMPDIR
	mkdir -p "$CCACHE_DIR" "$CCACHE_TEMPDIR"
fi

case "$GOARCH" in
	amd64)
		TARGET_ARCH="x86"
		HOST_DEFS="-D__x86_64__ -D__LP64__"
		;;
	386)
		TARGET_ARCH="x86"
		HOST_DEFS="-D__i386__"
		;;
	arm64)
		TARGET_ARCH="arm64"
		HOST_DEFS="-D__aarch64__"
		;;
	arm)
		TARGET_ARCH="arm"
		HOST_DEFS="-D__arm__"
		;;
	riscv64)
		TARGET_ARCH="riscv"
		HOST_DEFS="-D__riscv -D__riscv_xlen=64"
		;;
	ppc64le)
		TARGET_ARCH="powerpc"
		HOST_DEFS="-D__powerpc64__ -D__LITTLE_ENDIAN__"
		;;
	s390x)
		TARGET_ARCH="s390"
		HOST_DEFS="-D__s390x__"
		;;
	loong64)
		TARGET_ARCH="loongarch"
		HOST_DEFS="-D__loongarch__"
		;;
	mips|mipsle|mips64|mips64le)
		TARGET_ARCH="mips"
		HOST_DEFS="-D__mips__"
		;;
	*) echo "Unsupported GOARCH for BPF: $GOARCH" >&2; exit 1 ;;
esac

MULTIARCH=""
if command -v cc >/dev/null 2>&1; then
	MULTIARCH="$(cc -print-multiarch 2>/dev/null || true)"
fi

if [ -n "$MULTIARCH" ] && [ -d "/usr/include/$MULTIARCH" ]; then
	INCLUDES="$INCLUDES -I/usr/include/$MULTIARCH"
fi

if [ -d "/usr/include" ]; then
	INCLUDES="$INCLUDES -I/usr/include"
fi

CFLAGS="$INCLUDES $HOST_DEFS -D__TARGET_ARCH_${TARGET_ARCH} ${SOFT_RSS_BPF_CFLAGS:-}"

go tool bpf2go -tags linux -cflags "$CFLAGS" xdp_soft_rss xdp_soft_rss.c
