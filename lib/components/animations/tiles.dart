import 'dart:math' as math;
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:vector_math/vector_math_64.dart' show Vector3;

class FlipTileGrid extends StatefulWidget {
  /// Use for an SVG asset path (e.g., 'assets/icon.svg')
  const FlipTileGrid.svg({
    super.key,
    required String this.path,
    this.columns = 24,
    this.duration = const Duration(milliseconds: 3500),
    this.repeat = true,
  }) : imageProvider = null,
       child = null;

  /// Use for any raster image (AssetImage, NetworkImage, FileImage, MemoryImage)
  const FlipTileGrid.image({
    super.key,
    required ImageProvider this.imageProvider,
    this.columns = 24,
    this.duration = const Duration(milliseconds: 3500),
    this.repeat = true,
  }) : path = null,
       child = null;

  /// Use for ANY Flutter widget / component (Cards, Containers, Text, Rows, etc.)
  const FlipTileGrid.widget({
    super.key,
    required Widget this.child,
    this.columns = 24,
    this.duration = const Duration(milliseconds: 3500),
    this.repeat = true,
  }) : path = null,
       imageProvider = null;

  /// Backward-compatible default constructor (auto-detects .svg vs raster/network image)
  const FlipTileGrid({
    super.key,
    required String this.path,
    this.columns = 24,
    this.duration = const Duration(milliseconds: 3500),
    this.repeat = true,
  }) : imageProvider = null,
       child = null;

  final String? path;
  final ImageProvider? imageProvider;
  final Widget? child;
  final int columns;
  final Duration duration;
  final bool repeat;

  @override
  State<FlipTileGrid> createState() => _FlipTileGridState();
}

