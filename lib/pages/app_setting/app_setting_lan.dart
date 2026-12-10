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
import '../../ui/bt_infobar.dart';
import '../../widgets/common/bt_animations.dart';
import '../../widgets/common/bt_icon_toggle_group.dart';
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

  @override
  void initState() {
    super.initState();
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
    try {
      if (_service.publishing) {
        await _service.stopPublishing();
      } else {
        await _service.startPublishing(
          directory: _directory.text.trim(),
          shareName: _share.text.trim(),
          deviceName: _name.text.trim(),
          writable: _writable,
          macAccount: _macAccount.text.trim(),
        );
      }
    } catch (error) {
      if (mounted) await BtInfobar.error(context, '发布共享失败：$error');
    }
  }

  Future<void> _discover() async {
    setState(() => _scanned = false);
    try {
      await _service.discover(host: _host.text);
      if (mounted) setState(() => _scanned = true);
    } catch (error) {
      if (mounted) await BtInfobar.error(context, '查找共享失败：$error');
    }
  }

  Future<void> _open(LanShare peer) async {
    if (_opening != null) return;
    setState(() => _opening = peer.key);
    try {
      await openSmbShare(context, peer);
    } catch (error) {
      if (mounted) await BtInfobar.error(context, '打开共享失败：$error');
    } finally {
      if (mounted) setState(() => _opening = null);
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
    if (_redeeming) return;
    setState(() => _redeeming = true);
    var saved = false;
    try {
      await _service.authorization.redeem(peer, _authorizationCode.text);
      saved = true;
      if (!mounted) return;
      _authorizationCode.clear();
      setState(() => _authorizingPeer = null);
      await _service.rootFor(peer);
      if (!mounted) return;
      await BtInfobar.success(context, 'SMB 账号已连接并保存，可直接选择共享目录');
    } catch (error) {
      if (!mounted) return;
      if (saved) {
        await BtInfobar.warn(context, '授权已保存，连接共享失败，稍后可直接重试：$error');
      } else {
        await BtInfobar.error(context, 'SMB 授权失败：$error');
      }
    } finally {
      if (mounted) setState(() => _redeeming = false);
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
          _service.scanning;
      var roleHint = _service.publishing || _service.changingPublisher
          ? '请先停止发布再切换角色'
          : _service.scanning
          ? '查找完成后可切换角色'
          : null;
      String toggleLabel(String label, String? reason) =>
          reason == null ? label : '$label：$reason';
      return BTSettingSection(
        icon: FluentIcons.network_tower,
        title: '局域网共享',
        subtitle: '在设备间共享目录',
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
                  : (value) => setState(() => _role = value),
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
                            if (_service.publishing) ...[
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
                                    SelectableText(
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
                              const Text('未发布'),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      _action(
                        label: _service.changingPublisher
                            ? _service.publisherStatus ?? '正在更新发布状态'
                            : _service.publishing
                            ? '停止发布'
                            : '开始发布',
                        icon: _service.publishing
                            ? FluentIcons.stop
                            : FluentIcons.play,
                        loading: _service.changingPublisher,
                        onPressed:
                            !_loaded || _choosing || _service.changingPublisher
                            ? null
                            : _togglePublishing,
                      ),
                    ],
                  ),
                  Text(
                    Platform.isWindows
                        ? '发布时自动检查并配置 SMB 共享，缺失时请求管理员授权。'
                              '接收端使用当前 Windows 账户及登录密码连接。'
                              '停止发布不会关闭系统共享。'
                        : '发布时检查并配置 SMB 共享，缺失时请求系统授权。'
                              '账户启用与登录由系统完成。停止发布不会关闭系统共享。',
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
                            enabled: !_service.scanning,
                            onSubmitted: _service.scanning
                                ? null
                                : (_) => _discover(),
                          ),
                        ),
                        const SizedBox(width: 8),
                        _action(
                          label: _service.scanning ? '正在查找共享' : '查找共享',
                          icon: FluentIcons.search,
                          loading: _service.scanning,
                          onPressed: _service.scanning ? null : _discover,
                        ),
                      ],
                    ),
                  ),
                  for (var peer in _service.peers) ...[
                    ListTile(
                      title: Text('${peer.deviceName} · ${peer.shareName}'),
                      subtitle: Text(
                        '${peer.address} · '
                        'SMB · '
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
                            onPressed: _opening == null
                                ? () => _open(peer)
                                : null,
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
                              onPressed: _redeeming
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
                              enabled: !_redeeming,
                              onSubmitted: (_) => _redeem(peer),
                            ),
                          ),
                          _action(
                            label: '确认 SMB 授权',
                            icon: FluentIcons.accept,
                            loading: _redeeming,
                            onPressed: _redeeming ? null : () => _redeem(peer),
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
          '正在发布',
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
                  child: SelectableText(address.key),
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
