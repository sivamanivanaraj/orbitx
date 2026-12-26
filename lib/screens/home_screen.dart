import 'dart:async';
import 'dart:io';

import 'package:aran/components/animations/custom_pageview.dart';
import 'package:aran/components/animations/tiles.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:aran/helper/frp_config.dart';
import 'package:aran/ipc/IPC_helper.dart';
import 'package:aran/ipc/ghost_ipc.dart';
import 'package:aran/models/input_item.dart';
import 'package:aran/models/proxies_model.dart';
import 'package:aran/screens/installed_apps_screen.dart';
import 'package:aran/screens/call_screen.dart';
import 'package:aran/screens/settings_screen.dart';
import 'package:aran/screens/terminal_screen.dart';
import 'package:aran/screens/webview.page.dart';
import 'package:aran/services/action_service.dart';
import 'package:aran/services/device_lock_service.dart';
import 'package:aran/services/frp_service.dart';
import 'package:aran/services/installed_apps_service.dart';
import 'package:aran/services/socket_service.dart';
import 'package:aran/utils/tcp_utils.dart';
import 'package:aran/vpn_controller.dart';
import 'package:aran/widgets/vpn_logs_page.dart';
import 'package:aran/widgets/add_item_bottom_sheet.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

class MyHomePage extends StatefulWidget {
  const MyHomePage({super.key, required this.title});

  final String title;

  @override
  State<MyHomePage> createState() => _MyHomePageState();
}

