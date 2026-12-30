// Dart imports:
import 'dart:async';
import 'dart:convert';
import 'dart:io';

// Flutter imports:
import 'package:flutter/services.dart';

// Package imports:
import 'package:file_selector/file_selector.dart';
import 'package:fluent_ui/fluent_ui.dart';

// Project imports:
import '../../core/services/bt_lan/lan_service.dart';
import '../../core/services/bt_lan/lan_share.dart';
import '../../core/services/download_directory.dart';
import '../../core/theme/bt_theme.dart';
import '../../database/app/app_config.dart';
import '../../ui/bt_dialog.dart';
import '../../ui/bt_infobar.dart';
import '../../widgets/common/bt_animations.dart';
import '../../widgets/common/bt_icon_toggle_group.dart';
import '../../widgets/common/bt_selectable_text.dart';
import '../../widgets/common/bt_setting_section.dart';

class AppConfigLanWidget extends StatefulWidget {
  const AppConfigLanWidget({super.key});

  @override
  State<AppConfigLanWidget> createState() => _AppConfigLanWidgetState();
}

class _AppConfigLanWidgetState extends State<AppConfigLanWidget> {
  final _service = BTLanService.instance;
  final _directory = TextEditingController();
  final _share = TextEditingController();
  final _name = TextEditingController(text: Platform.localHostname);
  final _host = TextEditingController();
  final _macAccount = TextEditingController();
  final _authorizationCode = TextEditingController();
  (String, String)? _authorizingPeer;
  bool _redeeming = false;
  bool _writable = false;
  bool _loaded = false;
  bool _scanned = false;
  bool _choosing = false;
  int _role = 0;
  (String, String)? _opening;
  (String, String)? _disconnecting;
  LanExport? _lastExport;
  Future<bool>? _shareCheck;
  List<LanShare> _shares = const [];
  Set<String>? _connected;
  Object? _connectionError;
  int _checkGeneration = 0;
  bool _checkingConnections = false;
  Timer? _afterOpen;
  late final AppLifecycleListener _lifecycle;

