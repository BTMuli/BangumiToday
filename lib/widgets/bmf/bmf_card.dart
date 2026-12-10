// Dart imports:
import 'dart:async';

// Flutter imports:
import 'package:flutter/services.dart';

// Package imports:
import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_material_design_icons/flutter_material_design_icons.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

// Project imports:
import '../../core/services/download_directory.dart';
import '../../core/services/file_service.dart';
import '../../core/theme/bt_theme.dart';
import '../../core/utils/tool_func.dart';
import '../../database/app/app_subscription.dart';
import '../../models/database/app_bmf_model.dart';
import '../../providers/app_providers.dart';
import '../../ui/bt_dialog.dart';
import '../../ui/bt_icon.dart';
import '../../ui/bt_infobar.dart';
import '../bangumi/bt_bangumi_cover.dart';
import 'bmf_expander.dart';
import 'bmf_playback_progress.dart';

enum BmfFilterType { all, hasRss, hasDownload, hasNew }

class BmfCard extends ConsumerStatefulWidget {
  final AppBmfModel bmf;
  final VoidCallback? onDelete;
  final VoidCallback? onOpen;
  final void Function(bool enabled)? onAutoUpdateChanged;
  final bool selected;
  final int? pendingCount;
  final bool dense;
  final String? imageUrl;
  final String? displayTitle;
  final String? seasonLabel;
  final String? broadcastLabel;
  final String? broadcastTooltip;

  const BmfCard({
    super.key,
    required this.bmf,
    this.onDelete,
    this.onOpen,
    this.onAutoUpdateChanged,
    this.selected = false,
    this.pendingCount,
    this.dense = false,
    this.imageUrl,
    this.displayTitle,
    this.seasonLabel,
    this.broadcastLabel,
    this.broadcastTooltip,
  });

  @override
  ConsumerState<BmfCard> createState() => _BmfCardState();
}

