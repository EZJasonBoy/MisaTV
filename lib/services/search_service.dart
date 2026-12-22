import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import '../core/logging/app_log.dart';
import '../models/site_config.dart';
import '../models/vod.dart';
import 'jar_spider/spider_failure.dart';
import 'matching/search_query.dart';
import 'matching/source_ranking.dart';
import 'matching/title_matching.dart';
import 'search_round.dart';
import 'source_circuit_breaker.dart';
import 'source_service.dart';

class SearchService {
  SearchService(
    this.sourceService, {
    SourceCircuitBreaker? breaker,
    this.roundBudget,
  }) : breaker = breaker ?? SourceCircuitBreaker();
  final SourceService sourceService;

  /// 源健康度：连续失败按阶梯冷却，成功一次自愈。
  final SourceCircuitBreaker breaker;

  /// 一轮搜索结束后回调。只在正常结束时触发一次。
  void Function()? onRoundFinished;

  /// 健康度变化（失败 / 成功）后回调，由 AppState 负责落盘。
  void Function()? onHealthChanged;

  /// 健康记录的身份：同一个 key 在不同订阅里可能指向不同 API，带上 api 避免串状态。
  static String healthKeyOf(SourceBean site) => '${site.key}\u0000${site.api}';

  /// 设置页手动体检的结果同步给熔断器：成功即自愈，失败计入连续失败。
  void markSiteHealthy(SourceBean site) {
    breaker.recordSuccess(healthKeyOf(site));
    onHealthChanged?.call();
  }

  void markSiteFailed(SourceBean site, Object error) {
    breaker.recordFailure(healthKeyOf(site), error);
    onHealthChanged?.call();
  }

  static const _emitInterval = Duration(milliseconds: 80);
  static const _cacheTtl = Duration(minutes: 5);
  static const _cacheMax = 300;

  /// 关键词级聚合缓存：同一个词 + 同一批参与源，几分钟内重搜直接返回上一轮
  /// 合并结果（从详情页返回再搜同一个词时不必重新逐源合并排序）。
  static const _queryCacheTtl = Duration(minutes: 3);
  static const _queryCacheMax = 40;

  /// 用户搜索只限制单源耗时，排队不占用后续站点的时间。
  /// 自动换源仍有整轮上限，调用方也可以显式指定预算。
  static const _autoSwitchBudget = Duration(seconds: 35);
  final Duration? roundBudget;

  /// 同源同关键词的短期结果缓存：搜索页来回切关键词时不必重复打源站。
  final Map<String, _SearchCacheEntry> _cache = {};

  /// 关键词级聚合缓存（见 [_queryCacheTtl]）。
  final Map<String, _QueryCacheEntry> _queryCache = {};

  /// 搜索代际号：`search()` 每调用一次自增，旧代际的结果一律丢弃。
  int _generation = 0;

  /// 当前这一轮的取消入口。打开详情 / 播放时调用 [cancelActiveRound]，
  /// 让搜索立刻收口并释放正被搜索占用的 JAR host，避免详情取链排在搜索后面。
  void Function({required bool superseded})? _cancelActiveRound;

  /// [generation] 非空时仅在当前活动轮次仍是该代际时才取消；
  /// 自动换源持有自己的代际号，用户新开的搜索轮次不会被误取消。
  void cancelActiveRound({int? generation}) {
    if (generation != null && generation != _generation) return;
    _cancelActiveRound?.call(superseded: false);
  }

  void clearCache() {
    _cache.clear();
    _queryCache.clear();
  }

