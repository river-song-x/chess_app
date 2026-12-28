// 设置页（一期用户偏好 + 二期对战规则 + 存档备份）：
// ListenableBuilder 跟随 AppSettings 变更自动重建；
// 所有开关/选项改完即持久化——音效/评估条即时生效，
// 规则项（思考时间/开局库/重复禁走）从 AI 下一手生效（每手现构造搜索请求）。
// 默认选项 = 引擎现行行为，保证不点设置时与历史版本完全一致。

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/backup_service.dart';
import '../services/settings_service.dart';

class SettingsPage extends StatelessWidget {
  const SettingsPage({super.key});

  /// 项目仓库地址（与 README 保持一致）
  static const _repoUrl = 'https://github.com/river-song-x/chess_app';

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('设置'), centerTitle: true),
      backgroundColor: const Color(0xFFF5E6C8),
      body: ListenableBuilder(
        listenable: AppSettings.instance,
        builder: (context, _) => ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Card(
              color: Colors.brown.shade50,
              child: Column(
                children: [
                  // 音效总开关：SoundService 每次播放前读取（即时生效）
                  SwitchListTile(
                    secondary: const Icon(Icons.volume_up, size: 28),
                    title: const Text('音效'),
                    subtitle: const Text('走子 / 吃子 / 将军 / 绝杀提示音'),
                    value: AppSettings.instance.soundOn,
                    onChanged: AppSettings.instance.setSoundOn,
                  ),
                  const Divider(height: 1),
                  // 评估条默认展开：对局页进入时的初始显隐状态
                  SwitchListTile(
                    secondary: const Icon(Icons.timeline, size: 28),
                    title: const Text('评估条默认展开'),
                    subtitle: const Text('进入对局页自动展开局面评分条（仍可随时手动收起）'),
                    value: AppSettings.instance.evalBarDefaultOpen,
                    onChanged: AppSettings.instance.setEvalBarDefaultOpen,
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),
            Card(
              color: Colors.brown.shade50,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // 开局库总闸：关掉后 AI 前几手直接进搜索（简单档本就不开库）
                  SwitchListTile(
                    secondary: const Icon(Icons.menu_book, size: 28),
                    title: const Text('开局库'),
                    subtitle: const Text('AI 开局前几手采用棋谱着法（简单档不启用）'),
                    value: AppSettings.instance.bookEnabled,
                    onChanged: AppSettings.instance.setBookEnabled,
                  ),
                  const Divider(height: 1),
                  // 思考时间倍率：服务层乘算在各难度预算上并封顶 20 秒
                  _OptionRow(
                    icon: Icons.timer,
                    title: 'AI 思考时间',
                    subtitle: '各难度默认预算的整体倍率（上限 20 秒）',
                    options: const [
                      (0.5, '快捷 0.5×'),
                      (1.0, '标准 1×'),
                      (2.0, '长考 2×'),
                    ],
                    selected: AppSettings.instance.aiTimeMultiplier,
                    onSelect: AppSettings.instance.setAiTimeMultiplier,
                  ),
                  const Divider(height: 1),
                  // 重复禁走规则：内部阈值 = 历史计数上限，「第 N 次禁止」= 阈值 N-1
                  //（字段名/存储键沿用 perpetualCheckLimit——原“长将禁止”泛化而来，只改文案）
                  _OptionRow(
                    icon: Icons.repeat,
                    title: '重复禁走规则',
                    subtitle: '同一局面（含行方与将军状态）重复出现的禁止时机，'
                        '长将与非将互摆同样禁；耗尽可走时裁断：带将判负、无将判和（红黑一致）；'
                        '翻棋局同口径：促成重复的那一步直接禁走（被捉方的躲捉着豁免，变着压力只落长捉犯方），'
                        '可走之着耗尽（掏空）时本地只能点「求和」、引擎无子可动即不变作和（翻棋无将负概念）',
                    options: const [
                      (3, '第 4 次禁止'),
                      (2, '第 3 次禁止'),
                      (0, '关闭'),
                    ],
                    selected: AppSettings.instance.perpetualCheckLimit,
                    onSelect: AppSettings.instance.setPerpetualCheckLimit,
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),
            // 棋钟（仅人人对战生效）：对战时长与单步时长两套独立限时，各自开关
            Card(
              color: Colors.brown.shade50,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SwitchListTile(
                    secondary: const Icon(Icons.hourglass_bottom, size: 28),
                    title: const Text('对战时长（人人局）'),
                    subtitle: const Text('双方各有单边总时长，用完判负；仅人人对战生效'),
                    value: AppSettings.instance.matchClockEnabled,
                    onChanged: AppSettings.instance.setMatchClockEnabled,
                  ),
                  if (AppSettings.instance.matchClockEnabled)
                    _OptionRow(
                      icon: Icons.schedule,
                      title: '单边总时长',
                      subtitle: '每方整局的思考时间池（开局起算、轮到自己时倒数）',
                      options: const [
                        (5, '5 分钟'),
                        (10, '10 分钟'),
                        (20, '20 分钟'),
                        (30, '30 分钟'),
                      ],
                      selected: AppSettings.instance.matchMinutes,
                      onSelect: AppSettings.instance.setMatchMinutes,
                    ),
                  const Divider(height: 1),
                  SwitchListTile(
                    secondary: const Icon(Icons.speed, size: 28),
                    title: const Text('单步时长（人人局）'),
                    subtitle: const Text('每步须在时限内走完，超时判负；仅人人对战生效'),
                    value: AppSettings.instance.stepClockEnabled,
                    onChanged: AppSettings.instance.setStepClockEnabled,
                  ),
                  if (AppSettings.instance.stepClockEnabled)
                    _OptionRow(
                      icon: Icons.timer_outlined,
                      title: '单步时限',
                      subtitle: '每步最长的行棋时间，每走一步重置',
                      options: const [
                        (15, '15 秒'),
                        (30, '30 秒'),
                        (60, '60 秒'),
                        (90, '90 秒'),
                      ],
                      selected: AppSettings.instance.stepSeconds,
                      onSelect: AppSettings.instance.setStepSeconds,
                    ),
                ],
              ),
            ),
            const SizedBox(height: 16),
            // 存档备份（剪贴板往返）：覆盖安装本就保数据，此卡片专为
            // 卸载重装/换设备场景兼容——先导出存好，装完导入即恢复
            Card(
              color: Colors.brown.shade50,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(
                          Icons.settings_backup_restore,
                          size: 28,
                          color: Colors.brown.shade700,
                        ),
                        const SizedBox(width: 16),
                        const Text('存档备份', style: TextStyle(fontSize: 16)),
                      ],
                    ),
                    const SizedBox(height: 2),
                    const Text(
                      '打包残局通关进度、历史对局与设置为一段文本。' +
                          '同签名覆盖安装不会丢数据；卸载重装/换设备前请先导出，' +
                          '存进备忘录后在新环境导入即恢复',
                      style: TextStyle(fontSize: 12, color: Colors.black54),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        OutlinedButton.icon(
                          icon: const Icon(Icons.save_alt, size: 18),
                          label: const Text('导出到剪贴板'),
                          onPressed: () => _exportBackup(context),
                        ),
                        const SizedBox(width: 12),
                        OutlinedButton.icon(
                          icon: const Icon(Icons.content_paste, size: 18),
                          label: const Text('从剪贴板导入'),
                          onPressed: () => _importBackup(context),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 16),
            // 关于：作者与项目仓库地址——点击调起系统浏览器打开，
            // 打开失败（无可用浏览器等）自动兜底复制；另留复制按钮
            Card(
              color: Colors.brown.shade50,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(
                          Icons.info_outline,
                          size: 28,
                          color: Colors.brown.shade700,
                        ),
                        const SizedBox(width: 16),
                        const Text('关于我的', style: TextStyle(fontSize: 16)),
                      ],
                    ),
                    const SizedBox(height: 8),
                    const Row(
                      children: [
                        Text('作者：', style: TextStyle(fontSize: 14)),
                        Text(
                          'river-song',
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    const _AppVersionText(),
                    const SizedBox(height: 4),
                    // 整行可点：蓝色下划线 + 外链图标提示可点击打开
                    InkWell(
                      onTap: () => _openRepo(context),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 2),
                        child: Row(
                          children: [
                            const Text(
                              '项目地址：',
                              style: TextStyle(fontSize: 14),
                            ),
                            Flexible(
                              child: Text(
                                _repoUrl,
                                style: TextStyle(
                                  fontSize: 14,
                                  color: Colors.blue.shade700,
                                  decoration: TextDecoration.underline,
                                ),
                              ),
                            ),
                            const SizedBox(width: 4),
                            Icon(
                              Icons.open_in_new,
                              size: 16,
                              color: Colors.blue.shade700,
                            ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(height: 4),
                    const Text(
                      'AGPL-3.0 开源 · 欢迎 Issue / PR',
                      style: TextStyle(fontSize: 12, color: Colors.black54),
                    ),
                    const SizedBox(height: 8),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: OutlinedButton.icon(
                        icon: const Icon(Icons.copy, size: 18),
                        label: const Text('复制项目地址'),
                        onPressed: () => _copyRepoUrl(context),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 12),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: Text(
                '音效与评估条即时生效；对战规则从 AI 下一手生效',
                style: TextStyle(fontSize: 12, color: Colors.brown.shade600),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 点击项目地址：调起系统浏览器打开仓库；失败则兜底复制到剪贴板并提示
  Future<void> _openRepo(BuildContext context) async {
    var opened = false;
    try {
      opened = await launchUrl(
        Uri.parse(_repoUrl),
        mode: LaunchMode.externalApplication,
      );
    } catch (_) {
      opened = false;
    }
    if (!opened) {
      await Clipboard.setData(const ClipboardData(text: _repoUrl));
    }
    if (!context.mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(content: Text(opened ? '正在打开项目主页…' : '无法打开浏览器，项目地址已复制')),
    );
  }

  /// 复制项目仓库地址到剪贴板
  Future<void> _copyRepoUrl(BuildContext context) async {
    await Clipboard.setData(const ClipboardData(text: _repoUrl));
    if (!context.mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(const SnackBar(content: Text('项目地址已复制到剪贴板')));
  }

  /// 导出全部存档数据到剪贴板（成功/失败均 SnackBar 反馈）
  Future<void> _exportBackup(BuildContext context) async {
    final text = await BackupService.exportAll();
    if (!context.mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    if (text == null) {
      messenger.showSnackBar(
        const SnackBar(content: Text('备份不可用（存储未就绪）')),
      );
      return;
    }
    await Clipboard.setData(ClipboardData(text: text));
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('已导出到剪贴板，请粘贴到备忘录保存')),
    );
  }

  /// 从剪贴板导入备份：非法文本零写盘，成功后各服务即时刷新无需重启
  Future<void> _importBackup(BuildContext context) async {
    final clip = await Clipboard.getData(Clipboard.kTextPlain);
    if (!context.mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    final n = clip?.text == null
        ? -1
        : await BackupService.importAll(clip!.text!);
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          n < 0
              ? '导入失败：剪贴板中不是本应用的备份文本'
              : '恢复完成（$n 项），进度/历史/设置已更新',
        ),
      ),
    );
  }
}

/// 应用版本号：用 package_info_plus 从平台自动读取（与 pubspec 版本同步，免手动维护常量）。
/// 独立 StatefulWidget，仅 initState 拉取一次；读取失败（如单测环境无插件、Web 构建信息
/// 缺失）时静默隐藏，不影响「关于我的」卡片其余内容。
class _AppVersionText extends StatefulWidget {
  const _AppVersionText();

  @override
  State<_AppVersionText> createState() => _AppVersionTextState();
}

class _AppVersionTextState extends State<_AppVersionText> {
  String? _version;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final info = await PackageInfo.fromPlatform();
      if (!mounted) return;
      setState(() => _version = info.version);
    } catch (_) {
      // 平台通道不可用：保持隐藏，不报错
    }
  }

  @override
  Widget build(BuildContext context) {
    final v = _version;
    if (v == null) return const SizedBox.shrink();
    return Row(
      children: [
        const Text('版本：', style: TextStyle(fontSize: 14)),
        Text(
          v,
          style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
        ),
      ],
    );
  }
}

/// 一组互斥选项（横向 Chips，跟随首页难度选择风格）；
/// 泛型 T 对应设置值类型（double 倍率 / int 重复禁走阈值）
class _OptionRow<T> extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;
  final List<(T, String)> options;
  final T selected;
  final void Function(T) onSelect;

  const _OptionRow({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.options,
    required this.selected,
    required this.onSelect,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 28, color: Colors.brown.shade700),
              const SizedBox(width: 16),
              Text(title, style: const TextStyle(fontSize: 16)),
            ],
          ),
          const SizedBox(height: 2),
          Text(
            subtitle,
            style: const TextStyle(fontSize: 12, color: Colors.black54),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            children: [
              for (final (value, label) in options)
                ChoiceChip(
                  label: Text(label),
                  selected: selected == value,
                  onSelected: (_) => onSelect(value),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
