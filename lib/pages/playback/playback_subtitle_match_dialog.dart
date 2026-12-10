// Package imports:
import 'package:fluent_ui/fluent_ui.dart';
import 'package:path/path.dart' as path;

// Project imports:
import '../../models/playback/playback_item.dart';

class PlaybackSubtitleMatchDialog extends StatefulWidget {
  const PlaybackSubtitleMatchDialog({
    super.key,
    required this.files,
    required this.items,
    required this.matchedFiles,
  });

  final List<String> files;
  final List<PlaybackItem> items;
  final int matchedFiles;

  @override
  State<PlaybackSubtitleMatchDialog> createState() =>
      _PlaybackSubtitleMatchDialogState();
}

class _PlaybackSubtitleMatchDialogState
    extends State<PlaybackSubtitleMatchDialog> {
  final _selected = <String, String>{};

  void _submit() {
    var matches = <String, List<String>>{};
    for (var entry in _selected.entries) {
      matches.putIfAbsent(entry.value, () => []).add(entry.key);
    }
    Navigator.of(context).pop(matches);
  }

  @override
  Widget build(BuildContext context) {
    var items = {for (var item in widget.items) item.key: item};
    var names = <String, int>{};
    for (var item in items.values) {
      var name = path.basename(item.filePath);
      names[name] = (names[name] ?? 0) + 1;
    }
    var imported = widget.matchedFiles;
    return ContentDialog(
      constraints: const BoxConstraints(maxWidth: 760),
      title: const Text('手动匹配字幕'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '${widget.files.length} 个字幕未能自动匹配，请选择对应视频。'
            '${imported == 0 ? '' : '已自动导入 $imported 个字幕。'}',
          ),
          const SizedBox(height: 16),
          ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(context).height * 0.55,
            ),
            child: SizedBox(
              width: double.maxFinite,
              child: ListView.separated(
                shrinkWrap: true,
                padding: const EdgeInsets.only(right: 8),
                itemCount: widget.files.length,
                separatorBuilder: (_, _) => const SizedBox(height: 4),
                itemBuilder: (context, index) {
                  var file = widget.files[index];
                  return _SubtitleMatchRow(
                    key: ValueKey(file),
                    file: file,
                    items: items,
                    nameCounts: names,
                    selectedKey: _selected[file],
                    onSelected: (value) => setState(() {
                      if (value.isEmpty) {
                        _selected.remove(file);
                      } else {
                        _selected[file] = value;
                      }
                    }),
                  );
                },
              ),
            ),
          ),
        ],
      ),
      actions: [
        Button(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('跳过剩余字幕'),
        ),
        FilledButton(
          onPressed: _selected.isEmpty ? null : _submit,
          child: Text('导入所选字幕（${_selected.length}）'),
        ),
      ],
    );
  }
}

class _SubtitleMatchRow extends StatefulWidget {
  const _SubtitleMatchRow({
    super.key,
    required this.file,
    required this.items,
    required this.nameCounts,
    required this.selectedKey,
    required this.onSelected,
  });

  final String file;
  final Map<String, PlaybackItem> items;
  final Map<String, int> nameCounts;
  final String? selectedKey;
  final ValueChanged<String> onSelected;

  @override
  State<_SubtitleMatchRow> createState() => _SubtitleMatchRowState();
}

class _SubtitleMatchRowState extends State<_SubtitleMatchRow> {
  final _controller = FlyoutController();
  bool _open = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _showVideos() async {
    if (_open) return;
    setState(() => _open = true);
    try {
      var selected = await _controller.showFlyout<String>(
        autoModeConfiguration: FlyoutAutoConfiguration(
          preferredMode: FlyoutPlacementMode.bottomRight,
          autoAvailableSpace: (44.0 * (widget.items.length + 1)).clamp(
            80.0,
            320.0,
          ),
        ),
        additionalOffset: 6,
        forceAvailableSpace: true,
        builder: (context) => MenuFlyout(
          constraints: const BoxConstraints(maxWidth: 600, maxHeight: 320),
          items: [
            _option(context, '', '跳过此字幕'),
            for (var item in widget.items.values)
              _option(
                context,
                item.key,
                widget.nameCounts[path.basename(item.filePath)] == 1
                    ? path.basename(item.filePath)
                    : item.filePath,
                fullPath: item.filePath,
              ),
          ],
        ),
      );
      if (mounted && selected != null) widget.onSelected(selected);
    } finally {
      if (mounted) setState(() => _open = false);
    }
  }

  MenuFlyoutItem _option(
    BuildContext context,
    String value,
    String label, {
    String? fullPath,
  }) {
    var selected = value == (widget.selectedKey ?? '');
    var text = Text(label, maxLines: 2, overflow: TextOverflow.ellipsis);
    return MenuFlyoutItem(
      text: fullPath == null ? text : Tooltip(message: fullPath, child: text),
      selected: selected,
      trailing: selected ? const Icon(FluentIcons.check_mark, size: 12) : null,
      closeAfterClick: false,
      onPressed: () => Navigator.of(context).pop(value),
    );
  }

  @override
  Widget build(BuildContext context) {
    var video = widget.items[widget.selectedKey];
    var label = video == null ? '选择视频' : path.basename(video.filePath);
    return Row(
      children: [
        Expanded(
          flex: 6,
          child: Tooltip(
            message: widget.file,
            child: Text(
              path.basename(widget.file),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          flex: 5,
          child: FlyoutTarget(
            controller: _controller,
            child: Semantics(
              expanded: _open,
              child: Tooltip(
                message: video?.filePath ?? label,
                child: HyperlinkButton(
                  focusable: false,
                  onPressed: _showVideos,
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Icon(
                        _open
                            ? FluentIcons.chevron_up
                            : FluentIcons.chevron_down,
                        size: 10,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}