  bool get _busy => _opening != null || _disconnecting != null || _redeeming;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(
      onResume: () {
        if (_role == 1 && !_busy) {
          unawaited(_refreshConnections());
        } else if (_role == 0 && !_service.changingPublisher) {
          setState(() => _shareCheck = null);
        }
      },
    );
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      var value = await BtsAppConfig().read('lanPublisher');
      if (!mounted) return;
      if (value != null && value.isNotEmpty) {
        var saved = jsonDecode(value) as Map<String, dynamic>;
        _directory.text = saved['directory'] as String;
        _share.text = saved['shareName'] as String;
        _lastExport = (directory: _directory.text, shareName: _share.text);
        _name.text = saved['deviceName'] as String;
        _writable = saved['writable'] as bool;
        _macAccount.text = saved['macAccount'] as String? ?? '';
      }
    } catch (error) {
      if (mounted) await BtInfobar.error(context, '读取局域网配置失败：$error');
    } finally {
      if (mounted) setState(() => _loaded = true);
    }
  }

  @override
  void dispose() {
    _afterOpen?.cancel();
    _lifecycle.dispose();
    _directory.dispose();
    _share.dispose();
    _name.dispose();
    _host.dispose();
    _macAccount.dispose();
    _authorizationCode.dispose();
    super.dispose();
  }

  Future<void> _chooseDirectory() async {
    setState(() => _choosing = true);
    try {
      var directory = await getDirectoryPath();
      if (directory != null && mounted) _directory.text = directory;
    } catch (error) {
      if (mounted) await BtInfobar.error(context, '选择共享目录失败：$error');
    } finally {
      if (mounted) setState(() => _choosing = false);
    }
  }

  Future<void> _togglePublishing() async {
    var stopping = _service.publishing;
    try {
      if (stopping) {
        await _service.stopPublishing();
      } else {
        var target = (
          directory: _directory.text.trim(),
          shareName: _share.text.trim(),
        );
        await _service.startPublishing(
          directory: target.directory,
          shareName: target.shareName,
          deviceName: _name.text.trim(),
          writable: _writable,
          macAccount: _macAccount.text.trim(),
        );
        _lastExport = target;
      }
    } catch (error) {
      if (mounted) {
        await BtInfobar.error(
          context,
          '${stopping ? '停止广播' : '发布共享'}失败：$error',
        );
      }
    } finally {
      if (mounted) setState(() => _shareCheck = null);
    }
  }

  Future<void> _closeShare(LanExport target) async {
    var confirmed = await showConfirmAction(
      context,
      title: '关闭 SMB 共享「${target.shareName}」？',
      content:
          '${target.directory}\n\n'
          '将停止广播并断开所有设备对此共享的访问。正在写入的数据可能丢失，请先停止下载并关闭文件。'
          '本地目录和文件会保留。'
          '${Platform.isWindows ? '此共享的访问权限设置也会被移除。' : ''}',
      confirmText: '关闭共享',
    );
    if (!confirmed || !mounted) return;
    try {
      await _service.closeSystemShare(target);
      if (!mounted) return;
      setState(() => _shareCheck = Future.value(false));
      await BtInfobar.success(context, '已关闭 SMB 共享「${target.shareName}」');
    } catch (error) {
      if (!mounted) return;
      setState(() => _shareCheck = null);
      await BtInfobar.error(context, '未能关闭 SMB 共享：$error');
    }
  }

  Future<void> _refreshConnections() async {
    if (!mounted) return;
    _afterOpen?.cancel();
    var generation = ++_checkGeneration;
    setState(() => _checkingConnections = true);
    try {
      var shares = await _service.savedShares();
      if (!mounted || generation != _checkGeneration) return;
      setState(() => _shares = shares);
      var connected = await _service.connectedShares(shares);
      if (!mounted || generation != _checkGeneration) return;
      setState(() {
        _connected = connected;
        _connectionError = null;
      });
    } catch (error) {
      if (!mounted || generation != _checkGeneration) return;
      setState(() {
        _connected = null;
        _connectionError = error;
      });
    } finally {
      if (mounted && generation == _checkGeneration) {
        setState(() => _checkingConnections = false);
      }
    }
  }

  Future<void> _disconnect(LanShare peer) async {
    if (_busy) return;
    setState(() => _disconnecting = peer.key);
    try {
      await _service.disconnectSmb(peer);
      if (mounted) {
        unawaited(BtInfobar.success(context, '已断开本机与「${peer.shareName}」的连接'));
      }
    } catch (error) {
      if (mounted) {
        unawaited(BtInfobar.error(context, '断开 SMB 连接失败：$error'));
      }
    } finally {
      if (mounted) await _refreshConnections();
      if (mounted) setState(() => _disconnecting = null);
    }
  }

  Future<void> _discover() async {
    setState(() => _scanned = false);
    try {
      await _service.discover(host: _host.text);
      await _refreshConnections();
      if (mounted) setState(() => _scanned = true);
    } catch (error) {
      if (mounted) await BtInfobar.error(context, '查找共享失败：$error');
    }
  }

  Future<void> _open(LanShare peer) async {
    if (_busy) return;
    setState(() => _opening = peer.key);
    try {
      await openSmbShare(context, peer);
    } finally {
      if (mounted) await _refreshConnections();
      if (mounted) {
        setState(() => _opening = null);
        // Explorer/Finder can finish mounting after the launch call returns.
        if (_connected?.contains(peer.uncPath) == false) {
          _afterOpen = Timer(const Duration(seconds: 2), _refreshConnections);
        }
      }
    }
  }

  Future<void> _copy(LanShare peer) async {
    try {
      await Clipboard.setData(
        ClipboardData(
          text: Platform.isWindows ? peer.windowsPath : peer.smbUri.toString(),
        ),
      );
      if (mounted) await BtInfobar.success(context, '已复制共享地址');
    } catch (error) {
      if (mounted) await BtInfobar.error(context, '复制共享地址失败：$error');
    }
  }

  Future<void> _redeem(LanShare peer) async {
    if (_busy) return;
    setState(() => _redeeming = true);
    var saved = false;
    try {
      await _service.authorization.redeem(peer, _authorizationCode.text);
      saved = true;
      if (!mounted) return;
      _authorizationCode.clear();
      await _service.rootFor(peer);
      if (!mounted) return;
      unawaited(BtInfobar.success(context, 'SMB 账号已连接并保存，可直接选择共享目录'));
    } catch (error) {
      if (!mounted) return;
      if (saved) {
        unawaited(BtInfobar.warn(context, '授权已保存，连接共享失败，稍后可直接重试：$error'));
      } else {
        unawaited(BtInfobar.error(context, 'SMB 授权失败：$error'));
      }
    } finally {
      if (mounted) await _refreshConnections();
      if (mounted) {
        setState(() {
          if (saved) _authorizingPeer = null;
          _redeeming = false;
        });
      }
    }
  }

  Future<void> _copyText(String value) async {
    try {
      await Clipboard.setData(ClipboardData(text: value));
      if (mounted) await BtInfobar.success(context, '已复制');
    } catch (error) {
      if (mounted) await BtInfobar.error(context, '复制失败：$error');
    }
  }

  Widget _action({
    required String label,
    required IconData icon,
    required VoidCallback? onPressed,
    bool loading = false,
  }) => Tooltip(
    message: label,
    child: Semantics(
      label: label,
      button: true,
      child: IconButton(
        onPressed: onPressed,
        icon: SizedBox.square(
          dimension: 18,
          child: loading
              ? const ProgressRing(strokeWidth: 2)
              : Icon(icon, size: 18),
        ),
      ),
    ),
  );

  Widget _field(String label, TextEditingController controller, bool enabled) =>
      InfoLabel(
        label: label,
        child: TextBox(controller: controller, enabled: enabled),
      );

  Widget _systemShareRow(LanExport target) => FutureBuilder<bool>(
    future: _shareCheck ??= _service.systemShareEnabled(target),
    builder: (context, snapshot) {
      var checking = snapshot.connectionState != ConnectionState.done;
      var enabled = snapshot.data;
      var busy = _service.changingPublisher || checking || _choosing;
      var status = _service.closingShare
          ? '正在关闭'
          : checking
          ? '正在检查'
          : switch (enabled) {
              true => '已开启',
              false => '已关闭',
              null => '状态未知',
            };
      return Row(
        children: [
          Expanded(
            child: Tooltip(
              message: snapshot.error?.toString() ?? target.directory,
              child: Text('SMB 共享$status · ${target.shareName}'),
            ),
          ),
          _action(
            label: checking ? '正在检查 SMB 共享' : '刷新 SMB 共享状态',
            icon: FluentIcons.refresh,
            loading: checking,
            onPressed: busy ? null : () => setState(() => _shareCheck = null),
          ),
          _action(
            label: _service.closingShare
                ? '正在关闭 SMB 共享'
                : enabled == false
                ? 'SMB 共享已关闭'
                : '关闭 SMB 共享并断开所有设备',
            icon: FluentIcons.plug_disconnected,
            loading: _service.closingShare,
            onPressed: busy || enabled == false
                ? null
                : () => _closeShare(target),
          ),
        ],
      );
    },
  );

  String _connectionStatus(LanShare peer) {
    if (_disconnecting == peer.key) return '正在断开';
    if (_opening == peer.key) return '正在打开';
    if (_redeeming && _authorizingPeer == peer.key) return '正在授权连接';
    if (_connectionError != null) return '连接状态未知';
    if (_connected == null) return '正在检查';
    return _connected!.contains(peer.uncPath) ? '已连接' : '未连接';
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([_service, _service.authorization]),
    builder: (context, _) {
      var editable =
          _loaded &&
          !_choosing &&
          !_service.publishing &&
          !_service.changingPublisher;
      var roleLocked =
          _service.publishing ||
          _service.changingPublisher ||
          _service.scanning ||
          _busy;
      var roleHint = _service.publishing || _service.changingPublisher
          ? '请先停止广播再切换角色'
          : _service.scanning
          ? '查找完成后可切换角色'
          : _busy
          ? '操作完成后可切换角色'
          : null;
      String toggleLabel(String label, String? reason) =>
          reason == null ? label : '$label：$reason';
      var discovered = {for (var peer in _service.peers) peer.key};
      return BTSettingSection(
        icon: FluentIcons.network_tower,
        title: '局域网共享',
        subtitle: _role == 0 ? '发送端' : '接收端',
        initiallyExpanded: false,
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 8,
          children: [
            BTIconToggleGroup<int>(
              value: _role,
              options: [
                BTIconToggleOption(
                  value: 0,
                  label: toggleLabel('我是发送端', roleHint),
                  icon: FluentIcons.upload,
                ),
                BTIconToggleOption(
                  value: 1,
                  label: toggleLabel('我是接收端', roleHint),
                  icon: FluentIcons.download,
                ),
              ],
              onChanged: roleLocked
                  ? null
                  : (value) {
                      setState(() {
                        _role = value;
                        _shareCheck = null;
                      });
                      if (value == 1) unawaited(_refreshConnections());
                    },
            ),
          ],
        ),
        children: [
          Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 12,
              children: [
                if (_role == 0) ...[
                  Row(
                    children: [
                      Expanded(
                        child: Wrap(
                          spacing: 16,
                          runSpacing: 8,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            if (_service.closingShare)
                              Text(_service.publishing ? '正在停止广播' : '未广播')
                            else if (_service.changingPublisher)
                              Text(_service.publisherStatus ?? '正在更新发布状态')
                            else if (_service.publishing) ...[
                              const _PublishingStatus(),
                              const _PublisherAddresses(),
                              if (_service.authorization.status
                                  case var status?)
                                Text(status),
                              if (_service.authorization.invitationCode
                                  case var code?)
                                _action(
                                  label: '复制一次性授权码（5 分钟有效）',
                                  icon: FluentIcons.copy,
                                  onPressed: () => _copyText(code),
                                ),
                              if (_service.authorization.busy)
                                _action(
                                  label: '取消本次 SMB 授权',
                                  icon: FluentIcons.cancel,
                                  onPressed: _service.authorization.cancel,
                                ),
                              if (_service.publisherAccount?.isNotEmpty == true)
                                Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    BTSelectableText(
                                      '账户 ${_service.publisherAccount}',
                                    ),
                                    _action(
                                      label: '复制 SMB 登录账户（使用账户密码，不是 PIN）',
                                      icon: FluentIcons.copy,
                                      onPressed: () => unawaited(
                                        _copyText(_service.publisherAccount!),
                                      ),
                                    ),
                                  ],
                                ),
                            ] else
                              const Text('未广播'),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      _action(
                        label: _service.changingPublisher
                            ? _service.publisherStatus ?? '正在更新发布状态'
                            : _service.publishing
                            ? '停止广播（保留 SMB 共享和现有连接）'
                            : '开启 SMB 共享并广播',
                        icon: _service.publishing
                            ? FluentIcons.stop
                            : FluentIcons.play,
                        loading:
                            _service.changingPublisher &&
                            !_service.closingShare,
                        onPressed:
                            !_loaded || _choosing || _service.changingPublisher
                            ? null
                            : _togglePublishing,
                      ),
                    ],
                  ),
                  if (_lastExport case var target?)
                    Builder(builder: (_) => _systemShareRow(target)),
                  Text(
                    Platform.isWindows
                        ? '接收端可使用当前 Windows 账户及登录密码连接。停止广播后仍可通过共享地址访问。'
                        : '账户启用与登录由系统完成。停止广播后仍可通过共享地址访问。',
                  ),
                  _field('设备名称', _name, editable),
                  InfoLabel(
                    label: '本地共享目录',
                    child: Row(
                      children: [
                        Expanded(
                          child: TextBox(
                            controller: _directory,
                            readOnly: true,
                          ),
                        ),
                        const SizedBox(width: 8),
                        _action(
                          label: '选择本地共享目录',
                          icon: FluentIcons.folder_open,
                          loading: _choosing,
                          onPressed: editable ? _chooseDirectory : null,
                        ),
                      ],
                    ),
                  ),
                  _field('SMB 共享名', _share, editable),
                  if (Platform.isMacOS)
                    _field('SMB 共享账户（留空使用当前账户）', _macAccount, editable),
                  ToggleSwitch(
                    checked: _writable,
                    content: const Text('允许写入共享目录'),
                    onChanged: editable
                        ? (value) => setState(() => _writable = value)
                        : null,
                  ),
                  if (_service.publisherError case var error?)
                    InfoBar(
                      title: Text(error),
                      severity: InfoBarSeverity.error,
                    ),
                ] else ...[
                  InfoLabel(
                    label: '发送端 IPv4 地址（留空搜索当前网段）',
                    child: Row(
                      children: [
                        Expanded(
                          child: TextBox(
                            controller: _host,
                            enabled: !_service.scanning && !_busy,
                            onSubmitted: _service.scanning || _busy
                                ? null
                                : (_) => _discover(),
                          ),
                        ),
                        const SizedBox(width: 8),
                        _action(
                          label: _service.scanning ? '正在查找共享' : '查找共享',
                          icon: FluentIcons.search,
                          loading: _service.scanning,
                          onPressed: _service.scanning || _busy
                              ? null
                              : _discover,
                        ),
                        _action(
                          label: _checkingConnections
                              ? '正在检查 SMB 连接'
                              : '刷新 SMB 连接状态',
                          icon: FluentIcons.refresh,
                          loading: _checkingConnections,
                          onPressed:
                              _service.scanning || _busy || _checkingConnections
                              ? null
                              : _refreshConnections,
                        ),
                      ],
                    ),
                  ),
                  if (_connectionError case var error?)
                    InfoBar(
                      title: Text('读取 SMB 连接状态失败：$error'),
                      severity: InfoBarSeverity.warning,
                    ),
                  for (var peer in _shares) ...[
                    ListTile(
                      title: Text('${peer.deviceName} · ${peer.shareName}'),
                      subtitle: Text(
                        '${peer.address} · '
                        'SMB ${_connectionStatus(peer)} · '
                        '${discovered.contains(peer.key) ? '已发现' : '已保存'} · '
                        '${peer.writable ? '可写' : '只读'}',
                      ),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          _action(
                            label: _opening == peer.key
                                ? '正在连接共享'
                                : '打开 SMB 共享（由系统验证访问权限）',
                            icon: FluentIcons.open_folder_horizontal,
                            loading: _opening == peer.key,
                            onPressed: !_busy && !_service.scanning
                                ? () => _open(peer)
                                : null,
                          ),
                          _action(
                            label: _disconnecting == peer.key
                                ? '正在断开 SMB 连接'
                                : _connected?.contains(peer.uncPath) == false
                                ? '本机未连接此共享'
                                : '断开本机 SMB 连接（保留授权）',
                            icon: FluentIcons.plug_disconnected,
                            loading: _disconnecting == peer.key,
                            onPressed:
                                _busy ||
                                    _service.scanning ||
                                    _connected?.contains(peer.uncPath) == false
                                ? null
                                : () => _disconnect(peer),
                          ),
                          _action(
                            label: '复制共享地址',
                            icon: FluentIcons.copy,
                            onPressed: () => _copy(peer),
                          ),
                          if (peer.supportsInvitation &&
                              (Platform.isWindows || Platform.isMacOS))
                            _action(
                              label: '使用发送端的 SMB 授权码',
                              icon: FluentIcons.link,
                              onPressed: _busy || _service.scanning
                                  ? null
                                  : () => setState(() {
                                      _authorizationCode.clear();
                                      _authorizingPeer =
                                          _authorizingPeer == peer.key
                                          ? null
                                          : peer.key;
                                    }),
                            ),
                        ],
                      ),
                    ),
                    if (_authorizingPeer == peer.key)
                      Row(
                        spacing: 8,
                        children: [
                          Expanded(
                            child: TextBox(
                              controller: _authorizationCode,
                              placeholder: '粘贴一次性 SMB 授权码',
                              obscureText: true,
                              enabled: !_busy && !_service.scanning,
                              onSubmitted: (_) => _redeem(peer),
                            ),
                          ),
                          _action(
                            label: '确认 SMB 授权',
                            icon: FluentIcons.accept,
                            loading: _redeeming,
                            onPressed: _busy || _service.scanning
                                ? null
                                : () => _redeem(peer),
                          ),
                        ],
                      ),
                  ],
                  if (_scanned && _service.peers.isEmpty)
                    const Text(
                      '未发现共享。跨网段请填写发送端 IP；'
                      '同网段请检查网络与 UDP 45839 防火墙规则。',
                    ),
                ],
              ],
            ),
          ),
        ],
      );
    },
  );
}

