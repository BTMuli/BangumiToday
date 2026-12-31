// Package imports:
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;

// Project imports:
import 'package:bangumi_today/core/utils/subject_local_file_filter.dart';
import 'package:bangumi_today/data/repositories/subject_local_files.dart';
import 'package:bangumi_today/models/playback/playback_episode_link.dart';
import 'package:bangumi_today/models/playback/playback_item.dart';

void main() {
  test('本地列表合并目录文件与目录外关联，忽略播放历史、排除项和其他条目', () {
    var root = path.absolute('下载');
    var outside = path.absolute('下载备份', 'EP02.MKV');
    var linked = PlaybackEpisodeLink(filePath: outside, subject: 1, episode: 2);
    var local = SubjectLocalFiles(
      directory: root,
      files: ['EP01.mkv', 'EP01.ass'],
      sizes: {'EP01.mkv': 100},
      playable: [
        PlaybackItem(
          filePath: outside,
          subject: 1,
          title: '02',
          sizeBytes: 200,
        ),
        PlaybackItem(
          filePath: path.absolute('历史.mp4'),
          subject: 1,
          title: '历史',
        ),
      ],
    );
    var entries = local.entriesFor(1, [
      PlaybackEpisodeLink(
        filePath: path.join(root, 'EP01.mkv'),
        subject: 1,
        episode: 1,
      ),
      linked,
      linked,
      PlaybackEpisodeLink(
        filePath: path.absolute('排除.mkv'),
        subject: 1,
        episode: null,
      ),
      PlaybackEpisodeLink(
        filePath: path.absolute('其他.mp4'),
        subject: 2,
        episode: 3,
      ),
    ]);
    expect(entries.map((e) => e.label), ['EP01.mkv', 'EP01.ass', outside]);
    expect(entries.first.size, 100);
    expect(entries.first.externalLink, isNull);
    expect(entries.last.externalLink, same(linked));
    expect(entries.last.relativePath, isNull);
    expect(entries.last.unavailable, isFalse);
    expect(entries.last.size, 200);
    expect(
      entries.map((e) => e.label).where(SubjectLocalFileFilter.video.includes),
      ['EP01.mkv', outside],
    );
  });

  test('未设置下载目录时仍可管理暂不可播放的关联，解除后不再展示', () {
    var link = PlaybackEpisodeLink(
      filePath: path.absolute('离线共享', 'EP01.mkv'),
      subject: 42,
      episode: 1,
    );
    const local = SubjectLocalFiles();
    var entry = local.entriesFor(42, [link]).single;
    expect(entry.externalLink, same(link));
    expect(entry.unavailable, isTrue);
    expect(local.entriesFor(42, []), isEmpty);
  });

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
