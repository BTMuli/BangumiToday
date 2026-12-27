// Package imports:
import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

// Project imports:
import '../../controller/fixed_tab_view_controller.dart';
import '../../providers/app_providers.dart';
import 'rss_bmf_anibt.dart';
import 'rss_bmf_animegarden.dart';
import 'rss_bmf_comicat.dart';
import 'rss_bmf_mikan.dart';
import 'rss_bmf_workspace.dart';

/// Rss & Bmf
class RssBmfPage extends ConsumerStatefulWidget {
  /// 构造函数
  const RssBmfPage({super.key});

  @override
  ConsumerState<RssBmfPage> createState() => _RssBmfPageState();
}

/// Rss 页面状态
class _RssBmfPageState extends ConsumerState<RssBmfPage>
    with AutomaticKeepAliveClientMixin {
  /// 保存状态
  @override
  bool get wantKeepAlive => true;

  final _tabController = FixedTabViewController();
  late Color _selectedTabColor;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _selectedTabColor = FluentTheme.of(context).accentColor.withAlpha(80);
    // WidgetStateColor resolves immediately at construction. Initialize only
    // after inherited dependencies are available, keeping existing tab bodies
    // and selection when the theme changes.
    if (_tabController.tabs.isEmpty) {
      _tabController.replaceTabs(_createTabs());
    }
  }

  @override
  void dispose() {
    _tabController.dispose();
    super.dispose();
  }

  Widget _tabBody(int index, Widget body) => ListenableBuilder(
    listenable: _tabController,
    child: body,
    builder: (_, child) => TickerMode(
      enabled: _tabController.selectedIndex == index,
      child: child!,
    ),
  );

  /// 构建页面
  @override
  Widget build(BuildContext context) {
    super.build(context);
    ref.listen(
      bmfNavigationProvider.select((state) => state.requestId),
      (_, _) => _tabController.select(0),
    );
    return TabView(
      controller: _tabController,
      shortcutsEnabled: false,
      onChanged: (index) {
        if (index != 0) {
          ref.read(rssBmfActiveSubjectsProvider.notifier).clear();
        }
      },
      closeButtonVisibility: CloseButtonVisibilityMode.never,
      tabWidthBehavior: TabWidthBehavior.equal,
      minTabWidth: 80,
      maxTabWidth: 120,
    );
  }

  List<Tab> _createTabs() {
    var selectedBackgroundColor = WidgetStateColor.resolveWith(
      (_) => _selectedTabColor,
    );
    return [
      Tab(
        icon: Image.asset('assets/images/logo.png', height: 16, width: 16),
        text: const Text('BMF'),
        body: _tabBody(0, const RssBmfWorkspace()),
        semanticLabel: 'BMF',
        selectedBackgroundColor: selectedBackgroundColor,
      ),
      Tab(
        icon: Image.asset(
          'assets/images/platforms/anibt-favicon.ico',
          height: 16,
          width: 16,
          fit: BoxFit.contain,
        ),
        text: const Text('AniBT'),
        body: _tabBody(1, const RssBmfAnibt()),
        semanticLabel: 'AniBT',
        selectedBackgroundColor: selectedBackgroundColor,
      ),
      Tab(
        icon: Image.asset(
          'assets/images/platforms/mikan-favicon.ico',
          height: 16,
        ),
        text: const Text('Mikan'),
        body: _tabBody(2, const RssBmfMikan()),
        semanticLabel: 'Mikan',
        selectedBackgroundColor: selectedBackgroundColor,
      ),
      Tab(
        icon: Image.asset('assets/images/platforms/comicat-favicon.ico'),
        text: const Text('Comicat'),
        body: _tabBody(3, const RssBmfComicat()),
        semanticLabel: 'Comicat',
        selectedBackgroundColor: selectedBackgroundColor,
      ),
      Tab(
        icon: Image.asset(
          'assets/images/platforms/animegarden-favicon.png',
          height: 16,
          width: 16,
          fit: BoxFit.contain,
          semanticLabel: 'Anime Garden',
        ),
        text: const Text('Anime Garden'),
        body: _tabBody(4, const RssBmfAnimeGarden()),
        semanticLabel: 'Anime Garden',
        selectedBackgroundColor: selectedBackgroundColor,
      ),
    ];
  }
}
