# Go Implementation of [WireGuard](https://www.wireguard.com/)

This is an implementation of WireGuard in Go.
```base
cd ~/wireguard-go
sudo pkill orbitx
sudo ip link delete wg0 2>/dev/null || true
rm -f ~/.orbitx/orbitx_keys.json

bash build.orbitx.sh
source ./orbitx.config.sh
sudo -E ./orbitx -m server
```

### Internet monitor and automatic restart

`orbitx-monitor` checks internet reachability and manages the OrbitX CLI
process. It starts OrbitX after a successful probe, stops it after two
consecutive failed checks, and starts it again when a probe succeeds. By
default it concurrently requests HTTP connectivity-check URLs from Google and
Cloudflare and requires an HTTP 204 response from any one. Literal-IP TCP
and dual-stack Google/Cloudflare TCP fallbacks are included for networks where
those checks or IPv4 are unavailable.

On Linux, build both executables with `bash build.orbitx.sh`. The monitor
sources `orbitx.config.sh` (and, if present, `orbitx.local.config.sh`) before
launching OrbitX with `sudo -E`. Run it with the VPN mode after `--`:

```bash
./orbitx-monitor -binary ./orbitx -- -m server
```

The monitor runs in the foreground so a service manager can keep it alive.
The host user must be allowed to run `sudo -E ./orbitx` without an interactive
password prompt. Configure the monitor as a system service (for example,
systemd) to start it at boot.
Use `-interval`, `-timeout`, `-failure-threshold`, and `-probes` to adjust
checks; `-probes` accepts comma-separated HTTP/HTTPS URLs or TCP `host:port`
endpoints.

For a rooted Android 4.4 ARMv7 device, run
`.\build.android-cli.ps1` from PowerShell. It creates `orbitx-armv7` and a
pure-Go Linux ARMv7 `orbitx-monitor-armv7` in `..\build\android-cli`. Copy both
and the OrbitX config files to the device:

```powershell
adb push ..\build\android-cli\orbitx-armv7 /data/local/tmp/orbitx-armv7
adb push ..\build\android-cli\orbitx-monitor-armv7 /data/local/tmp/orbitx-monitor-armv7
adb push .\orbitx.config.sh /data/local/tmp/orbitx.adb.config.sh
adb push .\orbitx.local.config.sh /data/local/tmp/orbitx.adb.local.config.sh
```

Then run the monitor as root with the CLI arguments:

```sh
su
cd /data/local/tmp
chmod 755 orbitx-armv7 orbitx-monitor-armv7
nohup ./orbitx-monitor-armv7 \
  -binary ./orbitx-armv7 \
  -config ./orbitx.adb.config.sh \
  -local-config ./orbitx.adb.local.config.sh \
  -sudo-command "" \
  -- -m server \
  >>/data/local/tmp/orbitx-monitor.log 2>&1 </dev/null &
```

Keep the monitor running (or arrange for your rooted device's boot mechanism
to launch it after networking is initialized). The Android CLI requires root
and `/dev/net/tun`; the supervisor does not replace those requirements. The
headless APK's `VpnService` is a separate implementation and is not controlled
by this CLI monitor.

On the UFI Android 4.4.4 dongle, `orbitx-monitor-init.sh` runs the monitor in a
root service loop and retries it five seconds after it exits. It truncates
`orbitx-monitor.log` on startup, suppresses other output, and keeps only
`command run success` when OrbitX starts. The monitor itself sources both
config files before launching OrbitX; `-sudo-command ""`
avoids requiring `sudo` because Android's boot hook runs as root. To install
the helper, place the binaries, `orbitx-run.sh`, config files, and init script in
`/data/local/orbitx` with root ownership. `orbitx-run.sh` sets the data
directory after the config files are sourced, keeping runtime state in
`/data/local/orbitx/.orbitx` regardless of config overrides and avoiding
writable system storage.
Keep the directory mode `700`, the executables mode `755`, and the config
files mode `600`; `/data/local/tmp` is writable by the ADB shell user and
should not hold root-executed files.

As root, back up `/system/etc/install-recovery.sh`, remount `/system` read-write,
append a background launch of `/data/local/orbitx/orbitx-monitor-init.sh` to
that existing hook, then remount `/system` read-only. Preserve the existing
hook contents; it may already start other boot services. The init hook is a
firmware-specific boot mechanism and should be verified after reboot.

