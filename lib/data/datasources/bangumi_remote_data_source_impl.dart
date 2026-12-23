// Project imports:
import '../../models/app/response.dart';
import '../../models/bangumi/bangumi_enum.dart';
import '../../models/bangumi/bangumi_model.dart';
import '../../models/bangumi/bangumi_subject_browse.dart';
import '../../models/bangumi/request_subject.dart';
import '../../request/bangumi/bangumi_api.dart';
import 'bangumi_remote_data_source.dart';

class BTBangumiRemoteDataSourceImpl implements BTBangumiRemoteDataSource {
  final BtrBangumiApi _api;

  BTBangumiRemoteDataSourceImpl({required BtrBangumiApi api}) : _api = api;

  @override
  Future<BTResponse<List<BangumiCalendarRespData>>> getToday() async {
    var response = await _api.getToday();
    return BTResponse(
      code: response.code,
      message: response.message,
      data: response.data as List<BangumiCalendarRespData>?,
    );
  }

  @override
  Future<BTResponse<BangumiSubjectBrowsePage>> getSubjectBrowse({
    BangumiSubjectBrowseSort sort = BangumiSubjectBrowseSort.trends,
    int page = 1,
    int? year,
    int? month,
  }) => _api.getSubjectBrowse(sort: sort, page: page, year: year, month: month);

  @override
  Future<dynamic> searchSubjects(
    String keyword, {
    String sort = 'match',
    int offset = 0,
    int limit = 10,
    List<BangumiSubjectType> type = const [BangumiSubjectType.anime],
    List<String>? tag,
    List<String>? metaTag,
    List<String>? airdate,
    List<String>? rating,
    List<String>? rank,
    bool? nsfw,
  }) async {
    return await _api.searchSubjects(
      keyword,
      sort: sort,
      offset: offset,
      limit: limit,
      type: type,
      tag: tag,
      metaTag: metaTag,
      airdate: airdate,
      rating: rating,
      rank: rank,
      nsfw: nsfw,
    );
  }

  @override
  Future<BTResponse<BangumiPageT<BangumiTag>>> getSubjectTags(
    BangumiSubjectType type, {
    int limit = 50,
    int offset = 0,
  }) => _api.getSubjectTags(type, limit: limit, offset: offset);

  @override
  Future<BTResponse<BangumiSubject>> getSubjectDetail(String id) async {
    var response = await _api.getSubjectDetail(id);
    return BTResponse(
      code: response.code,
      message: response.message,
      data: response.data as BangumiSubject?,
    );
  }

  @override
  Future<BTResponse<List<BangumiSubjectRelation>>> getSubjectRelations(
    int id,
  ) async {
    var response = await _api.getSubjectRelations(id);
    return BTResponse(
      code: response.code,
      message: response.message,
      data: response.data as List<BangumiSubjectRelation>?,
    );
  }

  @override
  Future<BTResponse<List<BangumiRelatedCharacter>>> getSubjectCharacters(
    int id,
  ) => _api.getSubjectCharacters(id);

  @override
  Future<BTResponse<List<BangumiRelatedPerson>>> getSubjectPersons(int id) =>
      _api.getSubjectPersons(id);

  @override
  Future<BTResponse<BangumiPageT<BangumiSubjectComment>>> getSubjectComments(
    int id, {
    BangumiCollectionType? type,
    int offset = 0,
    int limit = 20,
  }) => _api.getSubjectComments(id, type: type, offset: offset, limit: limit);

  @override
  Future<BTResponse<BangumiPageT<BangumiSubjectReview>>> getSubjectReviews(
    int id, {
    int offset = 0,
    int limit = 20,
  }) => _api.getSubjectReviews(id, offset: offset, limit: limit);

  @override
  Future<BTResponse<BangumiReviewDetail>> getReviewDetail(int entryId) =>
      _api.getReviewDetail(entryId);

  @override
  Future<BTResponse<List<BangumiEpisodeComment>>> getReviewComments(
    int entryId,
  ) => _api.getReviewComments(entryId);

  @override
  Future<BTResponse<BangumiPageT<BangumiEpisode>>> getEpisodeList(
    int id, {
    BangumiLegacyEpisodeType? type,
    int? limit,
    int? offset,
  }) async {
    var response = await _api.getEpisodeList(
      id,
      type: type,
      limit: limit,
      offset: offset,
    );
    return BTResponse(
      code: response.code,
      message: response.message,
      data: response.data as BangumiPageT<BangumiEpisode>?,
    );
  }