  /// [sites] 应是已按当前运行时就绪情况筛过的可用站点（见 `AppState.usableSites`）。
  ///
  /// 这里不能再按 `SourceBean.supported` 过滤：JAR 蜘蛛的 `supported` 恒为 false，
  /// 只能由 `AppState.isSiteUsable` 结合 `jarReady` 判定；旧写法会把全部 JAR 源
  /// 排除在搜索之外，表现为「搜什么都是 0 条」。
  Stream<SearchProgress> search(
    String keyword,
    List<SourceBean> sites, {
    Set<String> blockedSources = const {},
    AutoSwitchSearchFilter? autoFilter,
  }) {
    // 结构化语法：`year:2024 type:电影 -广告` 等在这里拆开。
    // 关键词之外的条件只能就地过滤（CMS 接口不接受附加字段），见 search_query.dart。
    // 单源收窄不在这里做 —— 搜索页的 `@源名` 已经收窄了 scope。
    final parsed = parseSearchQuery(keyword);
    final query = parsed.keyword;
    final usable = sites
        .where((s) => s.searchable == 1 && !blockedSources.contains(s.key))
        .toList();
    final siteByKey = <String, SourceBean>{
      for (final site in usable) site.key: site,
    };

    /// 结果排序：CMS 优先，其次 Kazumi，再 JS/PY，最后 JAR/加固壳。
    /// 慢源（尤其需要启动 JVM 的 JAR）不把 CMS 结果往后挤。
    int tierOf(VodItem item) {
      final site = siteByKey[item.sourceKey];
      if (site == null) return 4;
      if (site.isJarSpider) return 3;
      if (site.type == 3) return 2;
      if (site.isKazumi) return 1;
      return 0;
    }

    final controller = StreamController<SearchProgress>();
    // 每次 search() 领一个代际号：流的消费者可以「先取消订阅、再发起新搜索」，
    // 而 cancel 回调与在途的源请求不是同步的 —— 旧搜索的 emit 仍可能在
    // 新搜索已经开始之后才到达。用代际号让旧搜索彻底闭嘴，而不是只靠布尔位。
    _cancelActiveRound?.call(superseded: true);
    final generation = ++_generation;
    _cancelActiveRound = null;
    sourceService.beginSearchRound(generation);
    var cancelled = false;
    var closed = false;
    bool stale() => cancelled || closed || generation != _generation;
    Timer? emitTimer;
    Timer? budgetTimer;
    controller.onCancel = () {
      cancelled = true;
      emitTimer?.cancel();
      budgetTimer?.cancel();
      if (generation == _generation) _cancelActiveRound = null;
      if (!closed) sourceService.cancelSearchRound(generation);
    };
    // 关键词级聚合缓存命中：直接回放上一轮的最终结果（finished），不再打源站。
    // 聚合结果已应用年份、分类等条件，不能只用去掉条件的关键词命中。
    final queryKey = jsonEncode([
      keyword.trim(),
      for (final s in usable) healthKeyOf(s),
    ]);
    final cachedRound = _queryCache[queryKey];
    if (cachedRound != null) {
      if (DateTime.now().difference(cachedRound.at) < _queryCacheTtl) {
        final cached = cachedRound.progress;
        // 缓存命中也要按本轮 autoFilter 重算排除项：普通查询与自动查询
        // 交替命中同一关键词缓存时不能复用上一轮的结论。
        final exclusions = <String, String>{};
        if (autoFilter != null) {
          final seen = <String>{};
          void evaluate(VodItem item) {
            final key = '${item.sourceKey}|${item.id}';
            if (!seen.add(key)) return;
            final verdict = autoFilter.evaluate(item);
            if (!verdict.autoEligible) {
              exclusions[key] = verdict.reason ?? 'autoExcluded';
            }
          }

          if (cached.sourceItems.isNotEmpty) {
            for (final items in cached.sourceItems.values) {
              items.forEach(evaluate);
            }
          } else {
            cached.aggregatedItems.forEach(evaluate);
          }
        }
        controller.add(
          SearchProgress(
            items: cached.items,
            allItems: cached.allItems,
            perSource: cached.perSource,
            sourceItems: cached.sourceItems,
            done: cached.done,
            total: cached.total,
            finished: cached.finished,
            timedOut: cached.timedOut,
            filterSummary: cached.filterSummary,
            autoExclusions: exclusions,
            generation: generation,
          ),
        );
        controller.close();
        return controller.stream;
      }
      _queryCache.remove(queryKey);
    }
    if (query.isEmpty || usable.isEmpty) {
      controller.add(
        SearchProgress(
          items: const [],
          perSource: const [],
          done: 0,
          total: usable.length,
          finished: true,
        ),
      );
      controller.close();
      return controller.stream;
    }

    // 增量合并：不再每来一个源就重新扫描全部结果。
    final merged = <String, VodItem>{};
    final counts = <String, int>{};
    final perSource = <SearchPerSource>[];
    final sourceItems = <String, List<VodItem>>{};
    final autoExclusions = <String, String>{};
    var done = 0;
    // 关键词级缓存只存「干净」的一轮：有源失败 / 被跳过 / 超时收口都不存，
    // 否则重搜会一直回放旧结果，熔断恢复与零结果探测就永远等不到。
    var skipped = 0;
    // 相关度分只跟片名有关：每次上屏都对全部条目重算，源多时是明显的 CPU 热点
    // （低端安卓 / TV 上每次 emit 都掉帧）。按片名缓存一次即可。
    final scores = <String, int>{};
    int scoreOf(String name) =>
        scores.putIfAbsent(name, () => searchTitleScore(query, name));

    void absorb(VodItem item) {
      // 结构化过滤（year / type / area / 排除词）在 `run()` 里对 rawItems 做过；
      // 这里只做合并去重。相关性不参与过滤，只参与排序（见 snapshot()）。
      final key = _dedupeKey(item);
      counts[key] = (counts[key] ?? 0) + 1;
      final existing = merged[key];
      if (existing == null) {
        merged[key] = item;
        return;
      }
      // 同片多源：保留响应更快的源类型（CMS），顺带补封面。
      final keep = tierOf(item) < tierOf(existing) ? item : existing;
      final other = identical(keep, item) ? existing : item;
      final pic = keep.pic.isEmpty && other.pic.isNotEmpty ? other.pic : null;
      merged[key] = (pic == null && identical(keep, existing))
          ? existing
          : _copyItem(keep, pic: pic);
    }

    List<VodItem> rankItems(List<VodItem> out) {
      // 相关度优先：名称完全一致 > 前缀 > 包含 > 模糊相似；同级再按源类型。
      final ranked = [
        for (final item in out) (item: item, score: scoreOf(item.name)),
      ];
      ranked.sort((a, b) {
        final byScore = b.score.compareTo(a.score);
        if (byScore != 0) return byScore;
        final byTier = tierOf(a.item).compareTo(tierOf(b.item));
        if (byTier != 0) return byTier;
        final byName = a.item.name.compareTo(b.item.name);
        if (byName != 0) return byName;
        final bySource = a.item.sourceName.compareTo(b.item.sourceName);
        if (bySource != 0) return bySource;
        return a.item.id.compareTo(b.item.id);
      });
      return [for (final row in ranked) row.item];
    }

    List<VodItem> snapshot() {
      final out = <VodItem>[];
      for (final entry in merged.entries) {
        final others = (counts[entry.key] ?? 1) - 1;
        final same = others > 0 ? others : 0;
        final item = entry.value;
        out.add(
          same == item.sameFromOtherSources
              ? item
              : _copyItem(item, sameFromOtherSources: same),
        );
      }
      return rankItems(out);
    }

    /// 「全部」必须与各分类计数一致：保留每个源的原始条目，不做跨源同名去重。
    /// 否则网盘/CMS 先返回的同名资源会把视频网站结果折叠掉。
    List<VodItem> allSnapshot() {
      final out = <VodItem>[];
      for (final list in sourceItems.values) {
        for (final item in list) {
          final others = (counts[_dedupeKey(item)] ?? 1) - 1;
          final same = others > 0 ? others : 0;
          out.add(
            same == item.sameFromOtherSources
                ? item
                : _copyItem(item, sameFromOtherSources: same),
          );
        }
      }
      return rankItems(out);
    }

    void emit({required bool finished, bool timedOut = false}) {
      if (stale()) return;
      if (finished) {
        emitTimer?.cancel();
        budgetTimer?.cancel();
      }
      final progress = SearchProgress(
        items: snapshot(),
        allItems: allSnapshot(),
        perSource: List.of(perSource),
        sourceItems: Map<String, List<VodItem>>.from(sourceItems),
        done: done,
        total: usable.length,
        skipped: skipped,
        finished: finished,
        timedOut: timedOut,
        filterSummary: parsed.filterSummary,
        autoExclusions: Map<String, String>.from(autoExclusions),
        generation: generation,
      );
      controller.add(progress);
      if (finished) {
        closed = true;
        _cancelActiveRound = null;
        final hits = perSource.where((s) => s.status == 'ok').length;
        final empty = perSource.where((s) => s.status == 'empty').length;
        final total = usable.length;
        final failures = done - hits - empty - skipped;
        final results = progress.aggregatedItems.length;
        AppLog.i(
          'search',
          '搜索结束 完成=$done/$total 命中=$hits 空=$empty '
              '跳过=$skipped 失败=$failures 条目=$results',
        );
        onRoundFinished?.call();
        if (!timedOut && failures == 0 && skipped == 0) {
          _rememberQuery(queryKey, progress);
        }
        unawaited(controller.close());
      }
    }

    // 按固定间隔合并刷新。源持续返回时也要上屏，不能反复推迟到最后。
    void scheduleEmit() {
      if (done >= usable.length) {
        emit(finished: true);
      } else {
        emitTimer ??= Timer(_emitInterval, () {
          emitTimer = null;
          emit(finished: false);
        });
      }
    }

    Future<void> run(SourceBean site) async {
      final started = DateTime.now().millisecondsSinceEpoch;
      final healthKey = healthKeyOf(site);
      try {
        // 同源同关键词 5 分钟内直接复用结果，不重复请求源站。
        final cacheKey = '$healthKey\u0000$query';
        final cached = _cache[cacheKey];
        final fresh =
            cached != null && DateTime.now().difference(cached.at) < _cacheTtl;
        if (cached != null && !fresh) _cache.remove(cacheKey);
        List<VodItem>? cachedItems;
        if (cached != null && fresh) cachedItems = cached.items;
        List<VodItem> rawItems;
        if (cachedItems != null) {
          rawItems = cachedItems;
        } else {
          // 蜘蛛源（尤其常驻 JVM 首次 init）比 CMS 慢得多，给它更宽的窗口；
          // 但也别无限等：本机日志 364 次采样里最慢一次是 32.5 秒。以前是
          // timeout+35，默认 15 秒就变成 50 秒，一个卡死源能把整轮拖到 50 秒以上。
          final timeoutSeconds = site.type == 3
              ? (site.timeout + 15).clamp(20, 45)
              : site.timeout + 3;
          try {
            // 轮次号放进 Zone：JAR 蜘蛛在排队起 JVM 前会比对当前轮次，
            // 新搜索 / 取消 / 预算到期后旧调用直接退出，不再后台跑几分钟。
            rawItems = await runZoned(
              () => sourceService.search(site, query),
              zoneValues: {searchRoundZoneKey: generation},
            ).timeout(Duration(seconds: timeoutSeconds));
          } catch (e) {
            // 只有真正打到源站失败才计入健康度；本地处理异常不背这个锅。
            // 已过期 / 被取消的搜索也不能写健康度：它可能属于上一轮用户已放弃
            // 的关键词，污染熔断器会让该源在后续正常搜索里被误判为冷却中。
            if (e is! SearchCancelledException && !stale()) {
              breaker.recordFailure(healthKey, e);
              onHealthChanged?.call();
            }
            rethrow;
          }
          if (stale()) return;
          breaker.recordSuccess(healthKey);
          // 空结果不是故障。只在播放器自动换源时利用历史空结果减少探测。
          if (rawItems.isEmpty) {
            breaker.recordEmpty(healthKey);
          } else {
            breaker.recordHit(healthKey);
          }
          onHealthChanged?.call();
          _remember(cacheKey, rawItems);
        }
        if (stale()) return;
        // 「只看某个源」用的是 sourceItems，它同样要经过结构化过滤
        // （`year:` / `type:` / `area:` / 排除词——那些是用户显式写的条件）。
        //
        // **不做相关性过滤**：任何基于字符串的相关性判定都会误杀译名与别名
        // （「NARUTO」vs「火影忍者」在字符串层面毫无关系）。误杀的代价是
        // 「这个源搜不到东西」，比多显示几条噪音严重得多。相关度只用于排序，
        // 见下方 snapshot()。
        final items = <VodItem>[
          for (final e in rawItems)
            if (parsed.accepts(
              name: e.name,
              year: e.year,
              type: e.type,
              area: e.area,
            ))
              VodItem(
                id: e.id,
                name: e.name,
                pic: e.pic,
                remarks: e.remarks,
                year: e.year,
                area: e.area,
                type: e.type,
                sourceKey: e.sourceKey,
                tag: e.tag,
                sourceName: site.displayName,
              ),
        ];
        for (final item in items) {
          if (autoFilter != null) {
            final verdict = autoFilter.evaluate(item);
            if (!verdict.autoEligible) {
              autoExclusions['${item.sourceKey}|${item.id}'] =
                  verdict.reason ?? 'autoExcluded';
            }
          }
          absorb(item);
        }
        sourceItems[site.key] = items;
        final ms = DateTime.now().millisecondsSinceEpoch - started;
        perSource.add(
          SearchPerSource(
            key: site.key,
            name: site.displayName,
            status: items.isEmpty ? 'empty' : 'ok',
            count: items.length,
            ms: ms,
          ),
        );
        AppLog.i(
          'search',
          '源 ${site.key} ${cachedItems != null ? '缓存 ' : ''}'
              '${items.isEmpty ? '空' : '${items.length} 条'} ${ms}ms',
        );
      } catch (e) {
        if (stale()) return;
        if (e is SearchCancelledException) {
          skipped++;
          perSource.add(
            SearchPerSource(
              key: site.key,
              name: site.displayName,
              status: 'error',
              error: '搜索已取消',
            ),
          );
          return;
        }
        final ms = DateTime.now().millisecondsSinceEpoch - started;
        // 原始错误常常是英文堆栈或一句「常驻蜘蛛调用失败」，用户看不出该做什么。
        // 这里归因成「缺少运行时 / 源失效 / 网络异常…」并附上下一步动作；
        // 完整原文仍然写进日志，排查时不受影响。
        final failure = classifySpiderFailure(e);
        perSource.add(
          SearchPerSource(
            key: site.key,
            name: site.displayName,
            status: 'error',
            error: failure.message,
            ms: ms,
          ),
        );
        AppLog.e('search', '源 ${site.key} 失败 ${ms}ms（${failure.kind.name}）', e);
      } finally {
        if (!stale()) {
          done++;
          scheduleEmit();
        }
      }
    }

    // 源健康度：冷却中的源直接跳过，但仍以失败状态出现在 perSource 里，
    // 避免用户以为这个源根本没参与搜索。冷却结束会自动放行一次探测。
    final available = <SourceBean>[];
    for (final site in usable) {
      final key = healthKeyOf(site);
      if (breaker.isAvailable(key)) {
        // 长期「成功但 0 条」的源：隔几轮放行一次探测，其余轮次直接跳过。
        if (autoFilter != null && breaker.shouldSkipAsEmpty(key)) {
          perSource.add(
            SearchPerSource(
              key: site.key,
              name: site.displayName,
              status: 'error',
              error:
                  '长期无结果，暂时跳过（每 ${SourceCircuitBreaker.emptyProbeEvery} '
                  '次搜索探测一次）',
              ms: 0,
            ),
          );
          sourceItems[site.key] = const <VodItem>[];
          done++;
          skipped++;
          continue;
        }
        available.add(site);
        continue;
      }
      final minutes = _cooldownMinutes(breaker.cooldownRemaining(key));
      perSource.add(
        SearchPerSource(
          key: site.key,
          name: site.displayName,
          status: 'error',
          error: '近期连续失败，冷却中（约 $minutes 分钟）；可在设置中体检后恢复',
          ms: 0,
        ),
      );
      sourceItems[site.key] = const <VodItem>[];
      done++;
      skipped++;
    }
    if (available.isEmpty) {
      emit(finished: true);
      return controller.stream;
    }

    final cmsSites = _orderByHealth(available.where((s) => s.type != 3));
    final spiderSites = _orderByHealth(
      available.where((s) => s.type == 3),
      jarLast: true,
    );

    Future<void> runPool(
      List<SourceBean> pool,
      int concurrency, {
      int? jarLimit,
    }) async {
      // 同一 JAR 的站点共用常驻 JVM。只把有空位的站点交给 run() 开始计时，
      // 其余留在队列中，避免占满所有 worker 或在等待 JVM 时超时。
      final ready = Queue<SourceBean>();
      final waiting = <String, Queue<SourceBean>>{};
      final slots = <String, int>{};
      final globalJar = sourceService.jar.globalJar.trim();
      String? group(SourceBean site) {
        if (jarLimit == null || !site.isJarSpider) return null;
        final jar = site.jar.trim();
        return jar.isEmpty ? globalJar : jar;
      }

      for (final site in pool) {
        final key = group(site);
        if (key != null) {
          final used = slots[key] ?? 0;
          if (used >= jarLimit!) {
            (waiting[key] ??= Queue<SourceBean>()).add(site);
            continue;
          }
          slots[key] = used + 1;
        }
        ready.add(site);
      }
      Future<void> worker() async {
        while (!stale() && ready.isNotEmpty) {
          final site = ready.removeFirst();
          await run(site);
          final deferred = waiting[group(site)];
          if (deferred != null && deferred.isNotEmpty) {
            ready.add(deferred.removeFirst());
          }
        }
      }

      final count = ready.length.clamp(0, concurrency);
      await Future.wait([for (var i = 0; i < count; i++) worker()]);
    }

    final budget =
        roundBudget ?? (autoFilter == null ? null : _autoSwitchBudget);
    if (budget != null) {
      budgetTimer = Timer(budget, () {
        if (stale()) return;
        AppLog.i('search', '搜索达到整轮时间预算');
        sourceService.cancelSearchRound(generation);
        emit(finished: true, timedOut: true);
      });
    }

    _cancelActiveRound = ({required bool superseded}) {
      if (stale()) return;
      if (superseded) {
        // 下一轮 beginSearchRound 会中止旧 JAR 请求，旧流只发 done，不覆盖新结果。
        closed = true;
        emitTimer?.cancel();
        budgetTimer?.cancel();
        unawaited(controller.close());
        return;
      }
      AppLog.i('search', '取消本轮剩余搜索');
      sourceService.cancelSearchRound(generation);
      emit(finished: true, timedOut: true);
    };

    // 分池并发，慢源不阻塞 CMS。每个源仅在真正派发时启动自己的超时。
    if (autoFilter == null) scheduleEmit();
    unawaited(runPool(cmsSites, 16));
    unawaited(
      runPool(spiderSites, 32, jarLimit: sourceService.jar.searchPoolLimit),
    );
    return controller.stream;
  }

