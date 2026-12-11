#!/system/bin/sh

export HOME=/data/local/orbitx
export ORBITX_DATA_DIR=/data/local/orbitx/.orbitx

exec /data/local/orbitx/orbitx "$@"
