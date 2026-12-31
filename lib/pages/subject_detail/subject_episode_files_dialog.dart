// Dart imports:
import 'dart:async';

// Flutter imports:
import 'package:flutter/rendering.dart';

// Package imports:
import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as path;

// Project imports:
import '../../core/services/download_directory.dart';
import '../../core/services/file_service.dart';
import '../../core/theme/bt_theme.dart';
import '../../core/utils/playback_episode_files.dart';
import '../../core/utils/playback_paths.dart';
import '../../data/repositories/episode_mark_gateway_impl.dart';
import '../../data/repositories/playback_subjects_impl.dart';
import '../../models/bangumi/bangumi_enum.dart';
import '../../models/bangumi/bangumi_model.dart';
import '../../models/database/app_bmf_model.dart';
import '../../models/playback/playback_episode_link.dart';
import '../../models/playback/playback_item.dart';
import '../../providers/app_providers.dart';
import '../../providers/playback_episode_link_providers.dart';
import '../../providers/subject_playback_providers.dart';
import '../../ui/bt_dialog.dart';
import '../playback/playback_actions.dart';
import 'subject_episode_rules_dialog.dart';

part 'subject_episode_files_dialog/widgets.dart';

Future<bool> confirmDirectoryReassignment(
  BuildContext context,
  AppBmfModel owner,
  List<String> files,
) async {
  var title = owner.title?.trim() ?? '';
  var source = title.isEmpty
      ? '条目 #${owner.subject}'
      : '《$title》 #${owner.subject}';
  return await showDialog<bool>(
        context: context,
        barrierDismissible: true,
        builder: (context) => ContentDialog(
          title: const Text('更改视频归属'),
          content: SingleChildScrollView(
            child: Text(
              '以下 ${files.length} 个视频位于$source 的下载目录中。'
              '确定改为关联当前条目吗？文件将保留在原位置。\n\n${files.join('\n')}',
            ),
          ),
          actions: [
            Button(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('更改归属'),
            ),
          ],
        ),
      ) ??
      false;
}

String subjectFileEpisodeLabel(BangumiEpisode episode) {
  var number = episode.sort == episode.sort.truncateToDouble()
      ? episode.sort.toInt().toString()
      : episode.sort.toString();
  var name = episode.nameCn.isEmpty ? episode.name : episode.nameCn;
  return '${episode.type.label} $number${name.isEmpty ? '' : ' · $name'}';
}

Future<void> showSubjectEpisodeFiles(
  BuildContext context, {
  required int subject,
  required BangumiEpisode episode,
}) => _showSubjectFileAssociation(context, subject: subject, episode: episode);

/// 拖入时返回是否关联到剧集，显式排除返回 false，关闭对话框返回 null。
Future<bool?> showSubjectFileEpisodes(
  BuildContext context, {
  required int subject,
  required String filePath,
  bool fromDrop = false,
  bool external = false,
}) => _showSubjectFileAssociation(
  context,
  subject: subject,
  filePath: filePath,
  fromDrop: fromDrop,
  external: external,
);

Future<bool?> _showSubjectFileAssociation(
  BuildContext context, {
  required int subject,
  BangumiEpisode? episode,
  String? filePath,
  bool fromDrop = false,
  bool external = false,
}) => showDialog<bool>(
  context: context,
  barrierDismissible: true,
  builder: (_) => _SubjectEpisodeFilesDialog(
    subject: subject,
    episode: episode,
    filePath: filePath,
    fromDrop: fromDrop,
    external: external,
  ),
);

/// Both chapter and local-file entry points edit the same durable links.
class _SubjectEpisodeFilesDialog extends ConsumerStatefulWidget {
  const _SubjectEpisodeFilesDialog({
    required this.subject,
    this.episode,
    this.filePath,
    this.fromDrop = false,
    this.external = false,
  }) : assert((episode != null) != (filePath != null));

  final int subject;
  final BangumiEpisode? episode;
  final String? filePath;
  final bool fromDrop;
  final bool external;

  @override
  ConsumerState<_SubjectEpisodeFilesDialog> createState() =>
      _SubjectEpisodeFilesDialogState();
}

