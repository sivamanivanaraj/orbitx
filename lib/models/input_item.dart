import 'package:orbitx/helper/frp_config.dart';

class InputItem {
  const InputItem({
    required this.name,
    required this.address,
    required this.port,
    required this.type,
  });

  final String name;
  final String address;
  final int port;
  final ProxyType type;
}
