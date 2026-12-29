// 对局页棋钟职责分片（game_page.dart 的 part 文件）
// 承载：棋钟初始化/起停/扣时、超时判负、顶部棋钟栏 UI
// 仅人人对战、非残局、非自摆局生效；开关与时长在开局瞬间从设置定格，
// 局中不随设置页变动。两套独立限时：对战时长（单边总时长池）与
// 单步时长（每步截止），任一先耗尽即该方超时判负。
part of '../game_page.dart';

/// 棋钟栏展示读数快照：双方剩余总时长、行棋方单步剩余与当前扣时方
/// （payer；停钟/终局为 null，两侧均不高亮）。不可变值对象，经
/// ValueNotifier 发布，棋钟栏据此局部重建，避免周期 tick 整页 setState
class ClockDisplay {
  final int redMs; // 红方剩余总时长（毫秒）
  final int blackMs; // 黑方剩余总时长（毫秒）
  final int stepMs; // 行棋方单步剩余（毫秒）
  final ChessColor? payer; // 当前扣时方（null = 停钟/终局）

  const ClockDisplay({
    required this.redMs,
    required this.blackMs,
    required this.stepMs,
    required this.payer,
  });
}

/// 棋钟 mixin：计时扣时、超时裁断与棋钟栏渲染
// 基类为库私有拆分基类，不对外暴露
// ignore: library_private_types_in_public_api
mixin GameClockMixin on _ChessGamePageBase {
  @override
  bool _matchOn = false; // 本局是否启用对战时长
  @override
  bool _stepOn = false; // 本局是否启用单步时限
  @override
  int _matchRemMsRed = 0; // 红方剩余总时长（毫秒）
  @override
  int _matchRemMsBlack = 0; // 黑方剩余总时长（毫秒）
  int _stepLimitMs = 0; // 单步时限（毫秒）
  @override
  int _stepRemMs = 0; // 当前行棋方单步剩余（毫秒）
  int _lastTickMs = 0; // 上次 tick 的毫秒时间戳（按真实墙钟跨后台扣时的基准）
  Timer? _clockTimer; // 周期 tick（500ms 扣时并发布读数）

  /// 棋钟读数：周期扣时与行方交接/起停钟/沙盘切换/stateSync 均在此发布，
  /// 棋钟栏经 ValueListenableBuilder 局部重建，不再驱动整页 setState
  @override
  final ValueNotifier<ClockDisplay> _clockDisplay = ValueNotifier(
    const ClockDisplay(redMs: 0, blackMs: 0, stepMs: 0, payer: null),
  );

  /// 本局棋钟是否激活（任一限时开关开启）
  @override
  bool get _clockOn => _matchOn || _stepOn;

  /// 以当前权威字段组装读数；[payer] 缺省取当前扣时方（沙盘恒扣实战
  /// 行棋方，防借沙盘偷时间），停钟/终局显式传 null 抹除高亮
  ClockDisplay _clockSnapshot({ChessColor? payer}) => ClockDisplay(
    redMs: _matchRemMsRed,
    blackMs: _matchRemMsBlack,
    stepMs: _stepRemMs,
    payer: _clockOn
        ? payer ?? (_sandbox ? _sandboxRealTurn : _currentTurn)
        : null,
  );

  /// 发布最新读数（仅棋钟激活时有意义；时钟栏未渲染时发布也无副作用）
  @override
  void _publishClockDisplay() {
    if (!_clockOn) return;
    _clockDisplay.value = _clockSnapshot();
  }

  @override
  void dispose() {
    // 先走 super 链（主类 dispose 内 _stopClock 还会向 notifier 写末态），
    // 再释放 notifier，避免 dispose 后写值抛错
    super.dispose();
    _clockDisplay.dispose();
  }

  /// 依设置定格本局棋钟开关并从满时长起算；[redSec]/[blackSec] 为存档续局
  /// 恢复的双方剩余秒数（null = 新开一局取满时长）。
  /// 开关只在开局瞬间读取一次：局中改设置不影响本局，仅下一局生效
  void _initClock({int? redSec, int? blackSec}) {
    // 棋钟只服务真实人人对战：残局、自摆演练局、人机局全程不计
    final clockEligible = widget.isPvP && !_isEndgame && !_isCustom;
    // 联机：棋钟开关与时长以 Host 下发为准（保证两端要么都有钟、要么都无，
    // 超时判负也对称），不取本机 AppSettings；非联机仍取本机设置
    final matchOn =
        clockEligible &&
        (widget.isOnline
            ? widget.onlineMatchOn
            : AppSettings.instance.matchClockEnabled);
    final stepOn =
        clockEligible &&
        (widget.isOnline
            ? widget.onlineStepOn
            : AppSettings.instance.stepClockEnabled);
    final fullMs =
        (widget.isOnline
                ? widget.onlineMatchMinutes
                : AppSettings.instance.matchMinutes) *
        60 *
        1000;
    _matchOn = matchOn;
    _stepOn = stepOn;
    if (!_clockOn) {
      _stopClock();
      return;
    }
    _stepLimitMs =
        (widget.isOnline
                ? widget.onlineStepSeconds
                : AppSettings.instance.stepSeconds) *
        1000;
    _matchRemMsRed = redSec != null ? redSec * 1000 : fullMs;
    _matchRemMsBlack = blackSec != null ? blackSec * 1000 : fullMs;
    _stepRemMs = _stepLimitMs;
    _lastTickMs = DateTime.now().millisecondsSinceEpoch;
    _publishClockDisplay(); // 开局/续局/重开即显满时长，不等首个 tick
    _startTicker();
  }

  @override
  void _startTicker() {
    _clockTimer?.cancel();
    _clockTimer = Timer.periodic(
      const Duration(milliseconds: 500),
      (_) => _tickClock(),
    );
  }

  /// 停钟并清空计时器（终局/重开/销毁/存档关闭时调用，幂等）；
  /// 发布 payer=null 的末态读数抹除行方高亮（终局态时钟栏仍可见）
  @override
  void _stopClock() {
    _clockTimer?.cancel();
    _clockTimer = null;
    if (_clockOn) {
      _clockDisplay.value = _clockSnapshot(payer: null);
    }
  }

  /// 行方切换（落子/悔棋）时重置单步钟并锚定墙钟；对战时长池不受影响。
  /// 在已有 setState 闭包内调用，不再嵌套 setState；新行方读数在此发布，
  /// 棋钟栏高亮与单步倒计时随交接即时刷新
  @override
  void _reanchorClock() {
    if (!_clockOn) return;
    _stepRemMs = _stepLimitMs;
    _lastTickMs = DateTime.now().millisecondsSinceEpoch;
    _publishClockDisplay();
  }

  /// 周期 tick：按真实墙钟增量扣时（delta 为距上次 tick 的实际毫秒，跨后台
  /// 挂起会在恢复后首个 tick 一次性扣除，符合棋钟墙钟口径）；命中即超时判负
  void _tickClock() {
    if (!mounted || _isGameOver) {
      _stopClock();
      return;
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    final delta = now - _lastTickMs;
    _lastTickMs = now;
    if (delta <= 0) return;
    ChessColor? loser;
    // 沙盘扣时对象：恒扣实战行棋方（沙盘推演视同该玩家思考，另一方钟暂停），
    // 非沙盘按当前行方
    final payer = _sandbox ? _sandboxRealTurn : _currentTurn;
    if (_matchOn) {
      if (payer == ChessColor.red) {
        _matchRemMsRed -= delta;
        if (_matchRemMsRed <= 0) {
          _matchRemMsRed = 0;
          loser = ChessColor.red;
        }
      } else {
        _matchRemMsBlack -= delta;
        if (_matchRemMsBlack <= 0) {
          _matchRemMsBlack = 0;
          loser = ChessColor.black;
        }
      }
    }
    if (loser == null && _stepOn) {
      _stepRemMs -= delta;
      if (_stepRemMs <= 0) {
        _stepRemMs = 0;
        loser = payer; // 轮到谁没走完谁负
      }
    }
    // 只发布读数局部刷新棋钟栏，不再整页 setState（每 500ms 全量重建
    // 会连带评估条重算等开销，低端机上每秒两次）；超时/退沙盘等
    // 后续分支自带状态变更与重建，不依赖此处刷新
    _publishClockDisplay();
    // 沙盘 10 秒自动退出线：扣时方的总时长或单步钟触线即先退回实战定夺
    // （0 秒判负照旧）；大后台 delta 一步跨过两线时也先退沙盘再判负，
    // 保证历史记录不会混入沙盘着法
    if (_sandbox &&
        (loser != null ||
            (_matchOn &&
                (payer == ChessColor.red ? _matchRemMsRed : _matchRemMsBlack) <=
                    GameSandboxMixin.kSandboxExitMs) ||
            (_stepOn && _stepRemMs <= GameSandboxMixin.kSandboxExitMs))) {
      _exitSandbox(byTimeout: true);
    }
    if (loser != null) {
      final loserName = loser == ChessColor.red ? '红方' : '黑方';
      final winner = loser == ChessColor.red
          ? ChessColor.black
          : ChessColor.red;
      _showWinnerDialog(winner, reason: '超时判负！$loserName用时耗尽');
    }
  }

  /// 棋钟剩余毫秒 → mm:ss（向上取整，避免残秒显示为 0:00 造成已超时错觉）
  String _fmtClock(int ms) {
    final totalSec = (ms <= 0 ? 0 : (ms / 1000).ceil());
    return '${totalSec ~/ 60}:${(totalSec % 60).toString().padLeft(2, '0')}';
  }

  /// 顶部棋钟栏（仅 _clockOn 时渲染）：左右分列红/黑双方，当前行方高亮；
  /// 开对战时长显本方剩余总时长，开单步时长额外在当前行方旁显单步倒计时。
  /// 读数监听 _clockDisplay 局部重建：周期 tick/行方交接只刷时钟栏，
  /// 不重建棋盘与底部控制栏
  Widget _buildClockBar() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      color: Colors.brown.shade50,
      child: ValueListenableBuilder<ClockDisplay>(
        valueListenable: _clockDisplay,
        builder: (context, disp, _) => Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            _buildClockChip(ChessColor.red, disp),
            _buildClockChip(ChessColor.black, disp),
          ],
        ),
      ),
    );
  }

  /// 单侧棋钟卡片：[color] 阵营；读数取自发布快照 [disp]，当前扣时方
  /// 描边高亮（沙盘中为实战行棋方，非沙盘的当前行方；停钟/终局
  /// payer=null 两侧均不高亮），临低时限变红警示；
  /// _matchOn/_stepOn 开关开局定格局中不变，直接读字段无需入快照
  Widget _buildClockChip(ChessColor color, ClockDisplay disp) {
    final isMover = disp.payer == color;
    final baseCol = color == ChessColor.red ? Colors.red : Colors.black87;
    final name = color == ChessColor.red ? '红方' : '黑方';
    final matchMs = color == ChessColor.red ? disp.redMs : disp.blackMs;

    final texts = <Widget>[
      Text(
        name,
        style: TextStyle(
          fontSize: 13,
          fontWeight: FontWeight.bold,
          color: baseCol,
        ),
      ),
      const SizedBox(width: 8),
    ];
    if (_matchOn) {
      final low = matchMs <= 30 * 1000;
      texts.add(
        Text(
          _fmtClock(matchMs),
          style: TextStyle(
            fontSize: 18,
            fontWeight: FontWeight.bold,
            color: low ? Colors.redAccent : baseCol,
          ),
        ),
      );
    }
    if (_stepOn && isMover) {
      final lowStep = disp.stepMs <= 10 * 1000;
      if (_matchOn) texts.add(const SizedBox(width: 8));
      texts.add(
        Text(
          _matchOn ? '步 ${_fmtClock(disp.stepMs)}' : _fmtClock(disp.stepMs),
          style: TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w600,
            color: lowStep ? Colors.redAccent : Colors.brown.shade700,
          ),
        ),
      );
    } else if (_stepOn && !_matchOn) {
      // 仅开单步时非行方无倒计时可显，占位保持两侧对齐
      texts.add(Text('—', style: TextStyle(fontSize: 18, color: baseCol)));
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      decoration: BoxDecoration(
        color: isMover ? Colors.white.withValues(alpha: 0.55) : null,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: isMover ? baseCol : Colors.transparent,
          width: 1.5,
        ),
      ),
      child: Row(mainAxisSize: MainAxisSize.min, children: texts),
    );
  }

  // —— 测试专用接缝（生产代码不调用）——

  /// 定格本局棋钟开关与剩余时长，并把上次 tick 的墙钟锚点回拨 [tickBackMs]，
  /// 使随后一次 [debugTickClock] 的扣时增量确定为此值；不启周期 ticker，
  /// 超时/退沙盘判定全部走真实 [_tickClock]，与线上周期扣时同源
  @visibleForTesting
  void debugSetClock({
    bool matchOn = false,
    bool stepOn = false,
    int redMs = 0,
    int blackMs = 0,
    int stepMs = 0,
    int tickBackMs = 0,
  }) {
    _matchOn = matchOn;
    _stepOn = stepOn;
    _stepLimitMs = stepMs;
    _matchRemMsRed = redMs;
    _matchRemMsBlack = blackMs;
    _stepRemMs = stepMs;
    _lastTickMs = DateTime.now().millisecondsSinceEpoch - tickBackMs;
  }

  /// 手动触发一次周期扣时判定（等价一个 ticker 周期），复用真实超时/退沙盘逻辑
  @visibleForTesting
  void debugTickClock() => _tickClock();

  /// 当前棋钟读数快照（供断言剩余时长与扣时方高亮）
  @visibleForTesting
  ClockDisplay get debugClockDisplay => _clockDisplay.value;
}