class _FlipTileGridState extends State<FlipTileGrid>
    with SingleTickerProviderStateMixin {
  late final AnimationController _loopController;
  final GlobalKey _boundaryKey = GlobalKey();

  ui.Image? _cachedImage;
  double? _contentAspectRatio;
  double? _lastRasterWidth;
  bool _isCapturingWidget = false;

  @override
  void initState() {
    super.initState();

    // Original Timer reference (commented out to prevent GPU frame drops):
    // _timer = Timer.periodic(const Duration(milliseconds: 100), (timer) {
    //   setState(() {
    //     if (iter - 2 >= number) {
    //       // timer.cancel();
    //       iter = 0; // Reset to loop the animation
    //     }
    //     iter++;
    //   });
    // });

    _loopController = AnimationController(
      vsync: this,
      duration: widget.duration,
    );
    if (widget.repeat) {
      _loopController.repeat();
    } else {
      _loopController.forward();
    }
  }

  @override
  void didUpdateWidget(covariant FlipTileGrid oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.path != widget.path ||
        oldWidget.imageProvider != widget.imageProvider ||
        oldWidget.child != widget.child) {
      _resetCache();
    }
  }

  void _resetCache() {
    _cachedImage?.dispose();
    _cachedImage = null;
    _contentAspectRatio = null;
    _lastRasterWidth = null;
    _isCapturingWidget = false;
  }

  bool get _isSvg =>
      widget.path != null && widget.path!.toLowerCase().endsWith('.svg');

  ImageProvider? get _effectiveImageProvider {
    if (widget.imageProvider != null) return widget.imageProvider;
    if (widget.path != null && !_isSvg) {
      if (widget.path!.startsWith('http://') ||
          widget.path!.startsWith('https://')) {
        return NetworkImage(widget.path!);
      }
      return AssetImage(widget.path!);
    }
    return null;
  }

  /// 1. Rasterize SVG into a single ui.Image
  Future<void> _rasterizeSvgOnce(double targetWidth, double dpr) async {
    if (_lastRasterWidth == targetWidth) return;
    _lastRasterWidth = targetWidth;

    final loader = SvgAssetLoader(widget.path!);
    final pictureInfo = await vg.loadPicture(loader, null);
    final Size svgSize = pictureInfo.size;

    if (svgSize.width <= 0 || svgSize.height <= 0) {
      pictureInfo.picture.dispose();
      return;
    }

    final double aspect = svgSize.width / svgSize.height;
    final double targetHeight = targetWidth / aspect;

    final int pixelW = (targetWidth * dpr).round().clamp(1, 2048);
    final int pixelH = (targetHeight * dpr).round().clamp(1, 2048);

    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    canvas.scale(pixelW / svgSize.width, pixelH / svgSize.height);
    canvas.drawPicture(pictureInfo.picture);

    final ui.Picture scaledPicture = recorder.endRecording();
    final ui.Image rasterized = await scaledPicture.toImage(pixelW, pixelH);

    scaledPicture.dispose();
    pictureInfo.picture.dispose();

    if (mounted) {
      setState(() {
        _cachedImage?.dispose();
        _cachedImage = rasterized;
        _contentAspectRatio = aspect;
      });
    } else {
      rasterized.dispose();
    }
  }

  /// 2. Load any raster ImageProvider (Asset, Network, File, Memory) into ui.Image
  Future<void> _loadRasterImageOnce(
    ImageProvider provider,
    double targetWidth,
  ) async {
    if (_lastRasterWidth == targetWidth) return;
    _lastRasterWidth = targetWidth;

    // Fast path for AssetImage via rootBundle
    if (provider is AssetImage) {
      final ByteData data = await rootBundle.load(provider.assetName);
      final ui.Codec codec = await ui.instantiateImageCodec(
        data.buffer.asUint8List(),
      );
      final ui.FrameInfo frame = await codec.getNextFrame();
      final ui.Image img = frame.image;
      codec.dispose();

      if (mounted) {
        setState(() {
          _cachedImage?.dispose();
          _cachedImage = img;
          _contentAspectRatio = img.width / img.height;
        });
      } else {
        img.dispose();
      }
      return;
    }

    // General path for NetworkImage, FileImage, MemoryImage, etc.
    final ImageStream stream = provider.resolve(ImageConfiguration.empty);
    late ImageStreamListener listener;
    listener = ImageStreamListener(
      (ImageInfo info, bool _) {
        stream.removeListener(listener);
        if (mounted) {
          setState(() {
            _cachedImage?.dispose();
            _cachedImage = info.image;
            _contentAspectRatio = info.image.width / info.image.height;
          });
        } else {
          info.image.dispose();
        }
      },
      onError: (dynamic _, StackTrace? __) {
        stream.removeListener(listener);
      },
    );
    stream.addListener(listener);
  }

  /// 3. Capture any Flutter Widget / Component offscreen via RepaintBoundary
  Future<void> _captureWidgetSnapshot(double targetWidth, double dpr) async {
    if (_isCapturingWidget || _lastRasterWidth == targetWidth) return;
    _isCapturingWidget = true;

    WidgetsBinding.instance.addPostFrameCallback((_) async {
      try {
        final boundary =
            _boundaryKey.currentContext?.findRenderObject()
                as RenderRepaintBoundary?;
        if (boundary == null || !boundary.hasSize) {
          _isCapturingWidget = false;
          return;
        }

        final Size widgetSize = boundary.size;
        if (widgetSize.width <= 0 || widgetSize.height <= 0) {
          _isCapturingWidget = false;
          return;
        }

        // Cap pixel ratio so texture stays <= 2048px on Adreno GPUs
        final double safeRatio = math.min(
          dpr,
          2048.0 / math.max(widgetSize.width, widgetSize.height),
        );

        final ui.Image snapshot = await boundary.toImage(pixelRatio: safeRatio);

        if (mounted) {
          setState(() {
            _lastRasterWidth = targetWidth;
            _cachedImage?.dispose();
            _cachedImage = snapshot;
            _contentAspectRatio = widgetSize.width / widgetSize.height;
            _isCapturingWidget = false;
          });
        } else {
          snapshot.dispose();
        }
      } catch (_) {
        _isCapturingWidget = false;
      }
    });
  }

  @override
  void dispose() {
    _loopController.dispose();
    _cachedImage?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final double totalWidth = MediaQuery.sizeOf(context).width;
    final double dpr = MediaQuery.devicePixelRatioOf(context);

    // Case A: Widget / Component mode
    if (widget.child != null) {
      if (_cachedImage == null || _lastRasterWidth != totalWidth) {
        _captureWidgetSnapshot(totalWidth, dpr);
        return SizedBox(
          width: totalWidth,
          child: RepaintBoundary(key: _boundaryKey, child: widget.child),
        );
      }
    }
    // Case B: SVG mode
    else if (_isSvg) {
      if (_lastRasterWidth != totalWidth) {
        Future.microtask(() => _rasterizeSvgOnce(totalWidth, dpr));
      }
    }
    // Case C: Raster Image mode (PNG, JPG, WebP, Network, File)
    else if (_effectiveImageProvider != null) {
      if (_lastRasterWidth != totalWidth) {
        Future.microtask(
          () => _loadRasterImageOnce(_effectiveImageProvider!, totalWidth),
        );
      }
    }

    if (_cachedImage == null || _contentAspectRatio == null) {
      return SizedBox(width: totalWidth, height: totalWidth);
    }

    final double totalHeight = totalWidth / _contentAspectRatio!;
    final int count = widget.columns;
    final double tileSize = totalWidth / count;
    final int rows = (totalHeight / tileSize).round().clamp(1, 200);

    return SizedBox(
      width: totalWidth,
      height: totalHeight,
      child: RepaintBoundary(
        child: CustomPaint(
          size: Size(totalWidth, totalHeight),
          painter: _ThanosSnapPainter(
            image: _cachedImage!,
            controller: _loopController,
            columns: count,
            rows: rows,
          ),
        ),
      ),
    );
  }
}