class _PublishingStatus extends StatelessWidget {
  const _PublishingStatus();

  @override
  Widget build(BuildContext context) {
    var color = BTColors.successLight(context);
    var dot = SizedBox.square(
      dimension: 8,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: color,
          shape: BoxShape.circle,
          boxShadow: [
            BoxShadow(
              color: color.withValues(alpha: 0.4),
              blurRadius: 6,
              spreadRadius: 1,
            ),
          ],
        ),
      ),
    );
    return Row(
      mainAxisSize: MainAxisSize.min,
      spacing: 8,
      children: [
        if (MediaQuery.disableAnimationsOf(context))
          dot
        else
          RepaintBoundary(
            child: BTPulseAnimation(minScale: 0.8, maxScale: 1.2, child: dot),
          ),
        Text(
          '正在广播',
          style: TextStyle(color: color, fontWeight: FontWeight.w600),
        ),
      ],
    );
  }
}

class _PublisherAddresses extends StatefulWidget {
  const _PublisherAddresses();

  @override
  State<_PublisherAddresses> createState() => _PublisherAddressesState();
}

class _PublisherAddressesState extends State<_PublisherAddresses> {
  late Future<List<NetworkInterface>> _interfaces = _readInterfaces();

  Future<List<NetworkInterface>> _readInterfaces() =>
      NetworkInterface.list(type: InternetAddressType.IPv4);