class _BmfCardState extends ConsumerState<BmfCard>
    with AutomaticKeepAliveClientMixin {
  final BTFileTool fileTool = BTFileTool();

  int fileCount = 0;
  String totalSize = '0 B';
  int rssNewCount = 0;
  bool isLoading = true;
  int _loadGeneration = 0;

  AppBmfModel get bmf => widget.bmf;

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    Future.microtask(loadData);
  }

  @override
  void didUpdateWidget(BmfCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.bmf, widget.bmf) ||
        oldWidget.bmf.download != widget.bmf.download) {
      Future.microtask(loadData);
    }
  }

  Future<void> loadData() async {
    if (!mounted) return;
    // 工作台行只展示关联状态；文件数量由选中的资源面板读取。
    if (widget.dense) return;
    var generation = ++_loadGeneration;
    var download = bmf.download;
    setState(() => isLoading = true);

    var fileStats = await _loadFileStats(download);
    var rssStats = await _loadRssStats();
    if (!mounted || generation != _loadGeneration) return;

    setState(() {
      fileCount = fileStats['count'] as int;
      totalSize = fileStats['size'] as String;
      rssNewCount = rssStats;
      isLoading = false;
    });
  }

  Future<Map<String, dynamic>> _loadFileStats(String? download) async {
    if (download == null || download.isEmpty) {
      return {'count': 0, 'size': '0 B'};
    }
    var files = await fileTool.getFileNames(download);
    var totalBytes = await fileTool.getDirSize(download);

    return {'count': files.length, 'size': filesize(totalBytes)};
  }

  Future<int> _loadRssStats() async => (await appSubscriptionStorage.readAll(
    bmfId: bmf.id,
  )).fold<int>(0, (total, s) => total + s.pendingItemKeys.length);

  @override
  void dispose() {
    _loadGeneration++;
    super.dispose();
  }

  void _navigateToDetail() {
    ref
        .read(navStoreProvider.notifier)
        .addNavItemB(subject: bmf.subject, paneTitle: bmf.title, type: '动画');
  }

  Future<void> _addToNavOnly() async {
    ref
        .read(navStoreProvider.notifier)
        .addNavItemB(
          subject: bmf.subject,
          paneTitle: bmf.title,
          type: '动画',
          jump: false,
        );
    if (mounted) {
      await BtInfobar.success(context, '${bmf.title ?? bmf.subject} 添加成功');
    }
  }

  void _showDetailDialog() {
    showDialog(
      context: context,
      builder: (context) => _BmfDetailDialog(
        bmf: bmf,
        fileCount: fileCount,
        totalSize: totalSize,
        onDelete: widget.onDelete,
      ),
    );
  }

  void _openDetails() {
    if (widget.onOpen != null) {
      widget.onOpen!();
      return;
    }
    _showDetailDialog();
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    var accentColor = FluentTheme.of(context).accentColor;
    if (widget.dense) return _buildListRow(context, accentColor);

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _openDetails,
        onLongPress: _addToNavOnly,
        child: AnimatedContainer(
          duration: BTDurations.fadeTransition,
          padding: EdgeInsets.all(1),
          decoration: BoxDecoration(
            borderRadius: BTRadius.largeBR,
            border: Border.all(
              color: widget.selected ? accentColor : Colors.transparent,
              width: 1,
            ),
          ),
          child: BTAcrylic.acrylicContainer(
            context: context,
            blurAmount: BTAcrylic.cardBlurAmount,
            opacity: FluentTheme.of(context).brightness == Brightness.dark
                ? 0.6
                : 0.8,
            borderRadius: BTRadius.largeBR,
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _buildHeader(context, accentColor),
                const SizedBox(height: 12),
                _buildStats(context),
                const SizedBox(height: 12),
                _buildActions(context, accentColor),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildHeader(BuildContext context, Color accentColor) {
    return Row(
      children: [
        Container(
          padding: EdgeInsets.all(6),
          decoration: BoxDecoration(
            color: accentColor.withValues(alpha: 0.15),
            borderRadius: BTRadius.smallBR,
          ),
          child: Icon(FluentIcons.media, size: 16, color: accentColor),
        ),
        SizedBox(width: 8),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Tooltip(
                message: bmf.title ?? '未命名',
                child: Text(
                  bmf.title ?? '未命名',
                  style: BTTypography.subtitle(context),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              SizedBox(height: 2),
              Text(
                'ID: ${bmf.subject}',
                style: BTTypography.caption(
                  context,
                ).copyWith(color: BTColors.textTertiary(context)),
              ),
            ],
          ),
        ),
        if ((widget.pendingCount ?? rssNewCount) > 0)
          Container(
            padding: EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            decoration: BoxDecoration(
              color: Colors.red,
              borderRadius: BTRadius.roundBR,
            ),
            child: Text(
              '${widget.pendingCount ?? rssNewCount}',
              style: TextStyle(
                color: Colors.white,
                fontSize: 10,
                fontWeight: FontWeight.bold,
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildStats(BuildContext context) {
    if (isLoading) {
      return Center(
        child: SizedBox(
          width: 16,
          height: 16,
          child: ProgressRing(strokeWidth: 2),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _buildStatRow(
          context,
          icon: MdiIcons.rss,
          label: 'RSS',
          value: bmf.rss != null && bmf.rss!.isNotEmpty ? '已配置' : '未配置',
          isActive: bmf.rss != null && bmf.rss!.isNotEmpty,
        ),
        SizedBox(height: 6),
        _buildStatRow(
          context,
          icon: FluentIcons.folder,
          label: '文件',
          value: '$fileCount 个 ($totalSize)',
          isActive: fileCount > 0,
        ),
      ],
    );
  }

  Widget _buildListRow(BuildContext context, Color accentColor) {
    var hasRss = bmf.rss?.trim().isNotEmpty ?? false;
    var hasDirectory = bmf.download?.trim().isNotEmpty ?? false;
    var pending = widget.pendingCount ?? 0;
    var title = widget.displayTitle ?? bmf.title ?? '未命名番剧';
    var captionStyle = BTTypography.caption(context).copyWith(height: 4 / 3);
    return HoverButton(
      semanticLabel: '$title，${widget.seasonLabel ?? ''}',
      onPressed: _openDetails,
      builder: (context, states) => AnimatedContainer(
        duration: BTDurations.fadeTransition,
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: widget.selected
              ? Color.alphaBlend(
                  accentColor.withValues(alpha: 0.14),
                  BTColors.surfacePrimary(context),
                )
              : states.isHovered
              ? BTColors.surfaceTertiary(context)
              : BTColors.surfacePrimary(context),
          borderRadius: BTRadius.mediumBR,
          border: Border.all(
            color: widget.selected || states.isFocused
                ? accentColor
                : BTColors.divider(context),
          ),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 58,
              height: 84,
              child: BtBangumiCover(
                imageUrl: widget.imageUrl,
                maxRequestEdge: BangumiCoverUrl.thumbMaxEdge,
                borderRadius: BTRadius.smallBR,
                progressSize: 14,
                errorBuilder: (context, {err}) => Container(
                  color: BTColors.surfaceSecondary(context),
                  alignment: Alignment.center,
                  child: Icon(
                    FluentIcons.media,
                    size: 22,
                    color: BTColors.textTertiary(context),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: SizedBox(
                height: 84,
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Tooltip(
                      message: '$title\nBangumi #${bmf.subject}',
                      child: Text(
                        title,
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.ellipsis,
                        style: BTTypography.bodyStrong(
                          context,
                        ).copyWith(height: 20 / 14),
                      ),
                    ),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        Expanded(
                          child: Text(
                            widget.seasonLabel ?? 'Bangumi #${bmf.subject}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: captionStyle,
                          ),
                        ),
                        if (hasDirectory) ...[
                          const SizedBox(width: 8),
                          BmfListPlaybackStrip(subject: bmf.subject),
                        ],
                      ],
                    ),
                    if (widget.broadcastLabel != null)
                      Tooltip(
                        message:
                            widget.broadcastTooltip ?? widget.broadcastLabel!,
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Padding(
                              padding: const EdgeInsets.only(top: 3),
                              child: Icon(
                                FluentIcons.clock,
                                size: 11,
                                color: widget.broadcastTooltip == null
                                    ? BTColors.textTertiary(context)
                                    : accentColor,
                              ),
                            ),
                            const SizedBox(width: 4),
                            Expanded(
                              child: Text(
                                widget.broadcastLabel!,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: captionStyle.copyWith(
                                  color: widget.broadcastTooltip == null
                                      ? BTColors.textTertiary(context)
                                      : accentColor,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        Expanded(
                          child: Row(
                            spacing: 10,
                            children: [
                              Flexible(
                                child: _buildListStatus(
                                  context,
                                  icon: MdiIcons.rss,
                                  label: hasRss
                                      ? (bmf.autoUpdate ? '自动更新' : '手动更新')
                                      : '缺少 RSS',
                                  active: hasRss,
                                ),
                              ),
                              Flexible(
                                child: _buildListStatus(
                                  context,
                                  icon: FluentIcons.folder,
                                  label: hasDirectory ? '本地目录' : '缺少目录',
                                  active: hasDirectory,
                                ),
                              ),
                              if (hasRss && pending > 0)
                                Flexible(
                                  child: Tooltip(
                                    message: '$pending 条待处理',
                                    child: Text(
                                      '$pending 条待处理',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: captionStyle.copyWith(
                                        color: accentColor,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 6),
                        Tooltip(
                          message: '打开番剧详情（长按添加到导航栏）',
                          child: HoverButton(
                            onPressed: _navigateToDetail,
                            onLongPress: _addToNavOnly,
                            builder: (context, states) => const SizedBox(
                              width: 18,
                              height: 18,
                              child: Center(
                                child: BtIcon(
                                  FluentIcons.open_in_new_tab,
                                  size: 12,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildListStatus(
    BuildContext context, {
    required IconData icon,
    required String label,
    required bool active,
  }) {
    var color = active
        ? BTColors.textSecondary(context)
        : BTColors.textTertiary(context);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 11, color: color),
        const SizedBox(width: 4),
        Flexible(
          child: Tooltip(
            message: label,
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: BTTypography.caption(
                context,
              ).copyWith(color: color, height: 4 / 3),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildStatRow(
    BuildContext context, {
    required IconData icon,
    required String label,
    required String value,
    required bool isActive,
  }) {
    return Row(
      children: [
        Icon(
          icon,
          size: 12,
          color: isActive
              ? FluentTheme.of(context).accentColor
              : BTColors.textTertiary(context),
        ),
        SizedBox(width: 6),
        Text('$label: ', style: BTTypography.caption(context)),
        Expanded(
          child: Text(
            value,
            style: BTTypography.caption(context).copyWith(
              color: isActive
                  ? BTColors.textPrimary(context)
                  : BTColors.textTertiary(context),
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    );
  }

  Widget _buildActions(BuildContext context, Color accentColor) {
    return Row(
      children: [
        Tooltip(
          message: '查看详情',
          child: IconButton(
            icon: BtIcon(FluentIcons.view, size: 14),
            onPressed: _openDetails,
            onLongPress: _addToNavOnly,
          ),
        ),
        Tooltip(
          message: '跳转到详情页',
          child: IconButton(
            icon: BtIcon(FluentIcons.open_in_new_tab, size: 14),
            onPressed: _navigateToDetail,
            onLongPress: _addToNavOnly,
          ),
        ),
        const Spacer(),
        _buildMoreButton(context, accentColor),
      ],
    );
  }

  Widget _buildMoreButton(BuildContext context, Color accentColor) {
    var flyoutController = FlyoutController();

    return FlyoutTarget(
      controller: flyoutController,
      child: Tooltip(
        message: '更多操作',
        child: IconButton(
          icon: BtIcon(FluentIcons.more, size: 14),
          onPressed: () {
            flyoutController.showFlyout(
              barrierDismissible: true,
              dismissOnPointerMoveAway: false,
              dismissWithEsc: true,
              builder: (context) => _buildMenuFlyout(context, accentColor),
            );
          },
        ),
      ),
    );
  }

  Widget _buildMenuFlyout(BuildContext context, Color accentColor) {
    return MenuFlyout(
      items: [
        MenuFlyoutItem(
          leading: BtIcon(MdiIcons.bookEdit, size: 14),
          text: const Text('设置标题'),
          onPressed: () => _handleSetTitle(context),
        ),
        MenuFlyoutItem(
          leading: BtIcon(MdiIcons.rss, size: 14),
          text: const Text('设置 RSS'),
          onPressed: () => _handleSetRss(context),
        ),
        MenuFlyoutItem(
          leading: BtIcon(MdiIcons.folder, size: 14),
          text: const Text('设置下载目录'),
          onPressed: () => _handleSetDownloadDir(context),
        ),
        const MenuFlyoutSeparator(),
        MenuFlyoutItem(
          leading: Icon(FluentIcons.delete, size: 14, color: accentColor),
          text: Text('删除', style: TextStyle(color: accentColor)),
          onPressed: () => _handleDelete(context),
        ),
      ],
    );
  }

  Future<void> _handleSetTitle(BuildContext context) async {
    var res = await showInput(
      context,
      title: '设置标题',
      content: '',
      value: bmf.title ?? '',
    );
    if (res != null && mounted) {
      var repo = ref.read(bmfRepositoryProvider);
      bmf.title = res;
      await repo.write(bmf);
    }
  }

  Future<void> _handleSetRss(BuildContext context) async {
    var res = await showInput(
      context,
      title: '设置 MikanRSS',
      content: '建议精准到字幕组',
    );
    if (res != null && mounted) {
      var repo = ref.read(bmfRepositoryProvider);
      var check = await repo.checkRss(res, excludeSubject: bmf.subject);
      if (check && context.mounted) {
        await BtInfobar.error(context, '该RSS已经被其他BMF使用');
        return;
      }
      bmf.rss = res;
      await repo.write(bmf);
    }
  }

  Future<void> _handleSetDownloadDir(BuildContext context) async {
    var dir = await pickDownloadDirectory(context, currentPath: bmf.download);
    if (dir != null && mounted) {
      var repo = ref.read(bmfRepositoryProvider);
      var check = await repo.checkDir(dir, excludeSubject: bmf.subject);
      if (check && context.mounted) {
        await BtInfobar.error(context, '该目录已经被其他BMF使用');
        return;
      }
      bmf.download = dir;
      await repo.write(bmf);
    }
  }

  Future<void> _handleDelete(BuildContext context) async {
    var confirm = await showConfirm(
      context,
      title: '删除 BMF',
      content: '确定删除 ${bmf.title ?? bmf.subject} 吗？',
    );
    if (confirm) {
      widget.onDelete?.call();
    }
  }
}

class _BmfDetailDialog extends ConsumerStatefulWidget {
  final AppBmfModel bmf;
  final int fileCount;
  final String totalSize;
  final VoidCallback? onDelete;

  const _BmfDetailDialog({
    required this.bmf,
    required this.fileCount,
    required this.totalSize,
    this.onDelete,
  });

  @override
  ConsumerState<_BmfDetailDialog> createState() => _BmfDetailDialogState();
}

class _BmfDetailDialogState extends ConsumerState<_BmfDetailDialog> {
  @override
  Widget build(BuildContext context) {
    return ContentDialog(
      title: Tooltip(
        message: '点击复制标题',
        child: GestureDetector(
          onTap: () async {
            await Clipboard.setData(
              ClipboardData(text: widget.bmf.title ?? ''),
            );
            if (context.mounted) {
              await BtInfobar.success(context, '已复制到剪贴板');
            }
          },
          child: Row(
            children: [
              Icon(FluentIcons.settings, size: 18),
              SizedBox(width: 8),
              Expanded(
                child: Text(
                  widget.bmf.title ?? 'BMF 配置',
                  style: BTTypography.subtitle(context),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        ),
      ),
      constraints: BoxConstraints(maxWidth: 960),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (widget.bmf.download != null && widget.bmf.download!.isNotEmpty)
            BmfFileExpander(
              downloadDir: widget.bmf.download!,
              subject: widget.bmf.subject,
              maxHeight: 200,
            ),
          if (widget.bmf.download != null && widget.bmf.download!.isNotEmpty)
            SizedBox(height: 4),
          if (widget.bmf.rss != null && widget.bmf.rss!.isNotEmpty)
            BmfRssExpander(
              bmf: widget.bmf,
              isConfig: true,
              maxHeight: 200,
              onDelete: (id) async {
                var repo = context.mounted
                    ? ref.read(bmfRepositoryProvider)
                    : null;
                if (repo == null) return;
                await repo.write(
                  widget.bmf.copyWith(
                    subscriptions: widget.bmf.subscriptions
                        .where((s) => s.id != id)
                        .toList(),
                  ),
                );
                if (context.mounted) Navigator.of(context).pop();
              },
            ),
        ],
      ),
      actions: [
        Button(
          child: const Text('关闭'),
          onPressed: () => Navigator.of(context).pop(),
        ),
      ],
    );
  }
}
