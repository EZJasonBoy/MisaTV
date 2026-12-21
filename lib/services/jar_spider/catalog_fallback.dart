import '../../models/vod.dart';

/// 首页只给分类时，有些分类（如推荐、筛选）不返回第一页。
/// 最多尝试三个不同的分类，出现异常时停止，避免故障源反复超时。
Future<CmsResult?> firstAvailableCategory(
  List<SortClass> classes,
  Future<CmsResult> Function(String id) fetch,
) async {
  final seen = <String>{};
  for (final category in classes) {
    if (seen.length >= 3) break;
    final id = category.id;
    if (id.trim().isEmpty || !seen.add(id)) continue;
    try {
      final result = await fetch(id);
      if (result.items.isEmpty) continue;
      return CmsResult(
        classes: classes,
        items: result.items,
        page: result.page,
        pagecount: result.pagecount == 0 ? 1 : result.pagecount,
        total: result.total == 0 ? result.items.length : result.total,
        homeFallback: true,
      );
    } catch (_) {
      break;
    }
  }
  return null;
}