class _SubjectEpisodeFilesDialogState
    extends ConsumerState<_SubjectEpisodeFilesDialog> {
  final _files = <String, String>{};
  final _automaticFiles = <String>{};
  final _listScrollController = ScrollController();
  (String?, int, int, double, double, double)? _revealSignature;
  (int?, int, double, double, TextScaler)? _episodeRevealSignature;
  GlobalKey? _selectedEpisodeTileKey;
  static const _fileRowExtent = 64.0;
  String? _directory;
  String? _selectedFile;
  int? _selectedEpisode;
  bool _loadingFiles = true;
  bool _busy = false;
  String? _error;

  bool get _editingFile => widget.filePath != null;

  @override
  void initState() {
    super.initState();
    _selectedEpisode = widget.episode?.id;
    _selectedFile = widget.filePath;
    if (widget.filePath != null) _addFile(widget.filePath!);
    unawaited(_loadFiles());
  }

  @override
  void dispose() {
    _listScrollController.dispose();
    super.dispose();
  }

  void _revealSelectedRow(
    String? key,
    int index,
    int count,
    double rowExtent,
    double viewportHeight, {
    double topPadding = 0,
  }) {
    var signature = (key, index, count, rowExtent, viewportHeight, topPadding);
    if (_revealSignature == signature) return;
    _revealSignature = signature;
    if (index < 0) return;
    // Lazy lists have not built distant rows; use their exact fixed extent.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          _revealSignature != signature ||
          !_listScrollController.hasClients) {
        return;
      }
      var position = _listScrollController.position;
      if (!position.hasContentDimensions) return;
      var top = topPadding + index * rowExtent;
      if (top >= position.pixels &&
          top + rowExtent <= position.pixels + position.viewportDimension) {
        return;
      }
      var offset = top - (position.viewportDimension - rowExtent) / 2;
      _listScrollController.jumpTo(
        offset.clamp(position.minScrollExtent, position.maxScrollExtent),
      );
    });
  }

  GlobalKey? _revealEpisodeTile(
    int? selected,
    int count,
    BoxConstraints constraints,
    TextScaler textScaler,
  ) {
    if (_episodeRevealSignature?.$1 != selected) {
      _selectedEpisodeTileKey = selected == null ? null : GlobalKey();
    }
    var key = _selectedEpisodeTileKey;
    var signature = (
      selected,
      count,
      constraints.maxWidth,
      constraints.maxHeight,
      textScaler,
    );
    if (_episodeRevealSignature == signature) return key;
    _episodeRevealSignature = signature;
    if (key == null) return null;
    // Wrap determines rows from actual button widths, so reveal the selected
    // render box rather than estimating its row from a fixed column count.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          _episodeRevealSignature != signature ||
          !_listScrollController.hasClients) {
        return;
      }
      var target = key.currentContext?.findRenderObject();
      if (target is! RenderBox || !target.attached || !target.hasSize) return;
      var viewport = RenderAbstractViewport.maybeOf(target);
      if (viewport == null) return;
      var position = _listScrollController.position;
      if (!position.hasContentDimensions) return;
      var top = viewport.getOffsetToReveal(target, 0).offset;
      var bottom = viewport.getOffsetToReveal(target, 1).offset;
      if (top >= position.pixels && bottom <= position.pixels) return;
      position.jumpTo(
        ((top + bottom) / 2).clamp(
          position.minScrollExtent,
          position.maxScrollExtent,
        ),
      );
    });
    return key;
  }

  void _selectEpisode(int? episode) {
    if (_busy || episode == null) return;
    setState(() {
      _selectedEpisode = episode;
    });
  }

  void _addFile(String file) {
    if (PlaybackPaths.isVideo(file)) {
      _files[PlaybackItem.pathKey(file)] = file;
    }
  }

  Future<void> _loadFiles() async {
    setState(() {
      _loadingFiles = true;
      _error = null;
    });
    try {
      if (_editingFile) {
        // The fixed file only needs its saved link; do not scan other files.
        var links = await ref.read(playbackEpisodeLinksProvider).readAll();
        if (!mounted) return;
        var linked = links[PlaybackItem.pathKey(widget.filePath!)];
        setState(() {
          _selectedEpisode = linked?.subject == widget.subject
              ? linked!.episode ?? 0
              : null;
        });
        return;
      }
      var repository = ref.read(bmfRepositoryProvider);
      var storage = ref.read(playbackEpisodeLinksProvider);
      var model = await repository.read(widget.subject);
      var directory = model?.download;
      var files = <String>[];
      if (directory != null && directory.isNotEmpty) {
        try {
          files = [
            for (var file in await BTFileTool().getFileNames(
              directory,
              recursive: true,
            ))
              if (PlaybackPaths.isVideo(file))
                PlaybackPaths.resolveTaskPath(directory, file),
          ];
        } catch (_) {
          if (mounted) _error = '读取下载目录失败，可手动选择视频文件';
        }
      }
      var links = await storage.readAll();
      if (!mounted) return;
      setState(() {
        _directory = directory;
        _files.clear();
        _automaticFiles.clear();
        if (_selectedFile != null) _addFile(_selectedFile!);
        for (var file in files) {
          _addFile(file);
          _automaticFiles.add(PlaybackItem.pathKey(file));
        }
        for (var link in links.values) {
          if (link.subject == widget.subject) _addFile(link.filePath);
        }
        _selectedFile ??= links.values
            .where(
              (link) =>
                  link.subject == widget.subject &&
                  link.episode == widget.episode!.id,
            )
            .firstOrNull
            ?.filePath;
      });
    } catch (error) {
      if (mounted) setState(() => _error = '加载文件关联失败：$error');
    } finally {
      if (mounted) setState(() => _loadingFiles = false);
    }
  }

  void _selectFile(String file) {
    setState(() {
      _selectedFile = file;
      _selectedEpisode = widget.episode!.id;
    });
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
    } catch (error) {
      if (mounted) setState(() => _error = error.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _pickFile() async {
    var file = await pickPlaybackFile();
    if (file == null || !mounted) return;
    _addFile(file.path);
    _selectFile(file.path);
  }

  Future<void> _save() async {
    var file = _selectedFile!;
    var episode = _selectedEpisode == 0 ? null : _selectedEpisode!;
    var storage = ref.read(playbackEpisodeLinksProvider);
    var links = await storage.readAll();
    var rules = await storage.readRules();
    if (!mounted) return;
    var key = PlaybackItem.pathKey(file);
    var existing = links[key];
    var removing = widget.episode != null && episode == null;
    if (removing) {
      var chapters = ref
          .read(subjectFileEpisodesProvider(widget.subject))
          .value;
      var current = resolvePlaybackEpisodeFiles(
        subject: widget.subject,
        files:
            _automaticFiles.contains(key) || existing?.subject == widget.subject
            ? [file]
            : const [],
        episodes: (chapters ?? const <BangumiEpisode>[]).map(
          episodeMarkChapter,
        ),
        manualLinks: links,
        rules: rules,
      )[key];
      if (current?.episode != widget.episode!.id) {
        setState(() {
          _selectedEpisode = widget.episode!.id;
          _error = '文件关联已变化，未移除；请重新选择。';
        });
        return;
      }
    }
    if (existing == null) {
      var directories = PlaybackDownloadDirectories(
        await ref.read(bmfRepositoryProvider).readAll(),
      );
      if (!mounted) return;
      var owner = directories.ownerOf(file);
      if (owner != null && owner.subject != widget.subject) {
        var confirmed = await confirmDirectoryReassignment(context, owner, [
          file,
        ]);
        if (!confirmed || !mounted) return;
      }
    } else if (existing.subject != widget.subject ||
        (episode != null &&
            existing.episode != null &&
            existing.episode != episode)) {
      var confirmed = await showConfirm(
        context,
        title: '修改文件关联',
        content:
            '该文件已关联${existing.subject != widget.subject ? '其他条目' : '其他剧集'}，'
            '确定改为${episode == null ? '不匹配' : '当前剧集'}吗？',
      );
      if (!confirmed || !mounted) return;
    }
    await storage.write(
      PlaybackEpisodeLink(
        filePath: file,
        subject: widget.subject,
        episode: episode,
      ),
    );
    if (mounted &&
        widget.fromDrop &&
        ModalRoute.of(context)?.isCurrent == true) {
      Navigator.of(context).pop(episode != null);
      return;
    }
    if (mounted && removing) {
      setState(() {
        _selectedFile = null;
        _selectedEpisode = widget.episode!.id;
      });
    }
  }

  void _removeEpisodeFile(String file) {
    if (_busy) return;
    setState(() {
      _selectedFile = file;
      _selectedEpisode = 0;
    });
  }

  Future<void> _chooseDirectory() async {
    var directory = await pickDownloadDirectory(
      context,
      currentPath: _directory,
      requireWrite: false,
    );
    if (directory == null || !mounted) return;
    var repository = ref.read(bmfRepositoryProvider);
    if (await repository.checkDir(directory, excludeSubject: widget.subject)) {
      throw StateError('该目录已被其他条目使用');
    }
    var model =
        await repository.read(widget.subject) ??
        AppBmfModel(subject: widget.subject);
    await repository.write(model.copyWith(download: directory));
    if (mounted) await _loadFiles();
  }

  @override
  Widget build(BuildContext context) {
    var chapterData = ref.watch(subjectFileEpisodesProvider(widget.subject));
    var episodes = chapterData.value ?? const <BangumiEpisode>[];
    var linkData = ref.watch(playbackEpisodeLinkSnapshotProvider);
    var links = linkData.value ?? const <String, PlaybackEpisodeLink>{};
    var ruleData = ref.watch(playbackEpisodeRuleSnapshotProvider);
    var rules = ref.watch(subjectEpisodeRulesProvider(widget.subject));
    var matched = resolvePlaybackEpisodeFiles(
      subject: widget.subject,
      files: _editingFile
          ? [widget.filePath!]
          : _files.values.where(
              (file) =>
                  _automaticFiles.contains(PlaybackItem.pathKey(file)) ||
                  links[PlaybackItem.pathKey(file)]?.subject == widget.subject,
            ),
      episodes: episodes.map(episodeMarkChapter),
      manualLinks: links,
      rules: rules,
    );
    var linkedFiles = matched.values.where(
      (link) => _editingFile || link.episode == widget.episode!.id,
    );
    var files =
        <String, String>{
          ..._files,
          for (var link in linkedFiles) link.key: link.filePath,
        }.values.toList()..sort((a, b) {
          if (!_editingFile) {
            bool belongs(String file) {
              return matched[PlaybackItem.pathKey(file)]?.episode ==
                  widget.episode!.id;
            }

            var order = (belongs(a) ? 0 : 1).compareTo(belongs(b) ? 0 : 1);
            if (order != 0) return order;
          }
          return PlaybackPaths.naturalCompare(a, b);
        });
    // A chapter opened for playback immediately selects its inferred file.
    var selected =
        _selectedFile ??
        (_editingFile ? widget.filePath : linkedFiles.firstOrNull?.filePath);
    var linked = selected == null
        ? null
        : links[PlaybackItem.pathKey(selected)];
    var selectedEpisode =
        _selectedEpisode ??
        (linked?.subject == widget.subject && linked!.excluded
            ? 0
            : selected == null
            ? null
            : matched[PlaybackItem.pathKey(selected)]?.episode);
    var validEpisode =
        selectedEpisode == 0 || episodes.any((e) => e.id == selectedEpisode);
    var effective = selected == null
        ? null
        : matched[PlaybackItem.pathKey(selected)];
    var failedMatch =
        _editingFile &&
            selected != null &&
            effective == null &&
            !chapterData.isLoading &&
            !chapterData.hasError &&
            !linkData.isLoading &&
            !linkData.hasError &&
            !ruleData.isLoading &&
            !ruleData.hasError
        ? resolvePlaybackEpisodeFile(
            subject: widget.subject,
            file: selected,
            episodes: episodes.map(episodeMarkChapter),
            manualLink: linked,
            rules: rules,
          ).reason
        : null;
    // 拖入的文件可能不在下载目录中，新增规则命中后仍需保存文件关联。
    var unchanged = selectedEpisode == 0
        ? linked?.subject == widget.subject && linked!.excluded
        : effective != null &&
              effective.episode == selectedEpisode &&
              (!(widget.fromDrop || widget.external) || linked != null);
    var loading =
        _loadingFiles ||
        chapterData.isLoading ||
        linkData.isLoading ||
        ruleData.isLoading;
    var rowExtent = MediaQuery.textScalerOf(
      context,
    ).scale(_fileRowExtent).clamp(_fileRowExtent, double.infinity);
    var canSave =
        !_busy &&
        !loading &&
        !chapterData.hasError &&
        !linkData.hasError &&
        !ruleData.hasError &&
        selected != null &&
        validEpisode &&
        !unchanged;
    var excludedCount = files.where((file) {
      var link = links[PlaybackItem.pathKey(file)];
      return link?.subject == widget.subject && link!.excluded;
    }).length;
    var unmatchedCount = files.length - matched.length - excludedCount;
    var canChoose = !_busy && !loading;
    var canSelectEpisode =
        canChoose &&
        !chapterData.hasError &&
        !linkData.hasError &&
        !ruleData.hasError;
    var pendingRemoval =
        !_editingFile && selected != null && selectedEpisode == 0;
    var canRemove =
        canSelectEpisode &&
        !_editingFile &&
        (pendingRemoval || effective?.episode == widget.episode!.id);
    // Only the list scrolls; surrounding controls retain their positions.
    var body = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_editingFile) ...[
          Text(
            '选择该文件对应的剧集；附加内容可选择“不匹配”。',
            style: BTTypography.caption(context),
          ),
          const SizedBox(height: 16),
          _buildEpisodeToolbar(
            episodes.length,
            selectedEpisode,
            enabled: canSelectEpisode,
          ),
          const SizedBox(height: 8),
          if (loading) ...[const ProgressBar(), const SizedBox(height: 8)],
        ] else ...[
          Text('选择文件关联到本集；一集可关联多个文件。', style: BTTypography.caption(context)),
          const SizedBox(height: 16),
          _buildDirectoryBar(canChoose),
          const SizedBox(height: 16),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text('视频文件', style: BTTypography.bodyStrong(context)),
              if (files.isNotEmpty) ...[
                _fileBadge('已匹配 ${linkedFiles.length}', highlighted: true),
                if (unmatchedCount > 0) _fileBadge('未匹配 $unmatchedCount'),
                if (excludedCount > 0) _fileBadge('不匹配 $excludedCount'),
                Tooltip(
                  message: pendingRemoval ? '撤销本次移除' : '移除选中文件与本集的关联，保存修正后生效',
                  child: Button(
                    onPressed: canRemove
                        ? () => pendingRemoval
                              ? _selectEpisode(widget.episode!.id)
                              : _removeEpisodeFile(selected!)
                        : null,
                    child: _fileActionLabel(
                      pendingRemoval ? FluentIcons.undo : FluentIcons.remove,
                      pendingRemoval ? '撤销移除' : '移除关联',
                    ),
                  ),
                ),
                Button(
                  onPressed: canChoose ? () => _run(_pickFile) : null,
                  child: _fileActionLabel(FluentIcons.add, '添加文件'),
                ),
              ],
            ],
          ),
          const SizedBox(height: 8),
          if (loading) ...[const ProgressBar(), const SizedBox(height: 8)],
        ],
        Flexible(
          child: _editingFile
              ? _buildEpisodeGrid(
                  episodes,
                  validEpisode ? selectedEpisode : null,
                  effective?.episode,
                  linked,
                  rowExtent,
                  enabled: canSelectEpisode,
                )
              : files.isEmpty
              ? _buildEmptyFiles(loading, canChoose)
              : _buildFileList(
                  files,
                  selected,
                  links,
                  matched,
                  episodes,
                  rowExtent,
                ),
        ),
        if (_editingFile) ...[
          const SizedBox(height: 8),
          Text(
            selectedEpisode == 0 && !unchanged
                ? '已选择不匹配，保存修正后生效。'
                : unchanged
                ? linked == null
                      ? '自动匹配已生效，无需保存。'
                      : '当前关联已保存。'
                : selectedEpisode == null && failedMatch != null
                ? failedMatch
                : '选择剧集后保存关联。',
            style: BTTypography.caption(context),
          ),
        ],
        if (chapterData.hasError || linkData.hasError || ruleData.hasError) ...[
          const SizedBox(height: 12),
          _buildFileError(
            '加载关联数据失败：'
            '${chapterData.error ?? linkData.error ?? ruleData.error}',
            action: Button(
              onPressed: _busy
                  ? null
                  : () {
                      ref
                          .read(bangumiRepositoryProvider)
                          .invalidateEpisodeList(widget.subject);
                      ref.invalidate(
                        subjectFileEpisodesProvider(widget.subject),
                      );
                      ref.invalidate(playbackEpisodeLinkSnapshotProvider);
                      ref.invalidate(playbackEpisodeRuleSnapshotProvider);
                      unawaited(_loadFiles());
                    },
              child: const Text('重试'),
            ),
          ),
        ],
        if (_error != null) ...[
          const SizedBox(height: 12),
          _buildFileError(_error!),
        ],
      ],
    );
    return ContentDialog(
      constraints: BoxConstraints(
        maxWidth: _editingFile ? 560 : 720,
        maxHeight: MediaQuery.sizeOf(context).height * 0.9,
      ),
      title: _buildFilesHeader(),
      content: _editingFile
          ? body
          : RadioGroup<String>(
              groupValue: selected == null
                  ? null
                  : PlaybackItem.pathKey(selected),
              onChanged: (key) {
                if (_busy || key == null) return;
                var file = files.firstWhere(
                  (file) => PlaybackItem.pathKey(file) == key,
                );
                _selectFile(file);
              },
              child: body,
            ),
      actions: [
        Wrap(
          alignment: WrapAlignment.end,
          spacing: 8,
          runSpacing: 8,
          children: [
            Button(
              onPressed: canSelectEpisode
                  ? () => _run(() async {
                      var changed = await showSubjectEpisodeRules(
                        context,
                        subject: widget.subject,
                        episodes: episodes,
                        filePath: selected,
                        target: episodes
                            .where((episode) => episode.id == selectedEpisode)
                            .firstOrNull,
                      );
                      if (mounted && _editingFile && changed == true) {
                        setState(() => _selectedEpisode = null);
                      }
                    })
                  : null,
              child: const Text('匹配规则'),
            ),
            if (linked?.subject == widget.subject &&
                (_editingFile ||
                    linked!.excluded ||
                    linked.episode == widget.episode!.id))
              Button(
                onPressed: _busy
                    ? null
                    : () => _run(() async {
                        await ref
                            .read(playbackEpisodeLinksProvider)
                            .remove(linked!);
                        if (context.mounted &&
                            widget.external &&
                            ModalRoute.of(context)?.isCurrent == true) {
                          Navigator.of(context).pop();
                          return;
                        }
                        if (mounted) {
                          setState(() {
                            _selectedEpisode = widget.episode?.id;
                          });
                        }
                      }),
                child: Text(
                  (_editingFile && !widget.external) ||
                          _automaticFiles.contains(linked!.key)
                      ? '恢复自动匹配'
                      : '解除手动关联',
                ),
              ),
            if (selected != null) ...[
              Button(
                onPressed: _busy
                    ? null
                    : () => _run(
                        () => openLocalPlayback(
                          context,
                          ref,
                          selected,
                          subject: widget.subject,
                        ),
                      ),
                child: _fileActionLabel(FluentIcons.play, '播放文件'),
              ),
              FilledButton(
                onPressed: canSave
                    ? () => _run(() async {
                        _selectedFile = selected;
                        _selectedEpisode = selectedEpisode;
                        await _save();
                      })
                    : null,
                child: Text(widget.fromDrop ? '保存' : '保存修正'),
              ),
            ],
            Button(
              onPressed: _busy ? null : () => Navigator.of(context).pop(),
              child: const Text('关闭'),
            ),
          ],
        ),
      ],
    );
  }
}
