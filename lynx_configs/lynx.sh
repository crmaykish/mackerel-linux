#!/bin/sh
# Start Lynx with the lynx.cfg installed next to it, wherever the card is mounted
prefix="${0%/*}/../.."
export LYNX_CFG="$prefix/etc/lynx.cfg"
exec "$prefix/usr/libexec/lynx" "$@"
