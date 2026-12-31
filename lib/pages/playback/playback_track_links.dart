part of 'playback_page.dart';

Map<String, String> _trackNames(
  Player player,
  PlaybackStore store,
  bool audio,
) {
  var tracks = player.state.tracks;
  return {
    if (audio) ...{
      for (var track in tracks.audio)
        if (track.id != 'auto' && track.id != 'no')
          track.id: playbackAudioLabel(track).compact,
    } else
      for (var track in tracks.subtitle)
        if (track.id != 'auto' && track.id != 'no')
          track.id: store.subtitleLabel(track).compact,
  };
}

Map<String, String> _linksFrom(PlaybackStore store, bool audio) => audio
    ? store.trackLinks
    : {for (var link in store.trackLinks.entries) link.value: link.key};

List<MenuFlyoutItemBase> _playbackTrackItems(
  Player player,
  PlaybackStore store,
  Future<void> Function(Future<void> Function()) run,
  void Function(bool, String) editLink, {
  required bool audio,
}) {
  var state = player.state;
  var automatic = audio ? store.automaticAudioTracks : store.automaticSubtitles;
  var selected = audio ? state.track.audio.id : state.track.subtitle.id;
  var links = _linksFrom(store, audio);
  var targets = _trackNames(player, store, !audio);
  var kind = audio ? '字幕' : '音轨';
  var matches = <String, List<String>>{};
  for (var pair in store.automaticTrackMatches.entries) {
    var id = audio ? pair.key : pair.value;
    var target = audio ? pair.value : pair.key;
    if (targets.containsKey(target)) {
      (matches[id] ??= []).add(target);
    }
  }

  MenuFlyoutItemBase item(String id, Widget text, Future<void> Function() set) {
    var canLink = id != 'auto' && id != 'no' && targets.isNotEmpty;
    var linked = links[id];
    var paired = linked != null ? [linked] : matches[id] ?? const <String>[];
    var status = linked != null
        ? _TrackLinkStatus.linked
        : _TrackLinkStatus.automatic;
    var file = audio ? null : store.subtitlePath(id);
    var hint = [
      if (canLink && paired.isEmpty) '未链接 · 点击加号选择$kind',
      if (canLink && paired.isNotEmpty && linked == null) '点击加号手动链接',
      if (linked != null) '点击链条修改或解除链接',
      ?file,
    ].join('\n');
    return MenuFlyoutItemBuilder(
      builder: (context) {
        var theme = FluentTheme.of(context);
        var secondary = theme.resources.textFillColorSecondary;
        var color = paired.isEmpty
            ? secondary
            : theme.accentColor.defaultBrushFor(theme.brightness);
        var tile = ToggleMenuFlyoutItem(
          text: text,
          value: automatic ? id == 'auto' : selected == id,
          onChanged: (_) => unawaited(run(set)),
          trailing: canLink
              ? Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (paired.isNotEmpty) status.badge(theme),
                    IconButton(
                      icon: Icon(
                        linked == null
                            ? material.Icons.add
                            : material.Icons.link,
                        size: 16,
                        semanticLabel: linked == null ? '链接$kind' : '修改$kind链接',
                        color: color,
                      ),
                      onPressed: () => editLink(audio, id),
                    ),
                  ],
                )
              : null,
        ).build(context);
        if (hint.isEmpty) return tile;
        return Tooltip(
          richMessage: TextSpan(
            children: [
              for (var target in paired) ...[
                TextSpan(
                  text: '${status.label}$kind #$target',
                  style: TextStyle(color: color, fontWeight: FontWeight.w600),
                ),
                TextSpan(text: ' · ${targets[target]}\n'),
              ],
              TextSpan(
                text: hint,
                style: TextStyle(color: secondary),
              ),
            ],
          ),
          child: tile,
        );
      },
    );
  }

  return [
    if (audio)
      for (var track in state.tracks.audio)
        item(
          track.id,
          _playbackAudioMenuLabel(player, track, automatic: automatic),
          () => store.setAudioTrack(track),
        )
    else
      for (var track in state.tracks.subtitle)
        item(
          track.id,
          _playbackSubtitleMenuLabel(player, track, store),
          () => store.setSubtitleTrack(track),
        ),
  ];
}

enum _TrackLinkStatus {
  automatic('自动匹配'),
  linked('已链接');

  const _TrackLinkStatus(this.label);
  final String label;

  Widget badge(FluentThemeData theme) {
    var accent = theme.accentColor.defaultBrushFor(theme.brightness);
    var filled = this == linked;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
      decoration: BoxDecoration(
        color: filled ? accent : accent.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(BTRadius.small),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 11,
          height: 1.25,
          fontWeight: FontWeight.w600,
          color: filled ? theme.resources.textOnAccentFillColorPrimary : accent,
        ),
      ),
    );
  }
}

extension _PlaybackTrackLinkActions on _PlaybackVideoControlsState {
  void _editTrackLink(bool audio, String id) {
    var store = widget.store;
    var session = store.sessionId;
    var names = _trackNames(widget.player, store, audio);
    var targets = _trackNames(widget.player, store, !audio);
    var linked = _linksFrom(store, audio)[id];
    var owners = _linksFrom(store, !audio);
    var kind = audio ? '字幕' : '音轨';
    var source = audio ? '音轨' : '字幕';
    if (!names.containsKey(id) || targets.isEmpty) return;
    widget.overlay.closeMenus();
    unawaited(
      widget.run(() async {
        var selected = linked;
        var result = await showDialog<String>(
          context: context,
          barrierDismissible: true,
          dismissWithEsc: false,
          builder: (context) => StatefulBuilder(
            builder: (context, update) => ContentDialog(
              constraints: const BoxConstraints(maxWidth: 480),
              title: Text('链接$kind'),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    '$source #$id · ${names[id]}',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 12),
                  Flexible(
                    child: ListView(
                      shrinkWrap: true,
                      children: [
                        for (var target in targets.entries)
                          FlyoutListTile(
                            tooltip: target.value,
                            trailing: linked == target.key
                                ? _TrackLinkStatus.linked.badge(
                                    FluentTheme.of(context),
                                  )
                                : null,
                            selected: selected == target.key,
                            text: _PlaybackMenuLabel(
                              '#${target.key} · ${target.value}',
                              description:
                                  owners[target.key] != null &&
                                      owners[target.key] != id
                                  ? '将替换与$source #${owners[target.key]} 的链接'
                                  : null,
                            ),
                            onPressed: () =>
                                update(() => selected = target.key),
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                  const Text('同目录的其他视频在轨道匹配时也会沿用此链接。'),
                ],
              ),
              actions: [
                if (linked != null)
                  Button(
                    onPressed: () => Navigator.pop(context, ''),
                    child: const Text('解除链接'),
                  ),
                Button(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('取消'),
                ),
                FilledButton(
                  onPressed: selected == null || selected == linked
                      ? null
                      : () => Navigator.pop(context, selected),
                  child: const Text('链接'),
                ),
              ],
            ),
          ),
        );
        if (result == null || !mounted) return;
        if (result.isEmpty) {
          await store.setTrackLink(session, audio ? id : linked!, null);
        } else {
          await store.setTrackLink(
            session,
            audio ? id : result,
            audio ? result : id,
          );
        }
      }),
    );
  }
}
