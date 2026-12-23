// Dart imports:
import 'dart:convert';

// Package imports:
import 'package:dio/dio.dart';

// Project imports:
import '../../core/cache/cache_manager.dart';
import '../../core/cache/subject_cache.dart';
import '../../core/constants/app_constants.dart';
import '../../core/logging/log_tool.dart';
import '../../core/services/bangumi_token_service.dart';
import '../../data/parsers/bangumi_private_parser.dart';
import '../../models/app/bangumi_mirror.dart';
import '../../models/app/response.dart';
import '../../models/bangumi/bangumi_enum.dart';
import '../../models/bangumi/bangumi_model.dart';
import '../../models/bangumi/bangumi_subject_browse.dart';
import '../../models/bangumi/request_collection.dart';
import '../../models/bangumi/request_episode.dart';
import '../../models/bangumi/request_search.dart';
import '../../models/bangumi/request_subject.dart';
import '../../models/bangumi/request_user.dart';
import '../core/client.dart';
import 'bangumi_error_handler.dart';
import 'bangumi_manager.dart';

part 'bangumi_private_api.dart';

/// bangumi.tv 的 API
/// 详细文档请参考 https://bangumi.github.io/api/
class BtrBangumiApi {
  static String _baseUrl = BTAppConstants.defaultBangumiApiBaseUrl;
  static String _siteBaseUrl = BTAppConstants.defaultBangumiSiteBaseUrl;
  static String _imageBaseUrl = BTAppConstants.defaultBangumiImageBaseUrl;
  static BangumiMirrorCatalog _mirrorCatalog = const BangumiMirrorCatalog();
  static bool _usePrivateApi = false;
  static int _routingGeneration = 0;

  static bool get usePrivateApi =>
      baseUrl == BTAppConstants.officialBangumiApiBaseUrl || _usePrivateApi;

  static int get routingGeneration => _routingGeneration;

  static void setUsePrivateApi(bool value) {
    if (_usePrivateApi != value) _routingGeneration++;
    _usePrivateApi = value;
  }

  _BangumiPrivateApi get _private => _BangumiPrivateApi(this);

  static BangumiMirrorCatalog get mirrorCatalog => _mirrorCatalog;

  static void setMirrorCatalog(BangumiMirrorCatalog value) {
    _mirrorCatalog = value;
  }

  /// 请求客户端
  late final BtrClient client;

  /// 基础 URL
  static String get baseUrl => _baseUrl;

  /// 当前站点 URL
  static String get siteBaseUrl => _siteBaseUrl;

  /// 当前图片 URL
  static String get imageBaseUrl => _imageBaseUrl;

  /// 当前 Next URL
  static String get nextBaseUrl =>
      BTAppConstants.bangumiNextBaseUrlFor(baseUrl);

  /// 启用新版接口时随 API 镜像；官方及未启用时沿用 Next 地址。
  static String get privateApiBaseUrl => usePrivateApi
      ? BTAppConstants.bangumiPrivateApiBaseUrlFor(baseUrl)
      : nextBaseUrl;

  /// 将官方 URL 改写为当前镜像 URL
  static String rewriteUrl(String value) {
    return BTAppConstants.rewriteBangumiUrl(
      value,
      apiBaseUrl: baseUrl,
      siteBaseUrl: siteBaseUrl,
      imageBaseUrl: imageBaseUrl,
      siteMirrorUrls: [
        siteBaseUrl,
        ..._mirrorCatalog.knownUrls(BangumiMirrorType.site),
      ],
      apiMirrorUrls: [
        baseUrl,
        ..._mirrorCatalog.knownUrls(BangumiMirrorType.api),
      ],
      imageMirrorUrls: [
        imageBaseUrl,
        ..._mirrorCatalog.knownUrls(BangumiMirrorType.image),
      ],
    );
  }

  /// 递归改写响应数据中的官方 URL，并保留原有 JSON 容器类型
  static dynamic rewriteResponseData(dynamic data) {
    if (data is String) return rewriteUrl(data);
    if (data is List) {
      for (var index = 0; index < data.length; index++) {
        data[index] = rewriteResponseData(data[index]);
      }
      return data;
    }
    if (data is Map) {
      for (var key in data.keys.toList()) {
        data[key] = rewriteResponseData(data[key]);
      }
      return data;
    }
    return data;
  }

  /// 更新基础 URL
  static void setBaseUrl(String value) {
    var normalized = BTAppConstants.normalizeBangumiApiUrl(value);
    if (_baseUrl != normalized) _routingGeneration++;
    _baseUrl = normalized;
  }

  /// 更新网页镜像，不影响 API 和图片地址。
  static void setSiteBaseUrl(String value) {
    _siteBaseUrl = BTAppConstants.normalizeBangumiSiteUrl(value);
  }

