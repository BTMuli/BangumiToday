// Dart imports:
import 'dart:async';
import 'dart:io';

// Flutter imports:
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

// Project imports:
import '../../core/services/macos_desktop_service.dart';
import '../../core/utils/window_effect.dart';

enum MacGlassRole { sidebar, toolbar }

bool get macGlassAvailable => Platform.isMacOS && windowMaterialReady;

/// A local native material behind Flutter navigation/control surfaces.
///
/// The sidebar role measures the page body's left edge to locate the pane.
/// Flutter retains input and semantics; its text does not gain AppKit vibrancy.
class MacGlassSurface extends StatefulWidget {
  const MacGlassSurface({
    super.key,
    required this.role,
    required this.child,
    this.margin = EdgeInsets.zero,
    this.padding = EdgeInsets.zero,
    this.radius = 12,
  });

  final MacGlassRole role;
  final Widget child;
  final EdgeInsets margin;
  final EdgeInsets padding;
  final double radius;

  @override
  State<MacGlassSurface> createState() => _MacGlassSurfaceState();
}

class _MacGlassSurfaceState extends State<MacGlassSurface> {
  static int _nextId = 0;
  late final String _id = 'glass-${_nextId++}';
  Rect? _lastBounds;
  bool _active = false;
  bool _scheduled = false;
  final _probeKey = GlobalKey();

  bool get _supported => macGlassAvailable;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _active = _supported && TickerMode.valuesOf(context).enabled;
    if (_active) {
      _scheduleBounds();
    } else {
      _removeRegion();
    }
  }

  @override
  void didUpdateWidget(MacGlassSurface oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.role != widget.role || oldWidget.radius != widget.radius) {
      _removeRegion();
    }
    _scheduleBounds();
  }

  void _scheduleBounds() {
    if (!_active || _scheduled) return;
    _scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scheduled = false;
      if (!mounted || !_active) return;
      var box = _probeKey.currentContext?.findRenderObject();
      if (box is! RenderBox || !box.attached || !box.hasSize) return;
      var bounds = box.localToGlobal(Offset.zero) & box.size;
      if (bounds == _lastBounds) return;
      _lastBounds = bounds;
      _send('setGlassRegion', {
        'id': _id,
        'kind': widget.role.name,
        'x': bounds.left,
        'y': bounds.top,
        'width': bounds.width,
        'height': bounds.height,
        'radius': widget.radius,
      });
    });
  }

  void _send(String method, Object arguments) {
    unawaited(
      MacDesktopService.channel
          .invokeMethod<void>(method, arguments)
          .catchError((Object error) {
            debugPrint('更新 macOS 局部材质失败: $error');
          }),
    );
  }

  void _removeRegion() {
    if (_lastBounds == null) return;
    _lastBounds = null;
    _send('removeGlassRegion', _id);
  }

  @override
  void dispose() {
    _removeRegion();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_supported) return widget.child;
    var child = widget.role == MacGlassRole.sidebar
        ? widget.child
        : ClipRRect(
            borderRadius: BorderRadius.circular(widget.radius),
            child: Padding(padding: widget.padding, child: widget.child),
          );
    return Padding(
      padding: widget.margin,
      child: _BoundsProbe(
        key: _probeKey,
        onPaint: _scheduleBounds,
        child: child,
      ),
    );
  }
}

class _BoundsProbe extends SingleChildRenderObjectWidget {
  const _BoundsProbe({super.key, required this.onPaint, required super.child});

  final VoidCallback onPaint;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderBoundsProbe(onPaint);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderBoundsProbe renderObject,
  ) {
    renderObject.onPaint = onPaint;
  }
}

class _RenderBoundsProbe extends RenderProxyBox {
  _RenderBoundsProbe(this.onPaint);

  VoidCallback onPaint;

  @override
  void paint(PaintingContext context, Offset offset) {
    super.paint(context, offset);
    onPaint();
  }
}