`server` mode enables IPv4 forwarding and narrowly scoped NAT by default so
the paired client can use the server as an Internet gateway. The host needs
root privileges, an IPv4 uplink, and a supported firewall tool. OrbitX tries
`iptables`, `iptables-nft`, `iptables-legacy`, then native `nft` rules. Use `-r`
to disable forwarding and advertise P2P-only capability:

```bash
sudo -E ./orbitx -m server -r
```

The client uses P2P-only routing. In OrbitX Android, select **Internet through
peer** to route IPv4 traffic through a peer that advertises gateway capability.
The app remains excluded from its own VPN so STUN endpoint discovery uses the
underlying network. The request fails explicitly when the paired peer is not
an enabled gateway.

Forwarding rules are scoped to the peer tunnel address. iptables rules use
OrbitX-owned chains; nftables rules use an OrbitX-owned table. On normal
shutdown, the CLI removes its rules and restores the previous
`/proc/sys/net/ipv4/ip_forward` value. Gateway mode fails rather than silently
running without forwarding if the required privileges or tools are unavailable.
## Usage

Most Linux kernel WireGuard users are used to adding an interface with `ip link add wg0 type wireguard`. With wireguard-go, instead simply run:

```
$ wireguard-go wg0
```

This will create an interface and fork into the background. To remove the interface, use the usual `ip link del wg0`, or if your system does not support removing interfaces directly, you may instead remove the control socket via `rm -f /var/run/wireguard/wg0.sock`, which will result in wireguard-go shutting down.

To run wireguard-go without forking to the background, pass `-f` or `--foreground`:

```
$ wireguard-go -f wg0
```

When an interface is running, you may use [`wg(8)`](https://git.zx2c4.com/wireguard-tools/about/src/man/wg.8) to configure it, as well as the usual `ip(8)` and `ifconfig(8)` commands.

To run with more logging you may set the environment variable `LOG_LEVEL=debug`.

## Platforms

### Linux

This will run on Linux; however you should instead use the kernel module, which is faster and better integrated into the OS. See the [installation page](https://www.wireguard.com/install/) for instructions.

### macOS

This runs on macOS using the utun driver. It does not yet support sticky sockets, and won't support fwmarks because of Darwin limitations. Since the utun driver cannot have arbitrary interface names, you must either use `utun[0-9]+` for an explicit interface name or `utun` to have the kernel select one for you. If you choose `utun` as the interface name, and the environment variable `WG_TUN_NAME_FILE` is defined, then the actual name of the interface chosen by the kernel is written to the file specified by that variable.

### Windows

This runs on Windows, but you should instead use it from the more [fully featured Windows app](https://git.zx2c4.com/wireguard-windows/about/), which uses this as a module.

### FreeBSD

This will run on FreeBSD. It does not yet support sticky sockets. Fwmark is mapped to `SO_USER_COOKIE`.

### OpenBSD

This will run on OpenBSD. It does not yet support sticky sockets. Fwmark is mapped to `SO_RTABLE`. Since the tun driver cannot have arbitrary interface names, you must either use `tun[0-9]+` for an explicit interface name or `tun` to have the program select one for you. If you choose `tun` as the interface name, and the environment variable `WG_TUN_NAME_FILE` is defined, then the actual name of the interface chosen by the kernel is written to the file specified by that variable.

## Building

This requires an installation of the latest version of [Go](https://go.dev/).

```
$ git clone https://git.zx2c4.com/wireguard-go
$ cd wireguard-go
$ make
```

## License

    Copyright (C) 2017-2025 WireGuard LLC. All Rights Reserved.
    
    Permission is hereby granted, free of charge, to any person obtaining a copy of
    this software and associated documentation files (the "Software"), to deal in
    the Software without restriction, including without limitation the rights to
    use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies
    of the Software, and to permit persons to whom the Software is furnished to do
    so, subject to the following conditions:
    
    The above copyright notice and this permission notice shall be included in all
    copies or substantial portions of the Software.
    
    THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
    IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
    FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
    AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
    LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
    OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
    SOFTWARE.
