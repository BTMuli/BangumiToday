part of 'playback_page.dart';

/// 章节导航固定在列表上方，列表高度同时受菜单可用空间限制。
class _PlaybackChapterMenu extends StatelessWidget {
  const _PlaybackChapterMenu({
    required this.navigation,
    required this.chapters,
  });

  final List<MenuFlyoutItemBase> navigation;
  final List<MenuFlyoutItemBase> chapters;

  @override
  Widget build(BuildContext context) {
    var menu = context.findAncestorWidgetOfExactType<MenuFlyout>()!;
    // MenuFlyout gives its items unbounded height inside its scroll view.
    // Restore the menu's height budget so only the chapter list can scroll.
    var maxHeight =
        ((menu.constraints?.maxHeight ?? double.infinity) -
                kDefaultMenuPadding.vertical)
            .clamp(0.0, double.infinity);
    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: maxHeight),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var item in navigation) item.build(context),
          Flexible(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 280),
              child: SingleChildScrollView(
                primary: false,
                physics: const ClampingScrollPhysics(),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [for (var item in chapters) item.build(context)],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 三态置顶图标：关闭空心、播放时空心加播放角标、始终置顶实心。
class _PlaybackOnTopIcon extends StatelessWidget {
  const _PlaybackOnTopIcon({required this.onTop, this.size = 19, this.color});

  final PlaybackOnTop onTop;
  final double size;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    var tint = onTop.pinned
        ? FluentTheme.of(context).accentColor
        : color ?? FluentTheme.of(context).accentColor;
    return SizedBox(
      width: size,
      height: size,
      child: Stack(
        clipBehavior: Clip.none,
        alignment: Alignment.center,
        children: [
          Icon(
            onTop == PlaybackOnTop.always
                ? material.Icons.push_pin
                : material.Icons.push_pin_outlined,
            size: size,
            color: tint,
          ),
          if (onTop == PlaybackOnTop.playing)
            Positioned(
              right: -1,
              bottom: -1,
              child: Icon(
                material.Icons.play_arrow_rounded,
                size: size * 0.55,
                color: tint,
              ),
            ),
        ],
      ),
    );
  }
}

String _playbackOnTopTooltip(PlaybackOnTop value) =>
    '窗口置顶：${value.label}（短按切换为${value.next.label}，长按选择模式）';

List<MenuFlyoutItemBase> _playbackOnTopItems(
  PlaybackWindowMode windowMode,
  Future<void> Function(Future<void> Function()) run,
) => [
  for (var mode in PlaybackOnTop.values)
    ToggleMenuFlyoutItem(
      text: _PlaybackMenuLabel(mode.label, description: mode.description),
      value: windowMode.onTop == mode,
      onChanged: (_) => unawaited(run(() => windowMode.setOnTop(mode))),
    ),
];

/// Shortcut hints follow the flyout's text colors, including disabled items.
class _PlaybackMenuShortcut extends StatelessWidget {
  const _PlaybackMenuShortcut(this.label, {this.enabled = true});

  final String label;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    var colors = FluentTheme.of(context).resources;
    return Text(
      label,
      style: TextStyle(
        color: enabled
            ? colors.textFillColorSecondary
            : colors.textFillColorDisabled,
        fontSize: 12,
        fontWeight: FontWeight.w500,
        height: 1.2,
      ),
    );
  }
}

/// A quick rate picker; all playback options are available in the top bar.
class _PlaybackRateButton extends StatelessWidget {
  const _PlaybackRateButton({required this.player, required this.onPressed});

  final Player player;
  final ValueChanged<BuildContext> onPressed;

  @override
  Widget build(BuildContext context) => Tooltip(
    message: '播放速度',
    child: material.TextButton(
      key: const ValueKey('playback-rate'),
      style: material.TextButton.styleFrom(
        foregroundColor: Colors.white,
        minimumSize: const Size(64, 36),
        padding: const EdgeInsets.symmetric(horizontal: 8),
      ),
      onPressed: () => onPressed(context),
      child: StreamBuilder<double>(
        stream: player.stream.rate,
        initialData: player.state.rate,
        builder: (_, rate) => Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '${PlaybackRateMemory.label(rate.data ?? 1.0)}×',
              style: const TextStyle(fontSize: 12),
            ),
            const SizedBox(width: 5),
            const Icon(material.Icons.speed_rounded, size: 18),
          ],
        ),
      ),
    ),
  );
}

class _PlaybackHiResButton extends StatelessWidget {
  const _PlaybackHiResButton({required this.store, required this.onPressed});