  /// 更新图片镜像，不影响 API 和网页地址。
  static void setImageBaseUrl(String value) {
    _imageBaseUrl = BTAppConstants.normalizeBangumiImageUrl(value);
  }

  /// 请求管理器
  final RequestManager _requestManager = RequestManager();

  final BangumiRequestAccount Function() _accountSession;
  final String? Function() _accountUsername;

  bool _ownCollection(String username) =>
      username == '-' ||
      username == _accountSession().userId?.toString() ||
      username == _accountUsername();

  /// 构造函数
  ///
  /// 账号会话需由调用方注入（生产路径走 [bangumiApiProvider]）；未注入时按匿名会话。
  BtrBangumiApi({
    BangumiTokenService? tokenService,
    BangumiRequestAccount Function()? accountSession,
    String? Function()? accountUsername,
  }) : _accountSession =
           accountSession ?? (() => (userId: null, generation: 0)),
       _accountUsername = accountUsername ?? (() => null) {
    client = BtrClient.withAuth(tokenService: tokenService);
    client.dio.options.baseUrl = baseUrl;
    client.dio.interceptors.insert(0, _BangumiBaseUrlInterceptor());
  }

  String _requestKey(
    String method,
    String path, {
    Map<String, dynamic>? queryParameters,
    Map<String, dynamic>? data,
  }) => RequestKey.http(
    method,
    Uri.parse(baseUrl).resolve(path).toString(),
    account: _accountSession(),
    queryParameters: queryParameters,
    data: data,
  );

  /// 条目模块

  /// 每日放送
  Future<BTResponse> getToday({
    bool deduplicate = true,
    bool cancelPrevious = true,
    bool useCache = true,
    Duration? cacheMaxAge,
  }) async {
    if (usePrivateApi) {
      return _private.calendar(
        useCache: useCache,
        deduplicate: deduplicate,
        cancelPrevious: cancelPrevious,
        cacheMaxAge: cacheMaxAge,
      );
    }
    if (useCache) {
      var cached = await BTCacheManager.instance.get<List<dynamic>>(
        CacheKeys.bangumiCalendar,
        maxAge: cacheMaxAge ?? CacheDuration.medium,
      );
      if (cached != null) {
        var list = cached
            .map(
              (e) =>
                  BangumiCalendarRespData.fromJson(e as Map<String, dynamic>),
            )
            .toList();
        return BangumiCalendarResp.success(data: list);
      }
    }

    try {
      var result = await _requestManager.request<Response>(
        key: _requestKey('GET', '/calendar'),
        deduplicate: deduplicate,
        cancelPrevious: cancelPrevious,
        request: (token) => client.dio.get('/calendar', cancelToken: token),
      );
      var data = result.data as List;
      var list = data
          .map(
            (e) => BangumiCalendarRespData.fromJson(e as Map<String, dynamic>),
          )
          .toList();

      if (useCache) {
        await BTCacheManager.instance.set(CacheKeys.bangumiCalendar, data);
      }

      return BangumiCalendarResp.success(data: list);
    } on DioException catch (e) {
      return handleBangumiDioException(
        e,
        fallbackMessage: 'Failed to load today',
      );
    } catch (e) {
      BTLogTool.error('Failed to load today: $e');
      return BTResponse.error(
        code: 666,
        message: 'Failed to load today',
        data: null,
      );
    }
  }

  /// 动画榜单使用浏览接口的 trends / rank，与网页排序保持一致。
  /// [year] / [month] 按放送时间筛选，月份必须与年份一起使用。
  /// 此模块始终使用 P1；V0 的搜索热度表示累计收藏人数。
  Future<BTResponse<BangumiSubjectBrowsePage>> getSubjectBrowse({
    BangumiSubjectBrowseSort sort = BangumiSubjectBrowseSort.trends,
    int page = 1,
    int? year,
    int? month,
  }) {
    assert(month == null || (year != null && month >= 1 && month <= 12));
    return _getModule(
      '$privateApiBaseUrl/p1/subjects',
      BangumiPrivateParser.subjectBrowsePage,
      queryParameters: {
        'type': BangumiSubjectType.anime.value,
        'sort': sort.name,
        'page': page,
        if (year != null) ...{'year': year, 'month': ?month},
      },
      fallbackMessage: '加载动画排行榜失败',
    );
  }

  /// 按条目类型获取热门标签；与榜单相同，始终使用 P1。
  Future<BTResponse<BangumiPageT<BangumiTag>>> getSubjectTags(
    BangumiSubjectType type, {
    int limit = 50,
    int offset = 0,
  }) => _getModule(
    '$privateApiBaseUrl/p1/channels/${type.value}/tags',
    (data) => BangumiPageT<BangumiTag>.fromJson({
      ...data as Map<String, dynamic>,
      'limit': limit,
      'offset': offset,
    }, (item) => BangumiTag.fromJson(item as Map<String, dynamic>)),
    queryParameters: {'limit': limit, 'offset': offset},
    fallbackMessage: '加载热门标签失败',
  );

