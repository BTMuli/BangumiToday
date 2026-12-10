// Dart imports:
import 'dart:async';

// Flutter imports:
import 'package:flutter/services.dart';

// Package imports:
import 'package:file_selector/file_selector.dart';
import 'package:fluent_ui/fluent_ui.dart';
import 'package:path/path.dart' as path;

// Project imports:
import '../../core/services/bt_lan/lan_connection.dart';
import '../../core/services/bt_lan/lan_service.dart';
import '../../core/services/bt_lan/lan_share.dart';

Future<void> showLanFilesDialog(BuildContext context, LanShare peer) =>
    showDialog<void>(context: context, builder: (_) => _LanFilesDialog(peer));

class _LanFilesDialog extends StatefulWidget {
  const _LanFilesDialog(this.peer);
  final LanShare peer;

  @override
  State<_LanFilesDialog> createState() => _LanFilesDialogState();
}

class _LanFilesDialogState extends State<_LanFilesDialog> {
  final _code = TextEditingController();
  final _service = BTLanService.instance;
  LanConnection? _connection;
  List<LanFile> _files = [];
  String _directory = '.';
  String? _error;
  String? _busy;

  @override
  void dispose() {
    _code.dispose();
    var connection = _connection;
    if (connection != null) unawaited(_service.disconnect(connection));
    super.dispose();
  }

  Future<void> _run(String status, Future<void> Function() action) async {
    if (_busy != null) return;
    setState(() {
      _busy = status;
      _error = null;
    });
    try {
      await action();
    } catch (error) {
      if (mounted) setState(() => _error = error.toString());
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  Future<void> _connect() => _run('正在验证配对码', () async {
    if (!RegExp(r'^\d{6}$').hasMatch(_code.text)) {
      throw const FormatException('请输入发送端显示的 6 位配对码');
    }
    var connection = await _service.connect(widget.peer, _code.text);
    if (!mounted) {
      await _service.disconnect(connection);
      return;
    }
    _code.clear();
    _connection = connection;
    _files = await connection.list('.');
  });

  Future<void> _navigate(String directory) => _run('正在读取目录', () async {
    var files = await _connection!.list(directory);
    if (mounted) {
      setState(() {
        _files = files;
        _directory = directory;
      });
    }
  });

  Future<void> _download(LanFile file) => _run('正在下载 ${file.name}', () async {
    var location = await getSaveLocation(suggestedName: file.name);
    if (location != null) await _connection!.download(file, location.path);
  });

  Future<void> _upload() => _run('正在上传文件', () async {
    var file = await openFile();
    if (file == null || !mounted) return;
    await _connection!.upload(
      file.path,
      path.posix.join(_directory, file.name),
    );
    _files = await _connection!.list(_directory);
  });

  Widget _action(
    String label,
    IconData icon,
    VoidCallback action, {
    String? operation,
  }) => Tooltip(
    message: _busy ?? label,
    child: IconButton(
      onPressed: _busy == null ? action : null,
      icon: SizedBox.square(
        dimension: 18,
        child: operation != null && _busy == operation
            ? const ProgressRing(strokeWidth: 2)
            : Icon(icon, size: 18),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) => ContentDialog(
    constraints: const BoxConstraints(maxWidth: 700),
    title: Text('${widget.peer.deviceName} · ${widget.peer.shareName}'),
    content: SizedBox(
      height: _connection == null ? 220 : 410,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 12,
        children: [
          if (_error != null)
            InfoBar(title: Text(_error!), severity: InfoBarSeverity.error),
          if (_connection == null)
            InfoLabel(
              label: '发送端的配对码',
              child: TextBox(
                controller: _code,
                enabled: _busy == null,
                maxLength: 6,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                onSubmitted: _busy == null ? (_) => _connect() : null,
              ),
            )
          else ...[
            Row(
              children: [
                _action('上一级', FluentIcons.up, () {
                  if (_directory != '.') {
                    unawaited(_navigate(path.posix.dirname(_directory)));
                  }
                }),
                Expanded(
                  child: Text(
                    _directory == '.' ? '/' : '/$_directory',
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                _action(
                  '刷新',
                  FluentIcons.refresh,
                  () => unawaited(_navigate(_directory)),
                  operation: '正在读取目录',
                ),
                if (widget.peer.writable)
                  _action(
                    '上传文件（不覆盖已有文件）',
                    FluentIcons.upload,
                    () => unawaited(_upload()),
                    operation: '正在上传文件',
                  ),
              ],
            ),
            Expanded(
              child: _files.isEmpty
                  ? const Center(child: Text('目录为空'))
                  : ListView.builder(
                      itemCount: _files.length,
                      itemBuilder: (context, index) {
                        var file = _files[index];
                        return ListTile(
                          leading: Icon(
                            file.directory
                                ? FluentIcons.folder
                                : FluentIcons.page,
                          ),
                          title: Text(file.name),
                          onPressed: file.directory && _busy == null
                              ? () => _navigate(file.path)
                              : null,
                          trailing: file.directory
                              ? null
                              : _action(
                                  '下载到本机',
                                  FluentIcons.download,
                                  () => unawaited(_download(file)),
                                  operation: '正在下载 ${file.name}',
                                ),
                        );
                      },
                    ),
            ),
          ],
        ],
      ),
    ),
    actions: [
      if (_connection == null)
        FilledButton(
          onPressed: _busy == null ? _connect : null,
          child: _busy == null
              ? const Text('配对连接')
              : const SizedBox.square(
                  dimension: 18,
                  child: ProgressRing(strokeWidth: 2),
                ),
        ),
      Button(
        onPressed: () => Navigator.of(context).pop(),
        child: Text(_connection == null ? '取消' : '断开连接'),
      ),
    ],
  );
}