class _ThanosSnapPainter extends CustomPainter {
  final ui.Image image;
  final AnimationController controller;
  final int columns;
  final int rows;
  _ThanosSnapPainter({
    required this.image,
    required this.controller,
    required this.columns,
    required this.rows,
  }) : super(repaint: controller);
  @override
  void paint(Canvas canvas, Size size) {
    final double tileW = size.width / columns;
    final double tileH = size.height / rows;
    final double srcTileW = image.width / columns;
    final double srcTileH = image.height / rows;
    const double waveBandWidth = 0.12;
    final double waveFront = controller.value * (1.0 + waveBandWidth);
    final double maxDiagonal = ((rows - 1) + (columns - 1))
        .clamp(1, 10000)
        .toDouble();
    final int totalTiles = columns * rows;
    final double invSqrt2 = 1.0 / math.sqrt2;
    final Vector3 axis = Vector3(invSqrt2, -invSqrt2, 0);
    final Paint tilePaint = Paint()..filterQuality = FilterQuality.low;
    for (int index = 0; index < totalTiles; index++) {
      final int rawCol = index % columns;
      final int rawRow = index ~/ columns;
      final int visualCol = columns - 1 - rawCol;
      final int visualRow = rows - 1 - rawRow;
      final double normPos = (rawRow + rawCol) / maxDiagonal;
      final double t = ((waveFront - normPos) / waveBandWidth).clamp(0.0, 1.0);
      if (t >= 1.0) continue;
      final double dstLeft = visualCol * tileW;
      final double dstTop = visualRow * tileH;
      final Rect srcRect = Rect.fromLTWH(
        visualCol * srcTileW,
        visualRow * srcTileH,
        srcTileW,
        srcTileH,
      );
      if (t == 0.0) {
        tilePaint.color = const Color.fromRGBO(255, 255, 255, 1.0);
        canvas.drawImageRect(
          image,
          srcRect,
          Rect.fromLTWH(dstLeft, dstTop, tileW, tileH),
          tilePaint,
        );
        continue;
      }
      final double angle = t * (math.pi * 0.65);
      final double drift = t * tileW * 0.6;
      canvas.save();
      canvas.translate(dstLeft - drift, dstTop - drift);
      final Matrix4 flipMatrix = Matrix4.identity()
        ..setEntry(3, 2, 0.00125)
        ..rotate(axis, angle);
      canvas.transform(flipMatrix.storage);
      final double opacity = (1.0 - t).clamp(0.0, 1.0);
      tilePaint.color = Color.fromRGBO(255, 255, 255, opacity);
      canvas.drawImageRect(
        image,
        srcRect,
        Rect.fromLTWH(0, 0, tileW, tileH),
        tilePaint,
      );
      canvas.restore();
    }
  }

  @override
  bool shouldRepaint(covariant _ThanosSnapPainter oldDelegate) {
    return oldDelegate.image != image ||
        oldDelegate.columns != columns ||
        oldDelegate.rows != rows;
  }
}
