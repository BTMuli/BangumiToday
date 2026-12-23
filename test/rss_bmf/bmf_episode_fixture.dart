// Project imports:
import 'package:bangumi_today/models/bangumi/bangumi_enum.dart';
import 'package:bangumi_today/models/bangumi/bangumi_model_episode.dart';

BangumiEpisode episodeFixture({
  required int number,
  required String date,
  BangumiEpType type = BangumiEpType.main,
}) => BangumiEpisode(
  id: type == BangumiEpType.main ? number : 10000 + number,
  type: type,
  name: '',
  nameCn: '',
  sort: number.toDouble(),
  ep: number.toDouble(),
  airDate: date,
  comment: 0,
  duration: '',
  desc: '',
  disc: 0,
  durationSeconds: 0,
);
