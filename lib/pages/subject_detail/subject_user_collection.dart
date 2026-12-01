// Package imports:
import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:jiffy/jiffy.dart';
import 'package:url_launcher/url_launcher_string.dart';

// Project imports:
import '../../core/theme/bt_theme.dart';
import '../../core/utils/bangumi_utils.dart';
import '../../models/bangumi/bangumi_enum.dart';
import '../../models/bangumi/bangumi_model.dart';
import '../../providers/app_providers.dart';
import '../../request/bangumi/bangumi_api.dart';
import '../../ui/bt_dialog.dart';
import '../../ui/bt_infobar.dart';
import 'subject_detail_prefetch.dart';
import 'subject_detail_refreshable.dart';
import 'subject_stat_providers.dart';

/// SubjectDetail的收藏模块，负责整个Subject的收藏信息
class SubjectUserCollection extends ConsumerStatefulWidget {
  /// subjectInfo
  final BangumiSubject subject;

  /// user
  final BangumiUser user;

  /// provider
  final SubjectCollectStatProvider provider;

  /// 操作条紧凑样式
  final bool compact;

  /// 未收藏时是否使用强调按钮
  final bool filled;
  final SubjectDetailPrefetch? prefetch;

  /// 构造函数
  const SubjectUserCollection(
    this.subject,
    this.user,
    this.provider, {
    this.compact = false,
    this.filled = true,
    this.prefetch,
    super.key,
  });

  @override
  ConsumerState<SubjectUserCollection> createState() =>
      _SubjectUserCollectionState();
}

/// 条目评分选择器，以分片进度块的形式展示 0 到 10 分。
class SubjectRatingSelector extends StatefulWidget {
  const SubjectRatingSelector({
    required this.rating,
    required this.onChanged,
    super.key,
  });

  final int rating;
  final Future<void> Function(int rating) onChanged;

  @override
  State<SubjectRatingSelector> createState() => _SubjectRatingSelectorState();
}

class _SubjectRatingSelectorState extends State<SubjectRatingSelector> {
  int? _hoveredRating;
  bool _updating = false;

