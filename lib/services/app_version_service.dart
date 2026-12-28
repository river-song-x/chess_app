// 应用版本信息服务
// 复用已在依赖内的 package_info_plus（设置页同源），启动后惰性读取一次并缓存。
// 用途：局域网握手时双方交换包版本，版本不匹配提示中展示具体版本号。
import 'package:package_info_plus/package_info_plus.dart';

class AppVersion {
  AppVersion._();

  static String version = '';
  static int build = 0;
  static bool _loaded = false;

  /// 惰性加载（幂等）：平台通道不可用时静默保持空值，下次调用可重试
  static Future<void> load() async {
    if (_loaded) return;
    try {
      final info = await PackageInfo.fromPlatform();
      version = info.version;
      build = int.tryParse(info.buildNumber) ?? 0;
      _loaded = true;
    } catch (_) {
      // 读取失败不置已加载态；握手字段留空，展示为"未知"
    }
  }

  /// 展示标签：如 "1.1.16+53"；未取到时返回 "未知"
  static String get label => version.isEmpty ? '未知' : '$version+$build';
}
