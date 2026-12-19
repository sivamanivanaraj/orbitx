package headless

import _ "embed"

// WifiOnScript holds the embedded pkgs/headless-android/wifi-on.sh helper.
//
//go:embed wifi-on.sh
var WifiOnScript []byte
