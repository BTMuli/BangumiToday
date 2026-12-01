// Package imports:
import 'package:device_info_plus/device_info_plus.dart';
import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_material_design_icons/flutter_material_design_icons.dart';

// Project imports:
import '../../ui/bt_icon.dart';
import '../../widgets/common/bt_setting_section.dart';

class AppConfigDeviceWidget extends StatefulWidget {
  const AppConfigDeviceWidget({super.key});

  @override
  State<AppConfigDeviceWidget> createState() => _AppConfigDeviceWidgetState();
}

class _AppConfigDeviceWidgetState extends State<AppConfigDeviceWidget> {
  late Future<BaseDeviceInfo> _deviceInfo;

  @override
  void initState() {
    super.initState();
    _deviceInfo = _readDeviceInfo();
  }

  Future<BaseDeviceInfo> _readDeviceInfo() =>
      DeviceInfoPlugin().deviceInfo.timeout(const Duration(seconds: 10));

  /// 构建 Windows 设备信息
  Widget buildWinDeviceInfo(WindowsDeviceInfo diw) {
    return BTSettingSection(
      icon: MdiIcons.laptopAccount,
      title: '设备信息',
      subtitle: diw.productName,
      initiallyExpanded: false,
      children: [
        ListTile(
          leading: const BtIcon(MdiIcons.laptop),
          title: const Text('所在平台'),
          subtitle: Text(
            'Windows ${diw.displayVersion} '
            '${diw.majorVersion}.${diw.minorVersion}.${diw.buildNumber}'
            '(${diw.buildLab})',
          ),
        ),
        ListTile(
          leading: const BtIcon(MdiIcons.devices),
          title: const Text('设备'),
          subtitle: Text('${diw.computerName} ${diw.productId}'),
        ),
        ListTile(
          leading: const BtIcon(MdiIcons.identifier),
          title: const Text('标识符'),
          subtitle: Text(diw.deviceId.substring(1, diw.deviceId.length - 1)),
        ),
      ],
    );
  }

  /// 构建 macOS 设备信息。
  Widget buildMacDeviceInfo(MacOsDeviceInfo info) {
    return BTSettingSection(
      icon: MdiIcons.laptopAccount,
      title: '设备信息',
      subtitle: info.modelName,
      initiallyExpanded: false,
      children: [
        ListTile(
          leading: const BtIcon(MdiIcons.laptop),
          title: const Text('所在平台'),
          subtitle: Text(
            'macOS ${info.majorVersion}.${info.minorVersion}.'
            '${info.patchVersion} (${info.arch})',
          ),
        ),
        ListTile(
          leading: const BtIcon(MdiIcons.devices),
          title: const Text('设备'),
          subtitle: Text('${info.computerName} (${info.model})'),
        ),
        if (info.systemGUID case var guid? when guid.isNotEmpty)
          ListTile(
            leading: const BtIcon(MdiIcons.identifier),
            title: const Text('标识符'),
            subtitle: Text(guid),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<BaseDeviceInfo>(
      future: _deviceInfo,
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.done) {
          if (snapshot.data case WindowsDeviceInfo info) {
            return buildWinDeviceInfo(info);
          }
          if (snapshot.data case MacOsDeviceInfo info) {
            return buildMacDeviceInfo(info);
          }
        }
        var loading = snapshot.connectionState != ConnectionState.done;
        return BTSettingSection(
          icon: MdiIcons.laptopAccount,
          title: '设备信息',
          subtitle: loading
              ? '正在读取设备信息…'
              : snapshot.hasError
              ? '无法读取设备信息'
              : '当前平台暂不支持设备信息',
          initiallyExpanded: false,
          trailing: loading
              ? const SizedBox.square(
                  dimension: 16,
                  child: ProgressRing(strokeWidth: 2),
                )
              : snapshot.hasError
              ? Tooltip(
                  message: '重新读取设备信息',
                  child: IconButton(
                    icon: const Icon(FluentIcons.refresh, size: 16),
                    onPressed: () {
                      setState(() => _deviceInfo = _readDeviceInfo());
                    },
                  ),
                )
              : null,
        );
      },
    );
  }
}
