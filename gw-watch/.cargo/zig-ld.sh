#!/bin/sh
# lld from zig (rustup's rust-lld on this Mac cannot find its libLLVM.dylib).
# rustc passes "-flavor gnu" (rust-lld syntax); zig's ld.lld is already the gnu flavor.
[ "$1" = -flavor ] && shift 2
exec zig ld.lld "$@"