  /// 同档内按健康度排：健康 / 未知（0 次失败）→ 近期单次失败 → 原顺序兜底。
  ///
  /// [jarLast] 用于蜘蛛池：JAR / 加固壳需要冷启动 JVM，仍排在 JS / PY 之后。
  List<SourceBean> _orderByHealth(
    Iterable<SourceBean> sites, {
    bool jarLast = false,
  }) {
    final rows = <({SourceBean site, int index, int jar, int failures})>[];
    var index = 0;
    for (final site in sites) {
      rows.add((
        site: site,
        index: index++,
        jar: jarLast && site.isJarSpider ? 1 : 0,
        failures: breaker.failureCount(healthKeyOf(site)),
      ));
    }
    rows.sort((a, b) {
      final byJar = a.jar.compareTo(b.jar);
      if (byJar != 0) return byJar;
      final byFailures = a.failures.compareTo(b.failures);
      if (byFailures != 0) return byFailures;
      return a.index - b.index;
    });
    return [for (final row in rows) row.site];
  }

  static int _cooldownMinutes(Duration remaining) {
    final minutes = (remaining.inSeconds + 59) ~/ 60;
    return minutes < 1 ? 1 : minutes;
  }

  void _remember(String key, List<VodItem> items) {
    if (_cache.length >= _cacheMax && !_cache.containsKey(key)) {
      String? oldestKey;
      DateTime? oldestAt;
      for (final entry in _cache.entries) {
        if (oldestAt == null || entry.value.at.isBefore(oldestAt)) {
          oldestAt = entry.value.at;
          oldestKey = entry.key;
        }
      }
      if (oldestKey != null) _cache.remove(oldestKey);
    }
    _cache[key] = _SearchCacheEntry(DateTime.now(), items);
  }