  @override
  Future<BTResponse<BangumiPageT<BangumiEpisode>>> getBroadcastEpisodePage(
    int id, {
    required int limit,
    required int offset,
  }) => _api.getBroadcastEpisodePage(id, limit: limit, offset: offset);

  @override
  Future<BTResponse<BangumiEpisodeDetail>> getEpisodeDetail(int episodeId) =>
      _api.getEpisodeDetail(episodeId);

  @override
  Future<BTResponse<List<BangumiEpisodeComment>>> getEpisodeComments(
    int episodeId,
  ) => _api.getEpisodeComments(episodeId);

  @override
  Future<BTResponse<BangumiUser>> getUserInfo() async {
    var response = await _api.getUserInfo();
    return BTResponse(
      code: response.code,
      message: response.message,
      data: response.data as BangumiUser?,
    );
  }

  @override
  Future<BTResponse<BangumiPageT<BangumiUserSubjectCollection>>>
  getCollectionSubjects({
    String? username,
    BangumiSubjectType? subjectType,
    BangumiCollectionType? collectionType,
    int? limit,
    int? offset,
    bool Function()? authScope,
  }) async {
    var response = await _api.getCollectionSubjects(
      username: username ?? '-',
      subjectType: subjectType,
      collectionType: collectionType,
      limit: limit,
      offset: offset,
      authScope: authScope,
    );
    return BTResponse(
      code: response.code,
      message: response.message,
      data: response.data as BangumiPageT<BangumiUserSubjectCollection>?,
    );
  }

  @override
  Future<BTResponse<BangumiUserSubjectCollection>> getCollectionSubject(
    String username,
    int subjectId, {
    bool fresh = false,
    bool Function()? authScope,
  }) async {
    var response = await _api.getCollectionSubject(
      username,
      subjectId,
      deduplicate: !fresh,
      authScope: authScope,
    );
    return BTResponse(
      code: response.code,
      message: response.message,
      data: response.code == 0
          ? response.data as BangumiUserSubjectCollection?
          : null,
    );
  }

  @override
  Future<BTResponse<void>> addCollectionSubject(
    int subjectId, {
    bool Function()? authScope,
  }) async {
    var response = await _api.addCollectionSubject(
      subjectId,
      authScope: authScope,
    );
    return BTResponse(
      code: response.code,
      message: response.message,
      data: null,
    );
  }

  @override
  Future<BTResponse<void>> updateCollectionSubject(
    int subjectId, {
    BangumiCollectionType? type,
    int? rate,
    int? ep,
    int? vol,
    String? comment,
    bool? private,
    List<String>? tags,
    bool Function()? authScope,
  }) async {
    var response = await _api.updateCollectionSubject(
      subjectId,
      type: type,
      rate: rate,
      ep: ep,
      vol: vol,
      comment: comment,
      private: private,
      tags: tags,
      authScope: authScope,
    );
    return BTResponse(
      code: response.code,
      message: response.message,
      data: null,
    );
  }

  @override
  Future<BTResponse<BangumiPageT<BangumiUserEpisodeCollection>>>
  getCollectionEpisodes(
    int subjectId, {
    int? offset,
    int? limit,
    BangumiLegacyEpisodeType? type,
  }) async {
    var response = await _api.getCollectionEpisodes(
      subjectId,
      offset: offset,
      limit: limit,
      type: type,
    );
    return BTResponse(
      code: response.code,
      message: response.message,
      data: response.data as BangumiPageT<BangumiUserEpisodeCollection>?,
    );
  }

  @override
  Future<BTResponse<BangumiUserEpisodeCollection>> getCollectionEpisode(
    int episodeId,
  ) async {
    var response = await _api.getCollectionEpisode(episodeId);
    return BTResponse(
      code: response.code,
      message: response.message,
      data: response.data as BangumiUserEpisodeCollection?,
    );
  }

  @override
  Future<BTResponse<void>> updateCollectionEpisode({
    required BangumiEpisodeCollectionType type,
    required int episode,
    bool Function()? authScope,
  }) async {
    var response = await _api.updateCollectionEpisode(
      type: type,
      episode: episode,
      authScope: authScope,
    );
    return BTResponse(
      code: response.code,
      message: response.message,
      data: null,
    );
  }
}
