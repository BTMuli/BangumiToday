// Package imports:
import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_material_design_icons/flutter_material_design_icons.dart';

// Project imports:
import '../../core/utils/subject_local_file_filter.dart';
import '../common/bt_icon_toggle_group.dart';

extension LocalFileFilterPresentation on SubjectLocalFileFilter {
  String get label => switch (this) {
    SubjectLocalFileFilter.all => '全部',
    SubjectLocalFileFilter.video => '视频',
    SubjectLocalFileFilter.subtitle => '字幕',
    SubjectLocalFileFilter.image => '图像',
    SubjectLocalFileFilter.other => '其他',
  };

  IconData get _icon => switch (this) {
    SubjectLocalFileFilter.all => MdiIcons.fileMultipleOutline,
    SubjectLocalFileFilter.video => MdiIcons.fileVideoOutline,
    SubjectLocalFileFilter.subtitle => MdiIcons.subtitlesOutline,
    SubjectLocalFileFilter.image => MdiIcons.imageOutline,
    SubjectLocalFileFilter.other => MdiIcons.fileOutline,
  };
}

class LocalFileFilterToggle extends StatelessWidget {
  const LocalFileFilterToggle({
    super.key,
    required this.value,
    required this.onChanged,
  });

  final SubjectLocalFileFilter value;
  final ValueChanged<SubjectLocalFileFilter> onChanged;

  @override
  Widget build(BuildContext context) {
    return BTIconToggleGroup<SubjectLocalFileFilter>(
      value: value,
      options: [
        for (var filter in SubjectLocalFileFilter.values)
          BTIconToggleOption(
            value: filter,
            label: filter.label,
            icon: filter._icon,
          ),
      ],
      onChanged: onChanged,
    );
  }
}
