import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart' as mobile_scanner;

class QrCodeScannerScreen extends StatefulWidget {
  const QrCodeScannerScreen({super.key});

  @override
  State<QrCodeScannerScreen> createState() => _QrCodeScannerScreenState();
}

class _QrCodeScannerScreenState extends State<QrCodeScannerScreen> {
  final mobile_scanner.MobileScannerController _controller =
      mobile_scanner.MobileScannerController();
  bool _isProcessing = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Scan QR Code'),
        actions: [
          IconButton(
            icon: Icon(
              _controller.torchEnabled ? Icons.flash_on : Icons.flash_off,
            ),
            onPressed: _controller.toggleTorch,
          ),
        ],
      ),
      body: mobile_scanner.MobileScanner(
        controller: _controller,
        onDetect: (capture) {
          if (_isProcessing) return;
          final barcode = capture.barcodes.firstWhere(
            (barcode) => barcode.rawValue != null,
            orElse: () => mobile_scanner.Barcode(rawValue: null),
          );
          final rawValue = barcode.rawValue;
          if (rawValue == null) return;

          _isProcessing = true;
          Navigator.of(context).pop(rawValue);
        },
      ),
    );
  }
}