  /// 记住一轮的最终合并结果（关键词级缓存）。
  void _rememberQuery(String key, SearchProgress progress) {
    if (_queryCache.length >= _queryCacheMax && !_queryCache.containsKey(key)) {
      String? oldestKey;
      DateTime? oldestAt;
      for (final entry in _queryCache.entries) {
        if (oldestAt == null || entry.value.at.isBefore(oldestAt)) {
          oldestAt = entry.value.at;
          oldestKey = entry.key;
        }
      }
      if (oldestKey != null) _queryCache.remove(oldestKey);
    }
    _queryCache[key] = _QueryCacheEntry(DateTime.now(), progress);
  }

  VodItem _copyItem(VodItem item, {String? pic, int? sameFromOtherSources}) =>
      VodItem(
        id: item.id,
        name: item.name,
        pic: pic ?? item.pic,
        remarks: item.remarks,
        year: item.year,
        area: item.area,
        type: item.type,
        sourceKey: item.sourceKey,
        tag: item.tag,
        sourceName: item.sourceName,
        sameFromOtherSources: sameFromOtherSources ?? item.sameFromOtherSources,
      );

  String _dedupeKey(VodItem item) =>
      searchDedupeKey(item.name, year: item.year);
}

class _SearchCacheEntry {
  const _SearchCacheEntry(this.at, this.items);

  final DateTime at;
  final List<VodItem> items;
}

class _QueryCacheEntry {
  const _QueryCacheEntry(this.at, this.progress);

  final DateTime at;
  final SearchProgress progress;
}
