// Package imports:
import 'package:flutter_test/flutter_test.dart';

// Project imports:
import 'package:bangumi_today/core/utils/subject_local_file_filter.dart';

void main() {
  test('按最终扩展名分类，不区分大小写，保留列表顺序', () {
    const files = [
      'OP.MKV',
      'notes.txt',
      'Sub/E01.sc.ASS',
      'Scans/page.JPEG',
      'OAD2.mp4',
      'Sub/E01.IDX',
      'poster.avif',
      'fonts/font.otf',
      'README',
      'sample.mkv.txt',
    ];

    expect(files.where(SubjectLocalFileFilter.all.includes), files);
    expect(files.where(SubjectLocalFileFilter.video.includes), [
      files[0],
      files[4],
    ]);
    expect(files.where(SubjectLocalFileFilter.subtitle.includes), [
      files[2],
      files[5],
    ]);
    expect(files.where(SubjectLocalFileFilter.image.includes), [
      files[3],
      files[6],
    ]);
    expect(files.where(SubjectLocalFileFilter.other.includes), [
      files[1],
      files[7],
      files[8],
      files[9],
    ]);
  });

  test('没有指定类别的文件时返回空列表', () {
    expect(
      [
        'poster.webp',
        'script.srt',
      ].where(SubjectLocalFileFilter.video.includes),
      isEmpty,
    );
  });
}