  Future<void> _selectRating(int value) async {
    if (_updating) return;
    setState(() => _updating = true);
    try {
      await widget.onChanged(value);
    } finally {
      if (mounted) setState(() => _updating = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    var accent = FluentTheme.of(context).accentColor;
    var inactive = BTColors.surfaceTertiary(context);
    var previewRating = _hoveredRating ?? widget.rating;
    var labelStyle = BTTypography.caption(
      context,
    ).copyWith(fontWeight: FontWeight.w600);

    return Semantics(
      label: widget.rating == 0 ? '当前未评分' : '当前评分 ${widget.rating} 分',
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text('0分', style: labelStyle),
          SizedBox(width: 6),
          SizedBox(
            width: 220,
            height: 26,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: List.generate(10, (index) {
                var score = index + 1;
                var isActive = score <= previewRating;
                var isSelected = score == widget.rating;
                var color = isActive
                    ? Color.lerp(inactive, accent, score / 10)!
                    : inactive;
                return Expanded(
                  child: Padding(
                    padding: EdgeInsets.only(left: index == 0 ? 0 : 3),
                    child: Tooltip(
                      message: '$score分 · ${getBangumiRateLabel(score * 1.0)}',
                      child: Semantics(
                        button: true,
                        selected: isSelected,
                        label: '评分 $score 分',
                        child: MouseRegion(
                          cursor: _updating
                              ? SystemMouseCursors.basic
                              : SystemMouseCursors.click,
                          onEnter: _updating
                              ? null
                              : (_) => setState(() {
                                  _hoveredRating = score;
                                }),
                          onExit: _updating
                              ? null
                              : (_) => setState(() {
                                  _hoveredRating = null;
                                }),
                          child: GestureDetector(
                            key: ValueKey('subject-rating-block-$score'),
                            behavior: HitTestBehavior.opaque,
                            onTap: _updating
                                ? null
                                : () async => _selectRating(score),
                            child: Center(
                              child: AnimatedContainer(
                                duration: BTTheme.animationDurationNormal,
                                curve: BTTheme.animationCurve,
                                height: isSelected ? 24 : 20,
                                decoration: BoxDecoration(
                                  color: color,
                                  borderRadius: BorderRadius.circular(4),
                                  border: isSelected
                                      ? Border.all(color: accent, width: 2)
                                      : null,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                );
              }),
            ),
          ),
          SizedBox(width: 6),
          Text('10分', style: labelStyle),
        ],
      ),
    );
  }
}

/// State
class _SubjectUserCollectionState extends ConsumerState<SubjectUserCollection>
    with AutomaticKeepAliveClientMixin, SubjectDetailRefreshable {
  /// subjectInfo
  BangumiSubject get subject => widget.subject;

  /// user
  BangumiUser get user => widget.user;

  /// flyout controller
  final FlyoutController controller = FlyoutController();

  /// 用户收藏信息
  BangumiUserSubjectCollection? userCollection;

  /// 用户收藏状态
  late BangumiCollectionType collectionType = BangumiCollectionType.unknown;

  /// 用户评分
  late int rating = 0;

  /// 本地或远程收藏结果已就绪
  bool _loaded = false;

  @override
  bool get wantKeepAlive => true;

  /// 初始化
  @override
  void initState() {
    super.initState();
    Future.microtask(() async {
      await init(usePrefetch: true);
    });
  }

  /// dispose
  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  /// 初始化
  Future<void> init({bool usePrefetch = false}) async {
    var repository = ref.read(bangumiRepositoryProvider);
    var local = await repository.getLocalCollection(subject.id);
    if (!mounted) return;
    if (local != null) {
      _applyCollection(local);
    }
    var prefetch = usePrefetch ? widget.prefetch : null;
    var initial = prefetch != null && prefetch.isCurrent()
        ? prefetch.collection
        : null;
    var resp =
        await (initial ??
            repository.getCollectionSubject(user.username, subject.id));
    if (!mounted) return;
    if (initial != null && !prefetch!.isCurrent()) return;
    if (resp.code == 404) {
      userCollection = null;
      collectionType = BangumiCollectionType.unknown;
      rating = 0;
      _loaded = true;
      widget.provider.set(false);
      setState(() {});
      return;
    }
    if (resp.code != 0 || resp.data == null) {
      _loaded = true;
      setState(() {});
      if (local == null) await showRespErr(resp, context);
      return;
    }
    _applyCollection(resp.data!);
  }

  void _applyCollection(BangumiUserSubjectCollection data) {
    userCollection = data;
    collectionType = data.type;
    rating = data.rate;
    _loaded = true;
    widget.provider.set(true, type: collectionType, epStatus: data.epStatus);
    setState(() {});
  }

  /// 刷新收藏状态（由详情页刷新按钮触发）
  @override
  Future<void> refresh() => init();

  /// 更新条目收藏状态
  Future<void> updateType(BangumiCollectionType type) async {
    var resp = await ref
        .read(bangumiRepositoryProvider)
        .updateCollectionSubject(subject.id, type: type);
    if (!mounted) return;
    if (resp.code != 0) {
      if (mounted) await showRespErr(resp, context);
    } else {
      collectionType = type;
      widget.provider.set(true, type: type);
      if (mounted) {
        await BtInfobar.success(
          context,
          '条目 ${subject.id} 状态更新为 ${type.label}',
        );
      }
      setState(() {});
      await init();
    }
  }

  /// 获取背景颜色
  Color getBgColor() {
    if (userCollection == null) return Colors.transparent;
    var base = FluentTheme.of(context).accentColor;
    var userType = userCollection!.type;
    return userType.color(base);
  }

  /// 构建Flyout
  void buildFlyout() {
    controller.showFlyout(
      autoModeConfiguration: FlyoutAutoConfiguration(
        preferredMode: FlyoutPlacementMode.bottomLeft,
      ),
      additionalOffset: 8,
      barrierDismissible: true,
      dismissOnPointerMoveAway: false,
      dismissWithEsc: true,
      builder: buildFlyoutCommon,
    );
  }

  /// 构建Flyout-修改章节收藏状态
  MenuFlyoutItemBase buildSubjStat(
    BuildContext context,
    BangumiCollectionType type,
  ) {
    var trailing = collectionType == type
        ? Icon(
            FluentIcons.check_mark,
            color: FluentTheme.of(context).accentColor,
          )
        : null;
    return MenuFlyoutItem(
      leading: Icon(type.icon, color: FluentTheme.of(context).accentColor),
      text: Text(type.label),
      selected: collectionType == type,
      onPressed: () async {
        if (collectionType == type) {
          await BtInfobar.warn(context, '条目 ${subject.id} 状态与当前状态相同');
          return;
        }
        await updateType(type);
      },
      trailing: trailing,
    );
  }

  /// 构建收藏详情
  Widget buildCollectionDetail(BuildContext context) {
    assert(userCollection != null);
    var empty = '缺失数据';
    var date = empty;
    var comment = empty;
    var tags = empty;
    if (userCollection?.updatedAt != null &&
        userCollection!.updatedAt.isNotEmpty) {
      date = Jiffy.parse(
        userCollection!.updatedAt,
        pattern: 'yyyy-MM-ddTHH:mm:ssZ',
      ).format(pattern: 'yyyy-MM-dd HH:mm:ss');
    }
    if (userCollection?.comment != null &&
        userCollection!.comment!.isNotEmpty) {
      comment = userCollection!.comment!;
    }
    if (userCollection?.tags != null && userCollection!.tags.isNotEmpty) {
      tags = userCollection!.tags.join(', ');
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Text('条目ID: ${subject.id}'),
        Text('条目名称: ${subject.name}'),
        Text('条目名称(中文): ${subject.nameCn}'),
        Text('条目状态: ${collectionType.label}'),
        Text('评分: $rating'),
        Text('评论: $comment'),
        Text('标签: $tags'),
        Text('更新时间: $date'),
      ],
    );
  }

  MenuFlyoutItem buildFlyoutItemDetail(BuildContext context) {
    var color = FluentTheme.of(context).accentColor;
    return MenuFlyoutItem(
      leading: const Icon(FluentIcons.info),
      text: const Text('查看详情'),
      onPressed: () async {
        if (userCollection == null) {
          await BtInfobar.error(context, '未获取到收藏信息');
          return;
        }
        await showDialog(
          barrierDismissible: true,
          context: context,
          builder: (_) => ContentDialog(
            title: const Text('收藏详情'),
            content: buildCollectionDetail(context),
            actions: [
              IconButton(
                onPressed: () async {
                  await launchUrlString(
                    '${BtrBangumiApi.siteBaseUrl}/subject/${subject.id}',
                  );
                  if (context.mounted) Navigator.of(context).pop();
                },
                icon: Icon(FluentIcons.edge_logo, color: color),
              ),
              Button(
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('关闭'),
              ),
            ],
          ),
        );
      },
    );
  }

  /// 构建Flyout-通用
  Widget buildFlyoutCommon(BuildContext context) {
    return MenuFlyout(
      items: [
        buildSubjStat(context, userCollection!.type),
        MenuFlyoutSubItem(
          showBehavior: SubItemShowAction.press,
          leading: Icon(
            FluentIcons.edit,
            color: FluentTheme.of(context).accentColor,
          ),
          text: const Text('修改收藏状态'),
          items: (context) => [
            buildSubjStat(context, BangumiCollectionType.wish),
            buildSubjStat(context, BangumiCollectionType.collect),
            buildSubjStat(context, BangumiCollectionType.doing),
            buildSubjStat(context, BangumiCollectionType.onHold),
            buildSubjStat(context, BangumiCollectionType.dropped),
          ],
        ),
        buildFlyoutItemDetail(context),
      ],
    );
  }

  /// 添加到收藏列表
  Future<void> addToCollection(BuildContext context) async {
    var resp = await ref
        .read(bangumiRepositoryProvider)
        .addCollectionSubject(subject.id);
    if (!mounted || !context.mounted) return;
    if (resp.code != 0) {
      await showRespErr(resp, context, title: '添加收藏失败');
      return;
    }
    await BtInfobar.success(context, '条目 ${subject.id} 添加到收藏列表成功');
    if (!mounted) return;
    widget.provider.set(true);
    await init();
  }

  /// 未收藏
  Widget buildUnCollection(BuildContext context) {
    if (widget.compact) {
      var child = const Text('加入收藏');
      Future<void> onPressed() async => addToCollection(context);
      if (widget.filled) {
        return FilledButton(
          key: const ValueKey('subject-collect-add'),
          onPressed: onPressed,
          child: child,
        );
      }
      return Button(
        key: const ValueKey('subject-collect-add'),
        onPressed: onPressed,
        child: child,
      );
    }
    return Row(
      children: [
        FlyoutTarget(
          controller: controller,
          child: Tooltip(
            message: '查看收藏操作，长按加入收藏',
            child: IconButton(
              icon: Icon(
                FluentIcons.warning,
                size: 20,
                color: FluentTheme.of(context).accentColor,
              ),
              onLongPress: () async => addToCollection(context),
              onPressed: () {
                controller.showFlyout(
                  autoModeConfiguration: FlyoutAutoConfiguration(
                    preferredMode: FlyoutPlacementMode.bottomLeft,
                  ),
                  additionalOffset: 8,
                  forceAvailableSpace: true,
                  barrierDismissible: true,
                  dismissOnPointerMoveAway: false,
                  dismissWithEsc: true,
                  builder: (context) => MenuFlyout(
                    items: [
                      buildFlyoutItemDetail(context),
                      MenuFlyoutItem(
                        leading: Icon(
                          FluentIcons.add_bookmark,
                          color: FluentTheme.of(context).accentColor,
                        ),
                        text: const Text('添加到收藏列表'),
                        onPressed: () async => await addToCollection(context),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
        ),
        SizedBox(width: 8),
        Text(
          '未收藏',
          style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
        ),
      ],
    );
  }

  Future<void> updateRating(int value) async {
    if (value == rating) {
      await BtInfobar.warn(context, '条目 ${subject.id} 评分与当前评分相同');
      return;
    }
    var confirm = await showConfirm(
      context,
      title: '确认评分',
      content: '确认将条目 ${subject.id} 评分更新为 $value 分吗？',
    );
    if (!confirm) return;
    var resp = await ref
        .read(bangumiRepositoryProvider)
        .updateCollectionSubject(subject.id, rate: value);
    if (resp.code != 0) {
      if (mounted) await showRespErr(resp, context);
    } else {
      if (mounted) {
        await BtInfobar.success(context, '条目 ${subject.id} 评分更新为 $value 分');
      }
      setState(() {});
      await init();
    }
  }

  /// buildRatingBar
  Widget buildRateBox() {
    return SubjectRatingSelector(rating: rating, onChanged: updateRating);
  }

  /// buildCollection
  Widget buildCollection() {
    var color = getBgColor();
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        FlyoutTarget(
          controller: controller,
          child: Button(
            style: ButtonStyle(backgroundColor: WidgetStatePropertyAll(color)),
            onPressed: buildFlyout,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(collectionType.icon, size: 20),
                SizedBox(width: 8),
                Text(collectionType.label),
              ],
            ),
          ),
        ),
        buildRateBox(),
      ],
    );
  }

  /// 构建函数
  @override
  Widget build(BuildContext context) {
    super.build(context);
    ref.listen(bangumiLocalCollectionProvider(subject.id), (_, value) {
      var collection = value.asData?.value;
      if (collection != null) _applyCollection(collection);
    });
    if (!_loaded) {
      // 占位盒与加载完成后的操作行等高，并让圆环保持正方形：
      // 直接放 SizedBox 时会被外层 Expanded 拉宽，圆环会被压成椭圆。
      return const SizedBox(
        key: ValueKey('subject-collect-loading'),
        height: 32,
        child: Align(
          alignment: Alignment.centerLeft,
          widthFactor: 1,
          child: SizedBox.square(
            dimension: 20,
            child: ProgressRing(strokeWidth: 2),
          ),
        ),
      );
    }
    return collectionType == BangumiCollectionType.unknown
        ? buildUnCollection(context)
        : buildCollection();
  }
}