  /// 条目搜索
  /// [sort] 为排序规则，有 match(默认)-匹配度, heat-收藏人数，rank-排名，score-评分
  /// 其余属性都是 filter
  /// [type] 为条目类型，或关系
  /// [tag] 为标签，且关系
  /// [airdate] 为放送日期，且关系，例：[">=2020-07-01", "<2020-10-01"]
  /// [rating] 为评分，且关系，例：[">=6", "<8"]
  /// [rank] 为排名，且关系，例：[">=100", "<=200"]
  /// [nsfw] 为是否显示 nsfw 内容，无权限与 nsfw 为 false 时无法获取 nsfw 内容
  /// 默认或者 null 会包括所有类型，true 为只返回 nsfw 内容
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
    bool? nsfw = false,
    bool deduplicate = true,
    bool cancelPrevious = true,
  }) async {
    var data = <String, dynamic>{'keyword': keyword, 'sort': sort};
    var filter = <String, dynamic>{};
    if (type.isNotEmpty) filter['type'] = type.map((e) => e.value).toList();
    if (tag != null) filter['tag'] = tag;
    if (metaTag != null) filter['meta_tags'] = metaTag;
    if (airdate != null) filter['air_date'] = airdate;
    if (rating != null) filter['rating'] = rating;
    if (rank != null) filter['rank'] = rank;
    filter['nsfw'] = nsfw;
    data['filter'] = filter;
    var params = <String, dynamic>{'limit': limit, 'offset': offset};
    // P1 的日期条件返回异常空集，小数评分会被拒绝，V0 支持这两项。
    // https://github.com/bangumi/server-private/issues/1326
    var needsPublicSearch =
        (airdate?.isNotEmpty ?? false) || (rating?.isNotEmpty ?? false);
    if (usePrivateApi && !needsPublicSearch) {
      return _private.search(
        data,
        params,
        deduplicate: deduplicate,
        cancelPrevious: cancelPrevious,
      );
    }
    BTLogTool.info('searchSubjectsData: ${jsonEncode(data)}');
    BTLogTool.info('searchSubjectsParams: ${jsonEncode(params)}');
    try {
      var result = await _requestManager.request<Response>(
        key: _requestKey(
          'POST',
          '/v0/search/subjects',
          queryParameters: params,
          data: data,
        ),
        deduplicate: deduplicate,
        cancelPrevious: cancelPrevious,
        request: (token) => client.dio.post(
          '/v0/search/subjects',
          queryParameters: params,
          data: data,
          options: Options(contentType: 'application/json'),
          cancelToken: token,
        ),
      );
      var list = BangumiPageT<BangumiSubjectSearchData>.fromJson(
        result.data as Map<String, dynamic>,
        (e) => BangumiSubjectSearchData.fromJson(e as Map<String, dynamic>),
      );
      return BangumiSubjectSearchResp.success(data: list);
    } on DioException catch (e) {
      return handleBangumiDioException(
        e,
        fallbackMessage: 'Failed to search subjects',
      );
    } catch (e) {
      BTLogTool.error('Failed to search subjects: $e');
      return BTResponse.error(
        code: 666,
        message: 'Failed to search subjects',
        data: null,
      );
    }
  }

  /// 获取番剧详情
  ///
  /// 拿到数据后顺手刷新条目详情缓存（见 [BgmSubjectCache]）：首页日历按
  /// subject id 用同一份缓存补封面与评分，这里刷新后首页就不用再拉一次。
  Future<BTResponse> getSubjectDetail(
    String id, {
    bool deduplicate = true,
    bool cancelPrevious = false,
  }) async {
    if (usePrivateApi) {
      return _private.subject(
        id,
        deduplicate: deduplicate,
        cancelPrevious: cancelPrevious,
      );
    }
    try {
      var result = await _requestManager.request<Response>(
        key: _requestKey('GET', '/v0/subjects/$id'),
        deduplicate: deduplicate,
        cancelPrevious: cancelPrevious,
        request: (token) => client.dio.get(
          '/v0/subjects/$id',
          options: Options(contentType: 'application/json'),
          cancelToken: token,
        ),
      );
      if (result.data is! Map<String, dynamic>) {
        return handleBangumiUnexpectedResponse(
          result,
          fallbackMessage: 'Failed to load subject detail',
        );
      }
      var subject = BangumiSubject.fromJson(result.data);
      await _cacheSubject(subject);
      return BangumiSubjectResp.success(data: subject);
    } on DioException catch (e) {
      return handleBangumiDioException(
        e,
        fallbackMessage: 'Failed to load subject detail',
      );
    } catch (e) {
      BTLogTool.error('Failed to load subject detail: $e');
      return BTResponse.error(
        code: 666,
        message: 'Failed to load subject detail',
        data: null,
      );
    }
  }

  /// 刷新条目详情缓存。
  ///
  /// 缓存只是加速首页补全，写失败不能影响详情本身。
  Future<void> _cacheSubject(BangumiSubject subject) async {
    try {
      await BgmSubjectCache().write(subject);
    } catch (error) {
      BTLogTool.warn('Failed to cache subject ${subject.id}: $error');
    }
  }

  /// 获取条目关联条目
  Future<BTResponse> getSubjectRelations(int id) async {
    if (usePrivateApi) {
      return _private.list(
        '/subjects/$id/relations',
        (row) => [BangumiPrivateParser.relation(row)],
      );
    }
    try {
      var resp = await client.dio.get(
        '/v0/subjects/$id/subjects',
        options: Options(contentType: 'application/json'),
      );
      var list = resp.data as List;
      var data = list
          .map(
            (e) => BangumiSubjectRelation.fromJson(e as Map<String, dynamic>),
          )
          .toList();
      return BangumiSubjectRelationsResp.success(data: data);
    } on DioException catch (e) {
      return handleBangumiDioException(
        e,
        fallbackMessage: 'Failed to load subject relations',
      );
    } catch (e) {
      BTLogTool.error('Failed to load subject relations: $e');
      return BTResponse.error(
        code: 666,
        message: 'Failed to load subject relations',
        data: null,
      );
    }
  }

  /// 获取条目角色及声优。
  Future<BTResponse<List<BangumiRelatedCharacter>>> getSubjectCharacters(
    int id,
  ) => usePrivateApi
      ? _private.list(
          '/subjects/$id/characters',
          (row) => [BangumiPrivateParser.character(row)],
        )
      : _getModule(
          '/v0/subjects/$id/characters',
          (data) => (data as List)
              .map(
                (e) =>
                    BangumiRelatedCharacter.fromJson(e as Map<String, dynamic>),
              )
              .toList(),
          fallbackMessage: '加载角色失败',
        );

  Future<BTResponse<List<BangumiRelatedPerson>>> getSubjectPersons(int id) =>
      usePrivateApi
      ? _private.list(
          '/subjects/$id/staffs/persons',
          BangumiPrivateParser.staff,
        )
      : _getModule(
          '/v0/subjects/$id/persons',
          (data) => (data as List)
              .map(
                (e) => BangumiRelatedPerson.fromJson(e as Map<String, dynamic>),
              )
              .toList(),
          fallbackMessage: '加载制作人员失败',
        );

  /// 吐槽使用 Next API 的 type / limit / offset 在服务端筛选和分页。
  /// https://github.com/bangumi/server-private/blob/master/openapi.json
  Future<BTResponse<BangumiPageT<BangumiSubjectComment>>> getSubjectComments(
    int id, {
    BangumiCollectionType? type,
    int offset = 0,
    int limit = 20,
  }) => _getModule(
    '$privateApiBaseUrl/p1/subjects/$id/comments',
    (data) {
      var json = data as Map<String, dynamic>;
      return BangumiPageT(
        total: (json['total'] as num).toInt(),
        limit: limit,
        offset: offset,
        data: (json['data'] as List)
            .map(
              (e) => BangumiSubjectComment.fromJson(e as Map<String, dynamic>),
            )
            .toList(),
      );
    },
    queryParameters: {
      if (type != null && type != BangumiCollectionType.unknown)
        'type': type.value,
      'limit': limit,
      'offset': offset,
    },
    fallbackMessage: '加载吐槽失败',
  );

  /// 条目长篇评论，按 Next API 的 limit / offset 分页。
  Future<BTResponse<BangumiPageT<BangumiSubjectReview>>> getSubjectReviews(
    int id, {
    int offset = 0,
    int limit = 20,
  }) => _getModule(
    '$privateApiBaseUrl/p1/subjects/$id/reviews',
    (data) {
      var json = data as Map<String, dynamic>;
      return BangumiPageT(
        total: (json['total'] as num).toInt(),
        limit: limit,
        offset: offset,
        data: (json['data'] as List)
            .map(
              (e) => BangumiSubjectReview.fromJson(e as Map<String, dynamic>),
            )
            .toList(),
      );
    },
    queryParameters: {'limit': limit, 'offset': offset},
    fallbackMessage: '加载评论失败',
  );

  /// 评论详情使用日志 ID，而非条目评论关联 ID。
  Future<BTResponse<BangumiReviewDetail>> getReviewDetail(int entryId) =>
      _getModule(
        '$privateApiBaseUrl/p1/blogs/$entryId',
        (data) => BangumiReviewDetail.fromJson(data as Map<String, dynamic>),
        fallbackMessage: '加载评论详情失败',
      );

  /// 日志与章节共用 Comment 结构，一次返回所有顶层回复及楼中楼。
  Future<BTResponse<List<BangumiEpisodeComment>>> getReviewComments(
    int entryId,
  ) => _getModule(
    '$privateApiBaseUrl/p1/blogs/$entryId/comments',
    (data) => (data as List)
        .map((e) => BangumiEpisodeComment.fromJson(e as Map<String, dynamic>))
        .toList(),
    fallbackMessage: '加载评论回复失败',
  );

  /// 获取章节详情（Next API）
  ///
  /// 一次返回章节本体、所属条目摘要与当前用户的章节收藏状态。
  Future<BTResponse<BangumiEpisodeDetail>> getEpisodeDetail(int id) =>
      _getModule(
        '$privateApiBaseUrl/p1/episodes/$id',
        (data) => BangumiEpisodeDetail.fromJson(data as Map<String, dynamic>),
        fallbackMessage: '加载章节详情失败',
      );

  /// 获取章节吐槽箱（Next API）
  ///
  /// 接口一次返回全部顶层吐槽及其回复，服务端不支持分页参数。
  Future<BTResponse<List<BangumiEpisodeComment>>> getEpisodeComments(int id) =>
      _getModule(
        '$privateApiBaseUrl/p1/episodes/$id/comments',
        (data) => (data as List)
            .map(
              (e) => BangumiEpisodeComment.fromJson(e as Map<String, dynamic>),
            )
            .toList(),
        fallbackMessage: '加载章节吐槽失败',
      );

  Future<BTResponse<T>> _getModule<T>(
    String path,
    T Function(dynamic data) decode, {
    Map<String, dynamic>? queryParameters,
    required String fallbackMessage,
  }) async {
    try {
      var response = await _requestManager.request<Response>(
        key: _requestKey('GET', path, queryParameters: queryParameters),
        request: (token) => client.dio.get(
          path,
          queryParameters: queryParameters,
          options: Options(contentType: 'application/json'),
          cancelToken: token,
        ),
      );
      if (response.data is! List && response.data is! Map<String, dynamic>) {
        return handleBangumiUnexpectedResponse(
          response,
          fallbackMessage: fallbackMessage,
        );
      }
      return BTResponse.success(data: decode(response.data));
    } on DioException catch (error) {
      return handleBangumiDioException(error, fallbackMessage: fallbackMessage);
    } catch (error) {
      BTLogTool.error('$fallbackMessage: $error');
      return BTResponse.error(code: 666, message: fallbackMessage, data: null);
    }
  }

  /// 获取某条目的章节信息
  Future<BTResponse> getEpisodeList(
    int id, {
    BangumiLegacyEpisodeType? type,
    int? limit,
    int? offset,
    bool deduplicate = true,
    bool cancelPrevious = false,
  }) async {
    if (usePrivateApi) {
      return _private.episodes(
        id,
        BangumiPrivateParser.episode,
        type: type?.value,
        limit: limit ?? 100,
        offset: offset ?? 0,
        deduplicate: deduplicate,
        cancelPrevious: cancelPrevious,
      );
    }
    return _getPublicEpisodeList(
      id,
      type: type,
      limit: limit,
      offset: offset,
      deduplicate: deduplicate,
      cancelPrevious: cancelPrevious,
    );
  }

  /// 放送卡片只需本篇的日期和编号，直接使用 /v0 的服务端分页。
  /// /p1 的章节适配需要全量读取后过滤，不能用于长篇的按需查询。
  Future<BTResponse<BangumiPageT<BangumiEpisode>>> getBroadcastEpisodePage(
    int id, {
    required int limit,
    required int offset,
  }) async {
    var response = await _getPublicEpisodeList(
      id,
      type: BangumiLegacyEpisodeType.main,
      limit: limit,
      offset: offset,
    );
    return BTResponse(
      code: response.code,
      message: response.message,
      data: response.data as BangumiPageT<BangumiEpisode>?,
    );
  }

  Future<BTResponse> _getPublicEpisodeList(
    int id, {
    BangumiLegacyEpisodeType? type,
    int? limit,
    int? offset,
    bool deduplicate = true,
    bool cancelPrevious = false,
  }) async {
    var params = <String, dynamic>{'subject_id': id};
    if (type != null) params['type'] = type.value;
    if (limit != null) params['limit'] = limit;
    if (offset != null) params['offset'] = offset;
    try {
      var resp = await _requestManager.request<Response>(
        key: _requestKey('GET', '/v0/episodes', queryParameters: params),
        deduplicate: deduplicate,
        cancelPrevious: cancelPrevious,
        request: (token) => client.dio.get(
          '/v0/episodes',
          queryParameters: params,
          options: Options(contentType: 'application/json'),
          cancelToken: token,
        ),
      );
      var dataList = BangumiPageT<BangumiEpisode>.fromJson(
        resp.data as Map<String, dynamic>,
        (e) => BangumiEpisode.fromJson(e as Map<String, dynamic>),
      );
      return BangumiEpisodeListResp.success(data: dataList);
    } on DioException catch (e) {
      return handleBangumiDioException(
        e,
        fallbackMessage: 'Failed to load episode list',
      );
    } catch (e) {
      BTLogTool.error('Failed to load episode list: $e');
      return BTResponse.error(
        code: 666,
        message: 'Failed to load episode list',
        data: null,
      );
    }
  }

  /// 用户模块

  /// 获取用户信息
  Future<BTResponse> getUserInfo() async {
    if (usePrivateApi) return _private.user();
    try {
      var resp = await client.dio.get(
        '/v0/me',
        options: Options(contentType: 'application/json'),
      );
      return BangumiUserInfoResp.success(
        data: BangumiUser.fromJson(resp.data as Map<String, dynamic>),
      );
    } on DioException catch (e) {
      return handleBangumiDioException(
        e,
        fallbackMessage: 'Failed to load user info',
      );
    } catch (e) {
      BTLogTool.error('Failed to load user info: $e');
      return BTResponse.error(
        code: 666,
        message: 'Failed to load user info',
        data: null,
      );
    }
  }

  /// 收藏模块

  /// 获取用户收藏
  Future<BTResponse> getCollectionSubjects({
    required String username,
    BangumiSubjectType? subjectType,
    BangumiCollectionType? collectionType,
    int? limit,
    int? offset,
    bool Function()? authScope,
  }) async {
    // /p1 exposes complete progress/private fields only for one's own list.
    if (usePrivateApi && _ownCollection(username)) {
      return _private.collections(
        subjectType: subjectType?.value,
        type: collectionType?.value,
        limit: limit ?? 30,
        offset: offset ?? 0,
        authScope: authScope,
      );
    }
    var params = <String, dynamic>{};
    if (subjectType != null) params['subject_type'] = subjectType.value;
    if (collectionType != null) params['type'] = collectionType.value;
    if (limit != null) params['limit'] = limit;
    if (offset != null) params['offset'] = offset;
    try {
      var resp = await client.dio.get(
        '/v0/users/$username/collections',
        queryParameters: params,
        options: Options(
          contentType: 'application/json',
          extra: {'authScope': ?authScope},
        ),
      );
      var dataList = BangumiPageT<BangumiUserSubjectCollection>.fromJson(
        resp.data as Map<String, dynamic>,
        (e) => BangumiUserSubjectCollection.fromJson(e as Map<String, dynamic>),
      );
      return BangumiCollectionSubjectListResp.success(data: dataList);
    } on DioException catch (e) {
      return handleBangumiDioException(
        e,
        fallbackMessage: 'Failed to load user collections',
      );
    } catch (e) {
      BTLogTool.error('Failed to load user collections: $e');
      return BTResponse.error(
        code: 666,
        message: 'Failed to load user collections',
        data: null,
      );
    }
  }

  /// 获取用户单个收藏
  Future<BTResponse> getCollectionSubject(
    String username,
    int subjectId, {
    bool deduplicate = true,
    bool cancelPrevious = false,
    bool Function()? authScope,
  }) async {
    if (usePrivateApi && _ownCollection(username)) {
      return _private.collection(
        subjectId,
        deduplicate: deduplicate,
        cancelPrevious: cancelPrevious,
        authScope: authScope,
      );
    }
    try {
      var resp = await _requestManager.request<Response>(
        key: _requestKey('GET', '/v0/users/$username/collections/$subjectId'),
        deduplicate: deduplicate,
        cancelPrevious: cancelPrevious,
        request: (token) => client.dio.get(
          '/v0/users/$username/collections/$subjectId',
          options: Options(
            contentType: 'application/json',
            extra: {'authScope': ?authScope},
          ),
          cancelToken: token,
        ),
      );
      if (resp.data is! Map<String, dynamic>) {
        return handleBangumiUnexpectedResponse(
          resp,
          fallbackMessage: 'Failed to load user collection item',
        );
      }
      if (resp.data.containsKey('request_id')) {
        var failResp = BangumiErrorDetail.fromJson(resp.data);
        return BTResponse<BangumiErrorDetail>(
          code: 404,
          message: 'User collection item not found',
          data: failResp,
        );
      }
      return BangumiCollectionSubjectItemResp.success(
        data: BangumiUserSubjectCollection.fromJson(resp.data),
      );
    } on DioException catch (e) {
      return handleBangumiDioException(
        e,
        fallbackMessage: e.response?.statusCode == 404
            ? 'User collection item not found'
            : 'Failed to load user collection item',
      );
    } catch (e) {
      BTLogTool.error('Failed to load user collection item: $e');
      return BTResponse.error(
        code: 666,
        message: 'Failed to load user collection item',
        data: null,
      );
    }
  }

  /// 新增用户单个条目的收藏
  Future<BTResponse> addCollectionSubject(
    int subjectId, {
    bool Function()? authScope,
  }) async {
    if (usePrivateApi) {
      return _private.write('/collections/subjects/$subjectId', 'PUT', {
        'type': BangumiCollectionType.wish.value,
      }, authScope: authScope);
    }
    const fallbackMessage = 'Failed to add user collection item';
    try {
      var resp = await client.dio.post(
        '/v0/users/-/collections/$subjectId',
        data: {'type': BangumiCollectionType.wish.value},
        options: Options(
          contentType: 'application/json',
          extra: {'authScope': ?authScope},
        ),
      );
      var failure = readBangumiWriteFailure(
        resp,
        fallbackMessage: fallbackMessage,
      );
      if (failure != null) return failure;
      return BTResponse.success(data: null);
    } on DioException catch (e) {
      return handleBangumiDioException(e, fallbackMessage: fallbackMessage);
    } catch (e) {
      return BTResponse.error(
        code: 666,
        message: fallbackMessage,
        data: e.toString(),
      );
    }
  }

  /// 更新用户单个条目收藏信息
  /// 直接修改完成度可能会造成预期外的错误，这边建议只修改状态\评分等信息
  /// bug: 无法修改评分，见 https://github.com/bangumi/server/issues/530
  Future<BTResponse> updateCollectionSubject(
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
    // /p1 uses a separate book-progress write. Retain the atomic /v0 operation
    // when progress is requested rather than turn it into two partial writes.
    if (usePrivateApi && ep == null && vol == null) {
      return _private.write('/collections/subjects/$subjectId', 'PUT', {
        if (type != null) 'type': type.value,
        'rate': ?rate,
        'comment': ?comment,
        'private': ?private,
        'tags': ?tags,
      }, authScope: authScope);
    }
    if (usePrivateApi &&
        type == null &&
        rate == null &&
        comment == null &&
        private == null &&
        tags == null) {
      return _private.write('/collections/subjects/$subjectId', 'PATCH', {
        'epStatus': ?ep,
        'volStatus': ?vol,
      }, authScope: authScope);
    }
    var data = <String, dynamic>{};
    if (type != null) data['type'] = type.value;
    if (rate != null) data['rate'] = rate;
    if (ep != null) data['ep_status'] = ep;
    if (vol != null) data['vol_status'] = vol;
    if (comment != null) data['comment'] = comment;
    if (private != null) data['private'] = private;
    if (tags != null) data['tags'] = tags;
    const fallbackMessage = 'Failed to update user collection item';
    try {
      var resp = await client.dio.patch(
        '/v0/users/-/collections/$subjectId',
        data: data,
        options: Options(
          contentType: 'application/json',
          extra: {'authScope': ?authScope},
        ),
      );
      var failure = readBangumiWriteFailure(
        resp,
        fallbackMessage: fallbackMessage,
      );
      if (failure != null) return failure;
      return BTResponse.success(data: resp.data);
    } on DioException catch (e) {
      return handleBangumiDioException(e, fallbackMessage: fallbackMessage);
    } catch (e) {
      BTLogTool.error('$fallbackMessage: $e');
      return BTResponse.error(
        code: 666,
        message: fallbackMessage,
        data: e.toString(),
      );
    }
  }

  /// 获取用户章节收藏
  Future<BTResponse> getCollectionEpisodes(
    int subjectId, {
    int? offset,
    int? limit,
    BangumiLegacyEpisodeType? type,
    bool deduplicate = true,
    bool cancelPrevious = false,
  }) async {
    if (usePrivateApi) {
      return _private.episodes(
        subjectId,
        BangumiPrivateParser.episodeCollection,
        type: type?.value,
        limit: limit ?? 100,
        offset: offset ?? 0,
        deduplicate: deduplicate,
        cancelPrevious: cancelPrevious,
      );
    }
    var params = <String, dynamic>{'subject_id': subjectId};
    if (offset != null) params['offset'] = offset;
    if (limit != null) params['limit'] = limit;
    if (type != null) params['type'] = type.value;
    try {
      var resp = await _requestManager.request<Response>(
        key: _requestKey(
          'GET',
          '/v0/users/-/collections/$subjectId/episodes',
          queryParameters: params,
        ),
        deduplicate: deduplicate,
        cancelPrevious: cancelPrevious,
        request: (token) => client.dio.get(
          '/v0/users/-/collections/$subjectId/episodes',
          queryParameters: params,
          options: Options(contentType: 'application/json'),
          cancelToken: token,
        ),
      );
      var dataList = BangumiPageT<BangumiUserEpisodeCollection>.fromJson(
        resp.data as Map<String, dynamic>,
        (e) => BangumiUserEpisodeCollection.fromJson(e as Map<String, dynamic>),
      );
      return BangumiCollectionEpisodeListResp.success(data: dataList);
    } on DioException catch (e) {
      return handleBangumiDioException(
        e,
        fallbackMessage: 'Failed to load user collection episodes',
      );
    } catch (e) {
      BTLogTool.error('Failed to load user collection episodes: $e');
      return BTResponse.error(
        code: 666,
        message: 'Failed to load user collection episodes',
        data: null,
      );
    }
  }

  /// 获取用户单个章节收藏
  Future<BTResponse> getCollectionEpisode(int episodeId) async {
    if (usePrivateApi) return _private.episode(episodeId);
    try {
      var resp = await client.dio.get(
        '/v0/users/-/collections/-/episodes/$episodeId',
        options: Options(contentType: 'application/json'),
      );
      if (resp.data is! Map<String, dynamic>) {
        return handleBangumiUnexpectedResponse(
          resp,
          fallbackMessage: 'Failed to load user collection episode item',
        );
      }
      return BangumiCollectionEpisodeItemResp.success(
        data: BangumiUserEpisodeCollection.fromJson(resp.data),
      );
    } on DioException catch (e) {
      return handleBangumiDioException(
        e,
        fallbackMessage: 'Failed to load user collection episode item',
      );
    } catch (e) {
      BTLogTool.error('Failed to load user collection episode item: $e');
      return BTResponse.error(
        code: 666,
        message: 'Failed to load user collection episode item',
        data: null,
      );
    }
  }

  /// 更新用户单个章节收藏信息
  Future<BTResponse> updateCollectionEpisode({
    required BangumiEpisodeCollectionType type,
    required int episode,
    bool Function()? authScope,
  }) async {
    if (usePrivateApi) {
      return _private.write('/collections/episodes/$episode', 'PATCH', {
        'type': type.value,
        'batch': false,
      }, authScope: authScope);
    }
    const fallbackMessage = 'Failed to update user collection episode item';
    try {
      var resp = await client.dio.put(
        '/v0/users/-/collections/-/episodes/$episode',
        queryParameters: {'episode_id': episode},
        data: {'type': type.value},
        options: Options(
          contentType: 'application/json',
          extra: {'authScope': ?authScope},
        ),
      );
      var failure = readBangumiWriteFailure(
        resp,
        fallbackMessage: fallbackMessage,
      );
      if (failure != null) return failure;
      return BTResponse.success(data: resp.data);
    } on DioException catch (e) {
      return handleBangumiDioException(e, fallbackMessage: fallbackMessage);
    } catch (e) {
      BTLogTool.error('$fallbackMessage: $e');
      return BTResponse.error(
        code: 666,
        message: fallbackMessage,
        data: e.toString(),
      );
    }
  }

  /// 搜索模块 ///
  /// 可以指定返回数据大小 [group] 为 small, medium, large
  /// 对应 BangumiLegacySubject(Small|Medium|Large)
  /// 由于返回内容没有 `nsfw` 字段，不支持过滤，故实际采用另一个接口
  /// 该接口测试通过，仍然保留，但是不使用
  Future<BTResponse> searchSubjectsOld(
    String keyword, {
    BangumiSubjectType type = BangumiSubjectType.anime,
    String group = 'small',
    int? start,
    int? maxResults,
  }) async {
    var params = <String, dynamic>{'type': type.value, 'responseGroup': group};
    if (start != null) params['start'] = start;
    if (maxResults != null && maxResults >= 1 && maxResults <= 25) {
      params['max_results'] = maxResults;
    }
    try {
      var resp = await client.dio.get(
        '/search/subject/$keyword',
        queryParameters: params,
        options: Options(contentType: 'application/json'),
      );
      var data = BangumiSearchListData.fromJson(resp.data);
      return BangumiSearchListResp.success(data: data);
    } on DioException catch (e) {
      return handleBangumiDioException(
        e,
        fallbackMessage: 'Failed to search subjects',
      );
    } catch (e) {
      BTLogTool.error('Failed to search subjects: $e');
      return BTResponse.error(
        code: 666,
        message: 'Failed to search subjects',
        data: null,
      );
    }
  }
}

class _BangumiBaseUrlInterceptor extends Interceptor {
  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    options.baseUrl = BtrBangumiApi.baseUrl;
    handler.next(options);
  }

  @override
  void onResponse(Response response, ResponseInterceptorHandler handler) {
    response.data = BtrBangumiApi.rewriteResponseData(response.data);
    handler.next(response);
  }
}
