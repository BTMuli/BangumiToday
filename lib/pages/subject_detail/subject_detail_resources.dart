// Dart imports:
import 'dart:async';
import 'dart:io';

// Package imports:
import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_material_design_icons/flutter_material_design_icons.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher_string.dart';

// Project imports:
import '../../core/logging/log_tool.dart';
import '../../core/services/bmf_rss_service.dart';
import '../../core/services/download_directory.dart';
import '../../core/services/download_service.dart';
import '../../core/services/file_service.dart';
import '../../core/services/notification_visibility.dart';
import '../../core/theme/bt_theme.dart';
import '../../core/utils/playback_episode_files.dart';
import '../../core/utils/playback_episode_match.dart';
import '../../core/utils/playback_paths.dart';
import '../../core/utils/subject_local_file_filter.dart';
import '../../data/repositories/episode_mark_gateway_impl.dart';
import '../../data/repositories/subject_local_files.dart';
import '../../database/app/app_subscription.dart';
import '../../models/database/app_bmf_model.dart';
import '../../models/database/app_subscription_model.dart';
import '../../models/playback/playback_episode_link.dart';
import '../../models/playback/playback_item.dart';
import '../../providers/app_providers.dart';
import '../../providers/playback_episode_link_providers.dart';
import '../../providers/subject_playback_providers.dart';
import '../../request/mikan/mikan_api.dart';
import '../../store/bt_dir_download_state.dart';
import '../../store/bt_download_store.dart';
import '../../ui/bt_dialog.dart';
import '../../ui/bt_infobar.dart';
import '../../widgets/bmf/bmf_resource_item.dart';
import '../../widgets/bmf/bmf_rss_data.dart';
import '../../widgets/bmf/local_file_filter_toggle.dart';
import '../../widgets/common/bt_selectable_text.dart';
import '../../widgets/rss/rss_group_header.dart';
import '../../widgets/rss/rss_refresh_status.dart';
import '../../widgets/rss/rss_release_data.dart';
import '../../widgets/rss/rss_release_detail_dialog.dart';
import '../playback/playback_actions.dart';
import 'subject_detail_colors.dart';
import 'subject_episode_files_dialog.dart';

part 'subject_detail_resources/actions.dart';
part 'subject_detail_resources/rss.dart';
part 'subject_detail_resources/files.dart';

/// 详情页专用资源工作区：管理栏与列表共享页签的宽度和剩余高度。
/// 仅沿用数据与服务，不使用抽屉的 BMF 面板或折叠组件。
class SubjectDetailResources extends ConsumerStatefulWidget {
  const SubjectDetailResources({
    super.key,
    required this.subjectId,
    required this.title,
    required this.airDate,
    required this.onSearchRss,
  });

  final int subjectId;
  final String title;
  final String? airDate;
  final Future<void> Function() onSearchRss;

  @override
  ConsumerState<SubjectDetailResources> createState() =>
      _SubjectDetailResourcesState();
}

