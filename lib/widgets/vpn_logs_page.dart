import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';

class VpnLogsPage extends StatelessWidget {
  const VpnLogsPage({
    required this.logs,
    required this.scrollController,
    required this.onBack,
    required this.onClear,
    super.key,
  });

  final ValueListenable<List<String>> logs;
  final ScrollController scrollController;
  final VoidCallback onBack;
  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          children: [
            Row(
              children: [
                IconButton(
                  tooltip: 'Back to VPN controls',
                  onPressed: onBack,
                  icon: const Icon(Icons.arrow_back),
                ),
                const Expanded(
                  child: Text(
                    'VPN logs',
                    style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600),
                  ),
                ),
                TextButton.icon(
                  onPressed: onClear,
                  icon: const Icon(Icons.delete_outline),
                  label: const Text('Clear'),
                ),
              ],
            ),
            const Align(
              alignment: Alignment.centerLeft,
              child: Padding(
                padding: EdgeInsets.only(bottom: 8),
                child: Text('Live Android process output'),
              ),
            ),
            Expanded(
              child: Container(
                decoration: BoxDecoration(
                  color: const Color(0xFF101418),
                  borderRadius: BorderRadius.circular(12),
                ),
                padding: const EdgeInsets.all(10),
                child: ValueListenableBuilder<List<String>>(
                  valueListenable: logs,
                  builder: (context, lines, _) {
                    if (lines.isEmpty) {
                      return const Center(
                        child: Text(
                          'Waiting for Android logs...',
                          style: TextStyle(color: Colors.white70),
                        ),
                      );
                    }

                    WidgetsBinding.instance.addPostFrameCallback((_) {
                      if (scrollController.hasClients) {
                        scrollController.jumpTo(
                          scrollController.position.maxScrollExtent,
                        );
                      }
                    });
                    return ListView.builder(
                      controller: scrollController,
                      itemCount: lines.length,
                      itemBuilder: (context, index) => Padding(
                        padding: const EdgeInsets.only(bottom: 4),
                        child: SelectableText(
                          lines[index],
                          style: const TextStyle(
                            color: Color(0xFFE0E6EB),
                            fontFamily: 'monospace',
                            fontSize: 11,
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
