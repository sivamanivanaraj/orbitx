#!/system/bin/sh

export HOME=/data/local/orbitx
export ORBITX_DATA_DIR=/data/local/orbitx/.orbitx

while true; do
	if ! mkdir -p "$ORBITX_DATA_DIR"; then
		echo "orbitx-monitor-init: cannot create $ORBITX_DATA_DIR"
		sleep 5
		continue
	fi
	chmod 700 "$ORBITX_DATA_DIR"

	/data/local/orbitx/orbitx-monitor \
		-binary /data/local/orbitx/orbitx-run.sh \
		-config /data/local/orbitx/orbitx.config.sh \
		-local-config /data/local/orbitx/orbitx.local.config.sh \
		-shell /system/bin/sh \
		-sudo-command "" \
		-- -m server
	sleep 5
done
