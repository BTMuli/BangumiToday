// Package imports:
import 'package:fluent_ui/fluent_ui.dart';
import 'package:path/path.dart' as path;

// Project imports:
import '../../models/playback/playback_item.dart';
import '../../ui/bt_select.dart';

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
    var items = {for (var item in widget.items) item.key: item}.values;
    var names = <String, int>{};
    for (var item in items) {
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
                itemCount: widget.files.length,
                separatorBuilder: (_, _) => const SizedBox(height: 16),
                itemBuilder: (context, index) {
                  var file = widget.files[index];
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Tooltip(
                        message: file,
                        child: Text(
                          path.basename(file),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const SizedBox(height: 6),
                      BtSelect<String>(
                        value: _selected[file] ?? '',
                        isExpanded: true,
                        items: [
                          const ComboBoxItem(value: '', child: Text('跳过')),
                          for (var item in items)
                            ComboBoxItem(
                              value: item.key,
                              child: Tooltip(
                                message: item.filePath,
                                child: Text(
                                  names[path.basename(item.filePath)]! > 1
                                      ? item.filePath
                                      : path.basename(item.filePath),
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            ),
                        ],
                        onChanged: (value) => setState(() {
                          if (value == null || value.isEmpty) {
                            _selected.remove(file);
                          } else {
                            _selected[file] = value;
                          }
                        }),
                      ),
                    ],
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