  final PlaybackStore store;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    var hiRes = store.hiRes;
    var clickable = hiRes.available || hiRes.requested;
    var color = hiRes.active
        ? FluentTheme.of(context).accentColor
        : hiRes.requested && hiRes.available
        ? const Color(0xFFFFE27A)
        : Colors.white.withValues(alpha: clickable ? 1 : 0.4);
    return Tooltip(
      message: hiRes.tooltip,
      child: Semantics(
        label: hiRes.status,
        toggled: hiRes.requested,
        child: material.TextButton(
          key: const ValueKey('playback-hires'),
          style: material.TextButton.styleFrom(
            foregroundColor: color,
            disabledForegroundColor: color,
            backgroundColor: hiRes.active
                ? color.withValues(alpha: 0.15)
                : Colors.transparent,
            minimumSize: const Size(52, 36),
            padding: const EdgeInsets.symmetric(horizontal: 8),
          ),
          onPressed: clickable ? onPressed : null,
          child: const Text(
            'HiRes',
            style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
          ),
        ),
      ),
    );
  }
}

/// A locally controlled volume slider keeps the displayed value in step with
/// the pointer while the player processes volume changes asynchronously.
class _PlaybackVolumeControl extends StatefulWidget {
  const _PlaybackVolumeControl({
    super.key,
    required this.player,
    required this.sliderWidth,
    required this.onMute,
    required this.onVolume,
    required this.onInteraction,
  });

  final Player player;
  final double sliderWidth;
  final VoidCallback onMute;
  final ValueChanged<double> onVolume;
  final VoidCallback onInteraction;

  @override
  State<_PlaybackVolumeControl> createState() => _PlaybackVolumeControlState();
}

class _PlaybackVolumeControlState extends State<_PlaybackVolumeControl> {
  final _sliderFocus = FocusNode(canRequestFocus: false, skipTraversal: true);
  double? _dragVolume;

  @override
  void dispose() {
    _sliderFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => StreamBuilder<double>(
    stream: widget.player.stream.volume,
    initialData: widget.player.state.volume,
    builder: (context, snapshot) {
      var volume = _dragVolume ?? snapshot.data ?? widget.player.state.volume;
      var sliderValue = volume.clamp(0.0, 100.0);
      var accent = FluentTheme.of(context).accentColor;
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Tooltip(
            message: volume == 0 ? '恢复音量（M）' : '静音（M）',
            child: material.IconButton(
              padding: const EdgeInsets.all(6),
              constraints: const BoxConstraints(minWidth: 34, minHeight: 36),
              iconSize: 22,
              color: Colors.white,
              onPressed: widget.onMute,
              icon: Icon(
                volume == 0
                    ? material.Icons.volume_off_rounded
                    : volume < 50
                    ? material.Icons.volume_down_rounded
                    : material.Icons.volume_up_rounded,
              ),
            ),
          ),
          SizedBox(
            width: widget.sliderWidth,
            child: material.SliderTheme(
              data: material.SliderTheme.of(context).copyWith(
                trackHeight: 3,
                activeTrackColor: accent,
                inactiveTrackColor: material.Colors.white24,
                trackShape: const material.RoundedRectSliderTrackShape(),
                thumbColor: accent,
                thumbShape: const material.RoundSliderThumbShape(
                  enabledThumbRadius: 5,
                  elevation: 0,
                  pressedElevation: 0,
                ),
                overlayColor: Colors.transparent,
                valueIndicatorShape:
                    const material.RoundedRectSliderValueIndicatorShape(),
                valueIndicatorColor: const Color(0xF21A1A1E),
                valueIndicatorTextStyle: const TextStyle(
                  color: Colors.white,
                  fontSize: 12,
                ),
              ),
              child: material.Slider(
                focusNode: _sliderFocus,
                value: sliderValue,
                min: 0,
                max: 100,
                padding: const EdgeInsets.symmetric(horizontal: 6),
                label: '${volume.round()}%',
                semanticFormatterCallback: (value) => '音量 ${value.round()}%',
                showValueIndicator: material.ShowValueIndicator.onDrag,
                onChangeStart: (value) {
                  setState(() => _dragVolume = value);
                  widget.onInteraction();
                },
                onChanged: (value) {
                  if (_dragVolume != null) setState(() => _dragVolume = value);
                  widget.onVolume(value);
                  widget.onInteraction();
                },
                onChangeEnd: (_) {
                  setState(() => _dragVolume = null);
                  widget.onInteraction();
                },
              ),
            ),
          ),
        ],
      );
    },
  );
}