class _MyHomePageState extends State<MyHomePage> with WidgetsBindingObserver {
  VpnController controller = VpnController();
  StreamSubscription<Uint8List>? _subs;
  StreamSubscription<Map<String, dynamic>>? _vpnStatusSub;
  StreamSubscription<Map<String, dynamic>>? _deviceLockSub;
  StreamSubscription<String>? _vpnLogSub;
  StreamSubscription<GipPacket>? _callSignalSub;
  Future<void> _callSignalLifecycleTransition = Future<void>.value();
  final PageController _vpnDetailsPageController = PageController();
  final ScrollController _vpnLogScrollController = ScrollController();
  final ValueNotifier<List<String>> _vpnLogs = ValueNotifier([]);
  static const int _maxVpnLogLines = 600;
  String? tunnelPeerIp;
  int? tunnelPeerPort;
  bool tunnelConnected = false;
  bool vpnEnabled = false;
  bool vpnTransitioning = false;
  bool _internetModeEnabled = false;
  bool _cobraApiAvailable = !Platform.isAndroid;
  int _currentHomePage = 0;
  bool _callScreenOpen = false;
  bool _callScreenReady = false;
  final List<GipPacket> _pendingCallSignals = [];
  final PageController pageController = PageController(initialPage: 0);
  bool showLay = false;
  bool isMaster = false;
  bool isFrps = false;
  ProxyResponse locProxyResponse = ProxyResponse(proxies: []);
  ProxyResponse remProxyResponse = ProxyResponse(proxies: []);
  final List<InputItem> _items = [];
  bool isFrpc = false;
  String get currentRole => isMaster ? 'master' : 'slave';

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      extendBody: true,
      resizeToAvoidBottomInset: false,
      extendBodyBehindAppBar: false,
      body: PopScope(
        canPop: false,
        child: Stack(
          children: [
            CustomAnimatedPageView(
              controller: pageController,
              onPageChanged: (index) {
                _currentHomePage = _cobraApiAvailable || index == 0 ? index : 2;
              },
              pages: [
                const InstalledAppsScreen(),
                if (_cobraApiAvailable) Xterm(),
                WebView(),
                // Container(color: Colors.black, child: ScriptPage()),
                // WeatherScreen(),
                // Container(
                //   color: Colors.black,
                //   child: AppsScreen(apps: apps),
                // ),
                // Container(color: Colors.black, child: MapView()),
                // UtilPage(),
                // Container(color: Colors.black, child: Xterm()),
              ],
            ),
            if (showLay)
              Positioned(
                top: 0,
                bottom: 0,
                left: 0,
                right: 0,
                child: Container(
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(20),
                    // backgroundBlendMode: BlendMode.difference,
                  ),
                  child: PageView(
                    controller: _vpnDetailsPageController,
                    children: [
                      ListView(
                        children: [
                          Padding(
                            padding: const EdgeInsets.only(bottom: 20),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              crossAxisAlignment: CrossAxisAlignment.center,
                              children: [
                                ElevatedButton(
                                  onPressed: () {},
                                  child: Text(
                                    "Orbit X",
                                    style: TextStyle(
                                      fontSize: 20,
                                      fontWeight: FontWeight.bold,
                                    ),
                                  ),
                                ),
                                if (_cobraApiAvailable)
                                  IconButton(
                                    tooltip: 'Call paired device',
                                    onPressed: !Platform.isAndroid
                                        ? null
                                        : _openPeerCall,
                                    icon: const Icon(Icons.call),
                                  ),
                                IconButton(
                                  tooltip: 'VPN logs',
                                  onPressed: () =>
                                      _vpnDetailsPageController.animateToPage(
                                        1,
                                        duration: const Duration(
                                          milliseconds: 200,
                                        ),
                                        curve: Curves.easeInOut,
                                      ),
                                  icon: const Icon(Icons.article_outlined),
                                ),
                                IconButton(
                                  onPressed: () {
                                    Navigator.of(context).push(
                                      MaterialPageRoute(
                                        builder: (context) => SettingsScreen(),
                                      ),
                                    );
                                  },
                                  icon: Icon(CupertinoIcons.settings),
                                ),
                              ],
                            ),
                          ),
                          Column(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            crossAxisAlignment: CrossAxisAlignment.center,
                            children: [
                              Container(
                                width:
                                    MediaQuery.of(context).size.shortestSide *
                                    0.9,
                                decoration: BoxDecoration(
                                  color: Colors.white,
                                  borderRadius: BorderRadius.circular(20),
                                  boxShadow: [
                                    BoxShadow(
                                      color: Colors.grey.withAlpha(127),
                                      spreadRadius: 2,
                                      blurRadius: 5,
                                      offset: Offset(
                                        0,
                                        3,
                                      ), // changes position of shadow
                                    ),
                                  ],
                                ),
                                padding: const EdgeInsets.all(8.0),
                                child: Row(
                                  children: [
                                    Padding(
                                      padding: const EdgeInsets.fromLTRB(
                                        0,
                                        0,
                                        8.0,
                                        0,
                                      ),
                                      child: IconButton.filled(
                                        onPressed: () {},
                                        icon: Icon(CupertinoIcons.cloud),
                                        color: Colors.blue,
                                        style: IconButton.styleFrom(
                                          backgroundColor: Color(0xFFD5E4F8),
                                          shape: CircleBorder(),
                                          foregroundColor: Colors.blue,
                                        ),
                                      ),
                                    ),
                                    Expanded(
                                      child: Text(
                                        isMaster ? 'Server' : 'Client',
                                        style: TextStyle(
                                          fontSize: 20,
                                          fontWeight: FontWeight.w600,
                                          color: Color(0xFF191C1E),
                                        ),
                                      ),
                                    ),
                                    Switch(
                                      value: isMaster,
                                      onChanged: vpnEnabled || vpnTransitioning
                                          ? null
                                          : (val) => {
                                              setState(() {
                                                isMaster = val;
                                              }),
                                            },
                                    ),
                                  ],
                                ),
                              ),
                              Container(
                                width:
                                    MediaQuery.of(context).size.shortestSide *
                                    0.9,
                                margin: const EdgeInsets.only(top: 8),
                                decoration: BoxDecoration(
                                  color: Colors.white,
                                  borderRadius: BorderRadius.circular(20),
                                ),
                                child: SwitchListTile(
                                  title: const Text('Internet through peer'),
                                  subtitle: const Text(
                                    'Send IPv4 traffic through a gateway-capable peer',
                                  ),
                                  value: _internetModeEnabled,
                                  onChanged: vpnEnabled || vpnTransitioning
                                      ? null
                                      : _setInternetMode,
                                ),
                              ),
                              Padding(
                                padding: EdgeInsets.all(
                                  MediaQuery.of(context).size.shortestSide / 16,
                                ),
                                child: Container(
                                  padding: EdgeInsets.fromLTRB(
                                    0,
                                    MediaQuery.of(context).size.shortestSide /
                                        16,
                                    0,
                                    0,
                                  ),
                                  decoration: BoxDecoration(
                                    borderRadius: BorderRadius.all(
                                      Radius.circular(20),
                                    ),
                                    color: Color(0xFFF7F9FB),
                                    border: Border.all(
                                      color: Color(0x80E5E7EB), // Border color
                                      width: 1.0, // Border width
                                    ),
                                  ),
                                  child: Center(
                                    child: Column(
                                      children: [
                                        Material(
                                          color: Colors.transparent,
                                          child: InkWell(
                                            onTap: vpnTransitioning
                                                ? null
                                                : () {
                                                    Permission
                                                        .notification
                                                        .isGranted
                                                        .then((value) {
                                                          if (value) {
                                                            _setVpnEnabled(
                                                              !vpnEnabled,
                                                            );
                                                          } else {
                                                            Permission
                                                                .notification
                                                                .request();
                                                            _setVpnEnabled(
                                                              !vpnEnabled,
                                                            );
                                                          }
                                                        });
                                                  },
                                            borderRadius: BorderRadius.circular(
                                              MediaQuery.of(
                                                    context,
                                                  ).size.shortestSide /
                                                  1.5,
                                            ),
                                            child: Ink(
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                    horizontal: 10,
                                                    vertical: 10,
                                                  ),
                                              decoration: BoxDecoration(
                                                color: Colors.transparent,
                                                shape: BoxShape.circle,
                                                boxShadow: [
                                                  BoxShadow(
                                                    color: vpnEnabled
                                                        ? Colors.green
                                                        : Colors
                                                              .blue, // Custom shadow color
                                                    blurRadius:
                                                        0, // Moves shadow slightly down (x, y)
                                                  ),
                                                ],
                                              ),
                                              child: Container(
                                                width:
                                                    MediaQuery.of(
                                                      context,
                                                    ).size.shortestSide /
                                                    3,
                                                height:
                                                    MediaQuery.of(
                                                      context,
                                                    ).size.shortestSide /
                                                    3,
                                                decoration: BoxDecoration(
                                                  color: Colors.white,
                                                  shape: BoxShape.circle,
                                                  boxShadow: [
                                                    BoxShadow(
                                                      color: vpnEnabled
                                                          ? Colors.green
                                                          : Colors.blue,
                                                      blurRadius: 10,
                                                    ),
                                                  ],
                                                ),
                                                child: Icon(
                                                  Icons
                                                      .power_settings_new_sharp,
                                                  color: vpnEnabled
                                                      ? Colors.green
                                                      : Colors.blue,
                                                  size:
                                                      MediaQuery.of(
                                                        context,
                                                      ).size.shortestSide /
                                                      8,
                                                ),
                                              ),
                                            ),
                                          ),
                                        ),
                                        Padding(
                                          padding: const EdgeInsets.all(8.0),
                                          child: Text(
                                            vpnTransitioning
                                                ? (vpnEnabled
                                                      ? 'Stopping VPN...'
                                                      : 'Starting VPN...')
                                                : tunnelConnected
                                                ? 'Connected: ${tunnelPeerIp ?? 'unknown'}:${tunnelPeerPort ?? 0}'
                                                : (vpnEnabled
                                                      ? 'VPN is on; waiting for peer...'
                                                      : 'Tap switch to enable VPN'),
                                            style: TextStyle(
                                              backgroundColor: Colors.white
                                                  .withAlpha(100),
                                              color: Colors.blue,
                                            ),
                                          ),
                                        ),
                                        Padding(
                                          padding: EdgeInsets.all(
                                            MediaQuery.of(
                                                  context,
                                                ).size.shortestSide /
                                                50,
                                          ),
                                          child: Row(
                                            mainAxisAlignment:
                                                MainAxisAlignment.spaceEvenly,
                                            spacing:
                                                MediaQuery.of(
                                                  context,
                                                ).size.shortestSide *
                                                0.01,
                                            children: [
                                              Card(
                                                color: Colors.white,
                                                shadowColor: Colors.grey,
                                                child: SizedBox(
                                                  width:
                                                      MediaQuery.of(
                                                        context,
                                                      ).size.shortestSide /
                                                      3,
                                                  child: Padding(
                                                    padding: EdgeInsets.all(
                                                      8.0,
                                                    ),
                                                    child: Column(
                                                      children: [
                                                        Text(
                                                          "Virtual IP",
                                                          style: TextStyle(
                                                            fontSize: 16,
                                                            color:
                                                                Color.fromARGB(
                                                                  255,
                                                                  67,
                                                                  70,
                                                                  85,
                                                                ),
                                                          ),
                                                        ),
                                                        Text(
                                                          isMaster
                                                              ? '10.70.70.250'
                                                              : '10.70.70.251',
                                                          style: TextStyle(
                                                            fontSize: 12,
                                                            color: Color(
                                                              0xFF191C1E,
                                                            ),
                                                          ),
                                                        ),
                                                      ],
                                                    ),
                                                  ),
                                                ),
                                              ),
                                              Card(
                                                color: Colors.white,
                                                shadowColor: Colors.grey,
                                                child: SizedBox(
                                                  width:
                                                      MediaQuery.of(
                                                        context,
                                                      ).size.shortestSide /
                                                      3,
                                                  child: Padding(
                                                    padding: EdgeInsets.all(
                                                      8.0,
                                                    ),
                                                    child: Column(
                                                      children: [
                                                        Text(
                                                          "Peer IP",
                                                          style: TextStyle(
                                                            fontSize: 16,
                                                            color:
                                                                Color.fromARGB(
                                                                  255,
                                                                  67,
                                                                  70,
                                                                  85,
                                                                ),
                                                          ),
                                                        ),
                                                        Text(
                                                          isMaster
                                                              ? '10.70.70.251'
                                                              : '10.70.70.250',
                                                          style: TextStyle(
                                                            fontSize: 12,
                                                            color: Color(
                                                              0xFF191C1E,
                                                            ),
                                                          ),
                                                        ),
                                                      ],
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                          if (vpnEnabled)
                            Align(
                              alignment: AlignmentGeometry.center,
                              child: Container(
                                width:
                                    MediaQuery.of(context).size.shortestSide *
                                    0.9,
                                decoration: BoxDecoration(
                                  color: Colors.white,
                                  borderRadius: BorderRadius.circular(20),
                                  border: Border.all(
                                    color: Color(0xFFD9D9D9), // Border color
                                    width: 1.0, // Border width
                                  ),
                                ),
                                padding: const EdgeInsets.symmetric(
                                  vertical: 8.0,
                                  horizontal: 16.0,
                                ),
                                child: Row(
                                  mainAxisAlignment:
                                      MainAxisAlignment.spaceBetween,
                                  crossAxisAlignment: CrossAxisAlignment.center,
                                  children: [
                                    Text(
                                      'Allow local network(via frps)',
                                      style: TextStyle(
                                        color: Color(0xFF737686),
                                      ),
                                    ),
                                    Switch(
                                      value: isFrps,
                                      onChanged: !vpnEnabled
                                          ? null
                                          : (val) async {
                                              if (val) {
                                                debugPrint(
                                                  FrpsConfig(
                                                    authToken:
                                                        "HRyz5HYfW9B7d6Z3",
                                                    bindAddr:
                                                        '0.0.0.0', // connect any network device.
                                                    bindPort: 7000,
                                                  ).toTomlString(),
                                                );
                                                await FrpService.startFrps(
                                                  FrpsConfig(
                                                    authToken:
                                                        "HRyz5HYfW9B7d6Z3",
                                                    bindAddr:
                                                        '0.0.0.0', // connect any network device.
                                                    bindPort: 7000,
                                                  ).toTomlString(),
                                                );
                                              } else {
                                                await FrpService.stopFrpc();
                                                await FrpService.stopFrps();
                                                setState(() {
                                                  isFrpc = false;
                                                  _items.clear();
                                                  locProxyResponse =
                                                      ProxyResponse(
                                                        proxies: [],
                                                      );
                                                  remProxyResponse =
                                                      ProxyResponse(
                                                        proxies: [],
                                                      );
                                                });
                                              }
                                              setState(() {
                                                isFrps = val;
                                              });
                                            },
                                    ),
                                  ],
                                ),
                              ),
                            ),

                          if (isFrps) ...[
                            Align(
                              alignment: AlignmentGeometry.center,
                              child: Container(
                                width:
                                    MediaQuery.of(context).size.shortestSide *
                                    0.9,
                                padding: EdgeInsets.all(8.0),
                                child: Row(
                                  crossAxisAlignment: CrossAxisAlignment.center,
                                  mainAxisAlignment:
                                      MainAxisAlignment.spaceBetween,
                                  children: [
                                    Text('Add Proxy'),
                                    IconButton(
                                      icon: Icon(Icons.add),
                                      onPressed: !vpnEnabled
                                          ? null
                                          : () {
                                              showModalBottomSheet(
                                                context: context,
                                                isScrollControlled: true,
                                                backgroundColor:
                                                    Colors.transparent,
                                                builder: (ctx) => AddItemBottomSheet(
                                                  onItemAdded:
                                                      (
                                                        name,
                                                        address,
                                                        port,
                                                        proxyType,
                                                      ) async {
                                                        final la = address
                                                            .split(':')[0];
                                                        final lp = int.parse(
                                                          address.split(':')[1],
                                                        );

                                                        // Always stop existing frpc before starting with new config
                                                        await FrpService.stopFrpc();

                                                        final frpcConfig = FrpcConfig(
                                                          authToken:
                                                              "HRyz5HYfW9B7d6Z3",
                                                          serverAddr: isMaster
                                                              ? '10.70.70.250'
                                                              : '10.70.70.251',
                                                          serverPort: 7000,
                                                          proxies: [
                                                            ..._items.map((e) {
                                                              if (e.address ==
                                                                      address &&
                                                                  e.port ==
                                                                      port) {
                                                                ScaffoldMessenger.of(
                                                                  context,
                                                                ).showSnackBar(
                                                                  const SnackBar(
                                                                    content: Text(
                                                                      "Port already in use.",
                                                                    ),
                                                                  ),
                                                                );
                                                                return null;
                                                              }
                                                              final la = e
                                                                  .address
                                                                  .split(
                                                                    ':',
                                                                  )[0];
                                                              final lp =
                                                                  int.parse(
                                                                    e.address
                                                                        .split(
                                                                          ':',
                                                                        )[1],
                                                                  );
                                                              return FrpProxyConfig(
                                                                name: e.name,
                                                                type: e.type,
                                                                localIp: la,
                                                                localPort: lp,
                                                                remotePort:
                                                                    e.port,
                                                              );
                                                            }).whereType<FrpProxyConfig>(),
                                                            FrpProxyConfig(
                                                              name: name,
                                                              type: proxyType,
                                                              localIp: la,
                                                              localPort: lp,
                                                              remotePort: port,
                                                            ),
                                                          ],
                                                        ).toTomlString();

                                                        debugPrint(frpcConfig);
                                                        try {
                                                          final result =
                                                              await FrpService.startFrpc(
                                                                frpcConfig,
                                                              );
                                                          debugPrint(
                                                            "Started frpc: $result",
                                                          );

                                                          if (mounted) {
                                                            setState(() {
                                                              isFrpc = true;
                                                              _items.insert(
                                                                0,
                                                                InputItem(
                                                                  name: name,
                                                                  address:
                                                                      address,
                                                                  port: port,
                                                                  type:
                                                                      proxyType,
                                                                ),
                                                              );
                                                            });
                                                          }
                                                          await _refreshProxyList(
                                                            remote: false,
                                                          );
                                                        } catch (e) {
                                                          debugPrint(
                                                            "Error starting FRPC: $e",
                                                          );
                                                          if (!context
                                                              .mounted) {
                                                            return;
                                                          }
                                                          ScaffoldMessenger.of(
                                                            context,
                                                          ).showSnackBar(
                                                            SnackBar(
                                                              content: Text(
                                                                e.toString(),
                                                              ),
                                                            ),
                                                          );
                                                        }
                                                      },
                                                ),
                                              );
                                            },
                                    ),
                                  ],
                                ),
                              ),
                            ),
                            Align(
                              child: Container(
                                width:
                                    MediaQuery.of(context).size.shortestSide *
                                    0.9,
                                padding: const EdgeInsets.all(8.0),
                                child: Row(
                                  crossAxisAlignment: CrossAxisAlignment.center,
                                  mainAxisAlignment:
                                      MainAxisAlignment.spaceBetween,
                                  children: [
                                    Text('Local network'),
                                    IconButton(
                                      onPressed: !vpnEnabled
                                          ? null
                                          : () => _refreshProxyList(
                                              remote: false,
                                            ),
                                      icon: Icon(Icons.refresh),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                            ...locProxyResponse.proxies.map(
                              (lpr) => Align(
                                alignment: AlignmentGeometry.center,
                                child: Container(
                                  width:
                                      MediaQuery.of(context).size.shortestSide *
                                      0.9,
                                  padding: const EdgeInsets.all(8.0),
                                  child: ListTile(
                                    contentPadding: EdgeInsets.zero,
                                    leading: Icon(Icons.call_made),
                                    title: Text(
                                      "${lpr.conf.name} -> ${lpr.conf.remotePort}(${lpr.status})",
                                    ),
                                    subtitle: Text(
                                      "${lpr.name}-${lpr.conf.type}(${lpr.lastCloseTime})",
                                    ),
                                    trailing: Padding(
                                      padding: const EdgeInsets.only(
                                        right: 16.0,
                                      ),
                                      child: Text(lpr.curConns.toString()),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ],
                          if (vpnEnabled) ...[
                            Align(
                              alignment: AlignmentGeometry.center,
                              child: Container(
                                width:
                                    MediaQuery.of(context).size.shortestSide *
                                    0.9,
                                padding: const EdgeInsets.all(8.0),
                                child: Row(
                                  crossAxisAlignment: CrossAxisAlignment.center,
                                  mainAxisAlignment:
                                      MainAxisAlignment.spaceBetween,
                                  children: [
                                    Text('Remote Network'),
                                    IconButton(
                                      onPressed: !vpnEnabled
                                          ? null
                                          : () =>
                                                _refreshProxyList(remote: true),
                                      icon: Icon(Icons.refresh),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                            ...remProxyResponse.proxies.map(
                              (lpr) => Align(
                                alignment: AlignmentGeometry.center,
                                child: Container(
                                  width:
                                      MediaQuery.of(context).size.shortestSide *
                                      0.9,
                                  padding: const EdgeInsets.all(8.0),
                                  child: ListTile(
                                    contentPadding: EdgeInsets.zero,
                                    leading: Icon(Icons.call_received),
                                    title: Text(
                                      "${lpr.conf.name} -> ${lpr.conf.remotePort}(${lpr.status})",
                                    ),
                                    subtitle: Text(
                                      "${lpr.name}-${lpr.conf.type}(${lpr.lastCloseTime})",
                                    ),
                                    trailing: Padding(
                                      padding: const EdgeInsets.only(
                                        right: 16.0,
                                      ),
                                      child: Text(lpr.curConns.toString()),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                      VpnLogsPage(
                        logs: _vpnLogs,
                        scrollController: _vpnLogScrollController,
                        onBack: () => _vpnDetailsPageController.animateToPage(
                          0,
                          duration: const Duration(milliseconds: 200),
                          curve: Curves.easeInOut,
                        ),
                        onClear: () => _vpnLogs.value = const [],
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
      floatingActionButton: FloatingActionButton(
        onPressed: () async {
          setState(() {
            showLay = !showLay;
          });
        },
        backgroundColor: Color.fromRGBO(13, 26, 16, 1),
        mini: true,
        tooltip: 'Activate VPN',
        child: const Icon(Icons.tune, color: Color.fromRGBO(0, 255, 65, 1)),
      ),
    );
  }

  void _appendVpnLog(String line) {
    if (!mounted) return;
    final lines = [..._vpnLogs.value, line];
    if (lines.length > _maxVpnLogLines) {
      lines.removeRange(0, lines.length - _maxVpnLogLines);
    }
    _vpnLogs.value = List.unmodifiable(lines);
  }

  Future<void> _refreshProxyList({required bool remote}) async {
    final address = remote
        ? (isMaster ? '10.70.70.251' : '10.70.70.250')
        : (isMaster ? '10.70.70.250' : '10.70.70.251');

    try {
      final response = await getTcpProxies(address);
      if (!mounted) return;
      setState(() {
        if (remote) {
          remProxyResponse = response;
        } else {
          locProxyResponse = response;
        }
      });
    } catch (error) {
      debugPrint(
        'Failed to refresh ${remote ? 'remote' : 'local'} proxies: $error',
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Failed to refresh ${remote ? 'remote' : 'local'} network: $error',
          ),
        ),
      );
    }
  }

  Future<void> _ensureUuidStored() async {
    final preferences = await SharedPreferences.getInstance();
    if (preferences.getString('uuid') == null) {
      await preferences.setString('uuid', const Uuid().v4());
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _ensureUuidStored();
    _loadInternetMode();
    if (Platform.isAndroid) {
      _callSignalLifecycleTransition = _refreshCobraApiAvailability().then((
        available,
      ) async {
        if (available) await _listenForCallSignals();
      });
    }
    service.listening.listen((on) {
      debugPrint("executing");
      if (on) {
        _subs = service.listen((packet) {
          debugPrint(packet.toString());
          if (packet.output != null) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(
                  packet.output ?? '<Empty Response>',
                  style: const TextStyle(color: Colors.white),
                ),
                duration: const Duration(seconds: 1),
              ),
            );
          }
          String str = "";
          if (packet.success != null && packet.success != '') {
            str = packet.success!.split(" ")[0].trim() == "snd"
                ? "${packet.success!}::::"
                : packet.success ?? '';
          } else if (packet.failure != null && packet.failure != '') {
            str = packet.failure!.split(" ")[0].trim() == "snd"
                ? "${packet.failure!}::::"
                : packet.failure ?? '';
          }
          if (str != '') {
            ActionService.start(str, context);
          }
        });
      } else {
        if (_subs != null) {
          _subs!.cancel();
        }
      }
    });
    _vpnStatusSub = controller.events.listen((event) {
      if (event['event'] == 'connected') {
        setState(() {
          vpnEnabled = true;
          tunnelConnected = true;
          tunnelPeerIp = event['peerIp'] as String?;
          tunnelPeerPort = event['peerPort'] as int?;
        });
      } else if (event['event'] == 'connectionLost') {
        setState(() {
          tunnelConnected = false;
          tunnelPeerIp = null;
          tunnelPeerPort = null;
        });
      } else if (event['event'] == 'stopped') {
        setState(() {
          vpnEnabled = false;
          vpnTransitioning = false;
          tunnelConnected = false;
          tunnelPeerIp = null;
          tunnelPeerPort = null;
        });
      } else if (event['event'] == 'startFailed') {
        final code = event['code'] as int?;
        if (!mounted) return;
        setState(() {
          vpnEnabled = false;
          vpnTransitioning = false;
          tunnelConnected = false;
          tunnelPeerIp = null;
          tunnelPeerPort = null;
        });
        final message = code == -8
            ? 'Internet mode requires a peer with gateway forwarding enabled'
            : 'VPN failed to start (code ${code ?? 'unknown'})';
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(message)));
      }
    });
    _vpnLogSub = controller.logs.listen(
      _appendVpnLog,
      onError: (Object error, StackTrace stackTrace) {
        _appendVpnLog('Log stream error: $error');
      },
    );
    _deviceLockSub = DeviceLockService.changes.listen(
      (event) {
        final type = event['event'];
        final isLocked = event['isLocked'] == true;
        final message = switch (type) {
          'SCREEN_ON' =>
            isLocked
                ? 'Wake detected: lock screen'
                : 'Wake detected: unlocked screen',
          'UNLOCKED' => 'User unlocked the device',
          'SCREEN_OFF' => 'Device screen turned off',
          _ => 'Device state changed: $type',
        };
        final line =
            '$message (locked: $isLocked, interactive: ${event['isInteractive']})';
        debugPrint(line);
        if (isLocked && event['isInteractive'] == true) {
          debugPrint('Device is locked and interactive, navigating to page 2');
          pageController.animateToPage(
            2,
            duration: const Duration(milliseconds: 200),
            curve: Curves.easeInOutCubicEmphasized,
          );
        } else if (!isLocked && event['isInteractive'] == true) {
          debugPrint(
            'Device is unlocked and interactive, navigating to page 0',
          );
          pageController.animateToPage(
            0,
            duration: const Duration(milliseconds: 200),
            curve: Curves.easeInOutCubicEmphasized,
          );
        }
        _appendVpnLog(line);
      },
      onError: (Object error, StackTrace stackTrace) {
        debugPrint('Device lock event stream failed: $error');
      },
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!Platform.isAndroid) return;
    if (kDebugMode) {
      debugPrint(
        'Call signaling lifecycle: ${state.name}, active=$_callScreenOpen',
      );
    }
    _callSignalLifecycleTransition = _callSignalLifecycleTransition
        .catchError((Object error) {
          debugPrint('Call signaling lifecycle transition failed: $error');
        })
        .then((_) async {
          if (!mounted) return;
          if (state == AppLifecycleState.resumed) {
            final available = await _refreshCobraApiAvailability();
            if (available) {
              await _listenForCallSignals();
            } else {
              await _stopCallSignalListener();
            }
          } else if (!_callScreenOpen) {
            await _stopCallSignalListener();
          }
        });
  }

  Future<bool> _refreshCobraApiAvailability() async {
    var available = false;
    try {
      available = await InstalledAppsService.isInstalled('com.sivamaniv.cobra');
    } catch (error, stackTrace) {
      debugPrint(
        'Could not check Cobra API installation status: $error\n$stackTrace',
      );
    }
    if (!mounted) return false;
    if (_cobraApiAvailable != available) {
      final pageIndex = available
          ? _currentHomePage
          : (_currentHomePage == 2 ? 1 : 0);
      if (!available && _currentHomePage == 1) _currentHomePage = 0;
      setState(() {
        _cobraApiAvailable = available;
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && pageController.hasClients) {
          pageController.jumpToPage(pageIndex);
        }
      });
    }
    return available;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    service.destroy();
    _callSignalSub?.cancel();
    _vpnStatusSub?.cancel();
    _deviceLockSub?.cancel();
    _vpnLogSub?.cancel();
    _subs?.cancel();
    pageController.dispose();
    _vpnDetailsPageController.dispose();
    _vpnLogScrollController.dispose();
    _vpnLogs.dispose();
    super.dispose();
  }

  Future<void> _listenForCallSignals() async {
    if (!_cobraApiAvailable) return;
    final subscription = _callSignalSub ??= cobraApiService.onCallSignal.listen(
      (packet) => unawaited(_handleCallSignal(packet)),
      onError: (Object error) => debugPrint('Call signaling error: $error'),
    );
    if (cobraApiService.isConnected) return;
    try {
      await connectCobraApi();
    } catch (error) {
      await subscription.cancel();
      if (identical(_callSignalSub, subscription)) _callSignalSub = null;
      debugPrint('Cobra API call signaling is unavailable: $error');
    }
  }

  Future<void> _stopCallSignalListener() async {
    if (kDebugMode) debugPrint('Disconnecting background call signaling.');
    await _callSignalSub?.cancel();
    _callSignalSub = null;
    await cobraApiService.disconnect();
  }

  Future<void> _handleCallSignal(GipPacket packet) async {
    Map<String, dynamic> payload;
    try {
      payload = packet.json();
    } catch (error) {
      debugPrint('Ignoring invalid incoming call: $error');
      return;
    }
    if (_callScreenOpen) {
      if (packet.type == GipMessage.call && payload['action'] == 'offer') {
        final callId = payload['call_id'];
        if (callId is! String || callId.isEmpty) return;
        await cobraApiService.sendCallSignal(
          type: GipMessage.callAnswer,
          streamId: packet.streamId,
          payload: {'call_id': callId, 'action': 'decline'},
        );
        await cobraApiService.acknowledgeCallSignal(packet);
        return;
      }
      if (!_callScreenReady) _pendingCallSignals.add(packet);
      return;
    }
    if (packet.type != GipMessage.call || payload['action'] != 'offer') return;
    _callScreenOpen = true;
    await Navigator.of(context)
        .push<void>(
          MaterialPageRoute<void>(
            builder: (_) => CallScreen(
              incomingPacket: packet,
              bufferedSignals: _pendingCallSignals,
              onReady: () => _callScreenReady = true,
            ),
          ),
        )
        .whenComplete(() {
          _callScreenOpen = false;
          _callScreenReady = false;
          _pendingCallSignals.clear();
        });
  }

  Future<void> _openPeerCall() async {
    if (!_cobraApiAvailable) return;
    if (!tunnelConnected) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Connect the VPN peer before calling.')),
      );
      return;
    }
    if (_callScreenOpen) return;
    _callScreenOpen = true;
    await Navigator.of(context)
        .push<void>(
          MaterialPageRoute<void>(
            builder: (_) => CallScreen(
              bufferedSignals: _pendingCallSignals,
              onReady: () => _callScreenReady = true,
            ),
          ),
        )
        .whenComplete(() {
          _callScreenOpen = false;
          _callScreenReady = false;
          _pendingCallSignals.clear();
        });
  }

  Future<String> _ensurePairingHash() async {
    if (kDebugMode) {
      return 'af9aa286-d101-47b8-b799-2fa16d660e83';
    }
    final sharedPreferences = await SharedPreferences.getInstance();
    return sharedPreferences.getString('uuid') ??
        'af9aa286-d101-47b8-b799-2fa16d660e83';
  }

  Future<void> _loadInternetMode() async {
    final preferences = await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() {
      _internetModeEnabled = preferences.getBool('vpn_internet_mode') ?? false;
    });
  }

  Future<void> _setInternetMode(bool enabled) async {
    final preferences = await SharedPreferences.getInstance();
    await preferences.setBool('vpn_internet_mode', enabled);
    if (!mounted) return;
    setState(() {
      _internetModeEnabled = enabled;
    });
  }

  Future<void> _setVpnEnabled(bool enabled) async {
    if (vpnTransitioning) return;
    setState(() {
      vpnTransitioning = true;
    });

    if (!enabled) {
      try {
        final stopped = await controller.stopService();
        if (!mounted) return;
        if (!stopped) {
          setState(() {
            vpnTransitioning = false;
          });
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('VPN stop was not confirmed')),
          );
          return;
        }
        setState(() {
          vpnEnabled = false;
          vpnTransitioning = false;
          isFrpc = false;
          tunnelConnected = false;
          tunnelPeerIp = null;
          tunnelPeerPort = null;
        });
        try {
          await FrpService.stopFrpc();
          if (!mounted) return;
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(const SnackBar(content: Text('VPN stopped')));
        } catch (error) {
          if (!mounted) return;
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('VPN stopped, but FRP stop failed: $error')),
          );
        }
      } catch (error) {
        if (!mounted) return;
        setState(() {
          vpnTransitioning = false;
        });
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('Failed to stop VPN: $error')));
      }
      return;
    }

    try {
      final pairingHash = await _ensurePairingHash();
      final started = await controller.requestPermissionAndStart(
        pairingHash,
        currentRole,
        'orbitx_p2p_default_secret',
        internetMode: _internetModeEnabled,
      );
      if (!mounted) return;
      setState(() {
        vpnEnabled = started;
        vpnTransitioning = false;
        if (!started) {
          tunnelConnected = false;
          tunnelPeerIp = null;
          tunnelPeerPort = null;
        }
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            started
                ? 'VPN started; waiting for peer handshake'
                : 'VPN permission denied or failed to start',
          ),
        ),
      );
    } catch (error) {
      if (!mounted) return;
      setState(() {
        vpnEnabled = false;
        vpnTransitioning = false;
        tunnelConnected = false;
        tunnelPeerIp = null;
        tunnelPeerPort = null;
      });
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Failed to start VPN: $error')));
    }
  }

  Future<Map<String, bool>> addOrRemoveVpn(String packageName) async {
    // load current state from controller
    final bool already = controller.isAllowed(packageName);
    bool ok = false;
    if (!already) {
      // add to VPN allowed apps
      ok = await controller.addAllowedApp(packageName);
    } else {
      // remove from VPN allowed apps
      ok = await controller.removeAllowedApp(packageName);
    }
    return {"result": ok, "isAdd": !already};
  }
}