  Future<void> _copyAddress(String address) async {
    try {
      await Clipboard.setData(ClipboardData(text: address));
      if (mounted) await BtInfobar.success(context, '已复制，可在接收端粘贴查找');
    } catch (error) {
      if (mounted) await BtInfobar.error(context, '复制发送端地址失败：$error');
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<List<NetworkInterface>>(
    future: _interfaces,
    builder: (context, snapshot) {
      var addresses = <String, String>{
        for (var interface in snapshot.data ?? <NetworkInterface>[])
          for (var address in interface.addresses)
            if (!address.isLoopback && isLanAddress(address.address))
              address.address: interface.name,
      };
      var loading = snapshot.connectionState != ConnectionState.done;
      return Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 12,
        runSpacing: 8,
        children: [
          for (var address in addresses.entries)
            Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 4,
              children: [
                Tooltip(
                  message: address.value,
                  child: BTSelectableText(address.key),
                ),
                Tooltip(
                  message:
                      '复制 ${address.key}（${address.value}），'
                      '在接收端粘贴查找',
                  child: IconButton(
                    onPressed: () => _copyAddress(address.key),
                    icon: const Icon(FluentIcons.copy, size: 18),
                  ),
                ),
                if (Platform.isWindows)
                  Tooltip(
                    message: '为此地址生成一次性 SMB 授权码',
                    child: IconButton(
                      onPressed: BTLanService.instance.authorization.busy
                          ? null
                          : () => BTLanService.instance.authorization.invite(
                              address.key,
                            ),
                      icon: const Icon(FluentIcons.link, size: 18),
                    ),
                  ),
              ],
            ),
          if (addresses.isEmpty)
            Tooltip(
              message: loading
                  ? '正在获取本机地址'
                  : snapshot.hasError
                  ? '读取本机地址失败，点击重试'
                  : '未找到局域网 IPv4 地址，检查网络连接后点击重试',
              child: IconButton(
                onPressed: loading
                    ? null
                    : () => setState(() => _interfaces = _readInterfaces()),
                icon: SizedBox.square(
                  dimension: 18,
                  child: loading
                      ? const ProgressRing(strokeWidth: 2)
                      : const Icon(FluentIcons.refresh, size: 18),
                ),
              ),
            ),
        ],
      );
    },
  );
}