class _SubjectDetailResourcesState extends ConsumerState<SubjectDetailResources>
    with BTNotificationView {
  @override
  bool displaysNotification(BTNotificationTarget target) =>
      !_showFiles &&
      _initialized &&
      _loadError == null &&
      target is RssUpdate &&
      target.onlyFor(_rss.selectedSubscriptionId);

  late AppBmfModel _bmf = _emptyModel();
  late final BmfRssData _rss = BmfRssData(bmf: _bmf);
  final _sourceFlyout = FlyoutController();
  final _fileTool = BTFileTool();
  final _downloading = <(int?, String)>{};
  final _collapsedGroups = <(int?, String)>{};
  List<SubjectLocalFile> _files = [];
  BtDirDownloadState? _dirState;
  StreamSubscription<BmfChange>? _modelSubscription;
  StreamSubscription<BmfRssUpdateEvent>? _rssSubscription;
  StreamSubscription<BmfRssStatusEvent>? _statusSubscription;
  bool _initialized = false;
  bool _busy = false;
  String? _busyAction;
  bool _refreshingRss = false;
  bool _refreshingFiles = false;
  bool _fileStateUnknown = false;
  bool _showFiles = false;
  SubjectLocalFileFilter _fileFilter = SubjectLocalFileFilter.video;
  String? _loadError;
  String? _fileError;
  int _modelGeneration = 0;

  AppBmfModel _emptyModel() => AppBmfModel(
    subject: widget.subjectId,
    title: widget.title,
    airDate: widget.airDate,
  );

  @override
  void initState() {
    super.initState();
    _rss.addListener(_onRssChanged);
    _modelSubscription = ref.read(bmfRepositoryProvider).changes.listen((
      event,
    ) {
      if (event.subject == widget.subjectId) unawaited(_loadModel());
    });
    _rssSubscription = BmfRssService.instance.updateStream.listen(
      _rss.applyUpdate,
    );
    _statusSubscription = BmfRssService.instance.statusStream.listen((event) {
      if (event.subject == widget.subjectId &&
          (event.subscriptionId == null ||
              event.subscriptionId == _rss.selectedSubscriptionId)) {
        unawaited(_rss.load());
      }
    });
    unawaited(_loadModel());
  }

  @override
  void dispose() {
    _modelGeneration++;
    _modelSubscription?.cancel();
    _rssSubscription?.cancel();
    _statusSubscription?.cancel();
    _rss.removeListener(_onRssChanged);
    _rss.dispose();
    _sourceFlyout.dispose();
    super.dispose();
  }

  void _onRssChanged() {
    if (mounted) setState(() {});
  }

  void _update(VoidCallback callback) => setState(callback);

  Future<void> _loadModel() async {
    var generation = ++_modelGeneration;
    try {
      var model = await ref.read(bmfRepositoryProvider).read(widget.subjectId);
      if (!mounted || generation != _modelGeneration) return;
      var oldDirectory = _bmf.download;
      setState(() {
        _bmf = model == null
            ? _emptyModel()
            : model.copyWith(
                airDate: model.airDate?.isNotEmpty == true
                    ? model.airDate
                    : widget.airDate,
              );
        _initialized = true;
        _loadError = null;
        // 已删除的来源不应在缓存加载完成前继续显示旧资源。
        if (!_bmf.subscriptions.any(
          (s) => s.id == _rss.selectedSubscriptionId,
        )) {
          _rss.subscription = null;
          _rss.rssItems = [];
          _rss.rssReleases = [];
          _rss.rssGroups = [];
          _rss.pendingItemKeys = {};
        }
      });
      _rss.updateBmf(_bmf);
      if (oldDirectory != _bmf.download) {
        _files = [];
        _dirState = null;
        _fileError = null;
      }
    } catch (error) {
      if (!mounted || generation != _modelGeneration) return;
      setState(() {
        _initialized = true;
        _loadError = '加载下载与订阅失败，请重试';
      });
      BTLogTool.warn('加载详情页资源失败：${error.runtimeType}');
    }
  }

  Future<void> _run(Future<void> Function() action, {String? label}) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _busyAction = label;
    });
    try {
      await action();
    } catch (error) {
      if (mounted) await BtInfobar.error(context, error.toString());
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _busyAction = null;
        });
      }
    }
  }

  void _selectFiles(bool value) {
    setState(() => _showFiles = value);
  }

  @override
  Widget build(BuildContext context) {
    var localFiles = ref.watch(subjectLocalFilesProvider(widget.subjectId));
    _refreshingFiles = localFiles.isLoading;
    _fileError = localFiles.hasError ? '读取下载目录失败，请重试' : null;
    var snapshot = localFiles.value;
    var directory = _bmf.download;
    if (snapshot != null &&
        snapshot.directory == (directory == '' ? null : directory)) {
      _applyFiles(snapshot);
    }
    if (!_initialized) return const Center(child: ProgressRing());
    if (_loadError != null) {
      return _emptyState(_loadError!, action: _loadModel, label: '重试');
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: Row(
            children: [
              _modeButton(
                '订阅资源 · ${_rss.rssReleases.length} 条',
                MdiIcons.rss,
                false,
              ),
              const SizedBox(width: 8),
              _modeButton('本地文件 · ${_files.length} 个', FluentIcons.video, true),
              const SizedBox(width: 16),
              Expanded(
                child: Wrap(
                  alignment: WrapAlignment.end,
                  spacing: 4,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    _iconAction(
                      '搜索订阅',
                      FluentIcons.search,
                      _busy ? null : () => _run(_searchRss, label: '搜索订阅'),
                      showUnassignedBusy: true,
                    ),
                    _iconAction(
                      '粘贴 RSS',
                      FluentIcons.paste,
                      _busy ? null : () => _run(_addRss, label: '粘贴 RSS'),
                    ),
                    _iconAction(
                      '设置下载目录',
                      FluentIcons.folder,
                      _busy
                          ? null
                          : () => _run(_chooseDirectory, label: '设置下载目录'),
                    ),
                    _iconAction(
                      '修改标题',
                      FluentIcons.edit,
                      _busy ? null : () => _run(_editTitle, label: '修改标题'),
                    ),
                    if (_bmf.id != -1)
                      _iconAction(
                        '清除配置',
                        FluentIcons.delete,
                        _busy ? null : () => _run(_removeModel, label: '清除配置'),
                      ),
                    if (Platform.isWindows)
                      _iconAction(
                        '打开下载管理',
                        FluentIcons.cloud_download,
                        () =>
                            ref.read(navStoreProvider.notifier).goToDownload(),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
        Container(height: 1, color: BTColors.divider(context)),
        Expanded(child: _showFiles ? _buildFiles() : _buildRss()),
      ],
    );
  }

  Widget _modeButton(String label, IconData icon, bool files) {
    var selected = _showFiles == files;
    var theme = FluentTheme.of(context);
    return Semantics(
      label: label,
      selected: selected,
      child: Tooltip(
        message: label,
        excludeFromSemantics: true,
        child: SizedBox.square(
          dimension: 32,
          child: IconButton(
            onPressed: () => _selectFiles(files),
            style: ButtonStyle(
              backgroundColor: WidgetStateProperty.resolveWith((states) {
                if (selected) {
                  return theme.accentColor.withValues(
                    alpha: states.isPressed ? 0.24 : 0.14,
                  );
                }
                if (states.isPressed) {
                  return theme.resources.subtleFillColorTertiary;
                }
                if (states.isHovered) {
                  return theme.resources.subtleFillColorSecondary;
                }
                return Colors.transparent;
              }),
              shape: WidgetStatePropertyAll(
                RoundedRectangleBorder(borderRadius: BTRadius.mediumBR),
              ),
            ),
            icon: ExcludeSemantics(child: Icon(icon, size: 16)),
          ),
        ),
      ),
    );
  }

  Widget _iconAction(
    String label,
    IconData icon,
    VoidCallback? onPressed, {
    bool showUnassignedBusy = false,
  }) {
    // 列表中的操作共用忙碌状态，在顶栏固定占位显示通用进度。
    var unassignedBusy = showUnassignedBusy && _busy && _busyAction == null;
    var busy = unassignedBusy || _busy && _busyAction == label;
    var tooltip = unassignedBusy
        ? '正在处理操作'
        : busy
        ? '正在$label'
        : _busy && onPressed == null
        ? '正在处理其他操作，暂不可$label'
        : label;
    return Semantics(
      label: label,
      tooltip: tooltip,
      child: Tooltip(
        message: tooltip,
        excludeFromSemantics: true,
        child: SizedBox.square(
          dimension: 32,
          child: IconButton(
            icon: ExcludeSemantics(
              child: busy
                  ? const SizedBox.square(
                      dimension: 16,
                      child: ProgressRing(strokeWidth: 2),
                    )
                  : Icon(icon, size: 16),
            ),
            onPressed: onPressed,
          ),
        ),
      ),
    );
  }

  Widget _emptyState(
    String text, {
    String? description,
    VoidCallback? action,
    String? label,
  }) => Center(
    child: Padding(
      padding: const EdgeInsets.all(20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            text,
            style: BTTypography.body(context),
            textAlign: TextAlign.center,
          ),
          if (description != null) ...[
            const SizedBox(height: 6),
            Text(
              description,
              style: BTTypography.caption(context),
              textAlign: TextAlign.center,
            ),
          ],
          if (action != null) ...[
            const SizedBox(height: 12),
            Button(onPressed: _busy ? null : action, child: Text(label!)),
          ],
        ],
      ),
    ),
  );

  Widget _badge(String label) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
    decoration: BoxDecoration(
      color: FluentTheme.of(context).accentColor.withValues(alpha: 0.2),
      borderRadius: BTRadius.smallBR,
    ),
    child: Text(
      label,
      style: BTTypography.caption(
        context,
      ).copyWith(color: BTColors.textPrimary(context)),
    ),
  );
}
