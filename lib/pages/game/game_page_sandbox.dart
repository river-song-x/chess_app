// 对局页沙盘推演职责分片（game_page.dart 的 part 文件）
// 承载：沙盘进入/退出/杀棋提示与相关状态
// 仅常规对局，从当前实战局面分支推演：沙盘内双方手动轮走，
// 不判终局、不写记录、AI 不介入；退出时逐步 undo 回进入点——undoMove 本就
// 回退棋子/被吃子/翻面/局面与长将键历史（无吃子时钟由 history 派生），
// 实战态全自动复原。棋钟在沙盘期间照走且恒扣实战行棋方（防借沙盘偷时间），
// 任一时钟剩 10 秒自动退出沙盘回实战定夺
part of '../game_page.dart';

/// 沙盘推演 mixin：分支试走的进入/退出与状态维护
// 基类为库私有拆分基类，不对外暴露
// ignore: library_private_types_in_public_api
mixin GameSandboxMixin on _ChessGamePageBase {
  static const int kSandboxExitMs = 10 * 1000; // 沙盘自动退出线（毫秒）

  @override
  bool _sandbox = false; // 是否处于沙盘推演态
  @override
  int _sandboxBasePly = 0; // 进入沙盘时的实战半步数（退出回退到此）
  @override
  ChessColor _sandboxRealTurn = ChessColor.red; // 进入沙盘时的实战行棋方（棋钟扣时对象）

  /// 沙盘是否可用：残局已有研究模式、暗棋沙盘会泄露暗子、
  /// 自摆演练局本就可双方手走且无实战态需回退，均不提供
  @override
  bool get _sandboxAllowed =>
      !_isEndgame && !_isCustom && !_board.isDarkMode;

  /// 进入沙盘：记录实战基点与行棋方，作废在途 AI 搜索；棋钟不停（继续扣
  /// 实战行棋方），临 10 秒线内不开沙盘——开了下个 tick 就会被自动退出
  void _enterSandbox() {
    if (_sandbox || _isGameOver || !_sandboxAllowed) return;
    if (_isAiThinking || _isHintThinking) return; // 在途搜索中不进，状态不稳定
    if (_clockOn) {
      final rem = _currentTurn == ChessColor.red
          ? _matchRemMsRed
          : _matchRemMsBlack;
      if ((_matchOn && rem <= kSandboxExitMs) ||
          (_stepOn && _stepRemMs <= kSandboxExitMs)) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('棋钟仅剩 10 秒内，来不及开沙盘了'),
            duration: Duration(seconds: 2),
          ),
        );
        return;
      }
    }
    _aiGeneration++; // 作废在途 AI 搜索，退沙盘后轮到 AI 时补触发
    setState(() {
      _sandbox = true;
      _sandboxBasePly = _board.history.length;
      _sandboxRealTurn = _currentTurn;
      _selectedPoint = null;
      _hintMove = null;
    });
    // 扣时方切为实战行棋方：发布读数即时刷新时钟栏高亮，不等下个 tick
    _publishClockDisplay();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          _clockOn
              ? '沙盘推演：双方手走不记实战结果，棋钟照走扣${_sandboxRealTurn == ChessColor.red ? '红方'
                          : '黑方'}，剩 10 秒自动退出'
              : '沙盘推演：双方手走，退出时自动恢复实战局面',
        ),
        duration: const Duration(seconds: 3),
      ),
    );
  }

  /// 退出沙盘：逐条 undo 回退推演着法至进入点（实战态含长将键历史自动复原），
  /// 行方交还实战方；单步钟不重置——沙盘期间一直在扣实战行棋方的时间；
  /// [byTimeout] 为棋钟触线自动退出，额外提示回归实战
  @override
  void _exitSandbox({bool byTimeout = false}) {
    if (!_sandbox) return;
    _aiGeneration++;
    setState(() {
      while (_board.history.length > _sandboxBasePly) {
        _board.undoMove();
      }
      _sandbox = false;
      _selectedPoint = null;
      _hintMove = null;
      _currentTurn = _sandboxRealTurn;
    });
    // 扣时方交还实战行棋方，时钟栏高亮同步刷新
    _publishClockDisplay();
    if (byTimeout) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('棋钟仅剩 10 秒：已自动退出沙盘，回实战定夺！'),
          duration: Duration(seconds: 3),
        ),
      );
    }
    // 退出后实战恰轮到 AI（进入时被打断或未走）则补触发一手
    if (!_isGameOver && _enginePlaysForOpponent && _currentTurn == _aiColor) {
      Future.delayed(const Duration(milliseconds: 300), () => _makeAIMove());
    }
  }

  /// 沙盘内走子后仅提示将死/困毙（不判终局不写记录），由推演者自行悔棋
  /// 或继续摆弄，退沙盘回实战
  void _sandboxNotifyMate() {
    if (!_board.isCheckmated(_currentTurn)) return;
    final loserName = _currentTurn == ChessColor.red ? '红方' : '黑方';
    final mate = _board.isKingInCheck(_currentTurn);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('沙盘：$loserName${mate ? '被将死' : '被困毙'}（仅推演，不计实战）'),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  // —— 测试专用接缝（生产代码不调用）——

  /// 进入沙盘，走真实 [_enterSandbox]（含基点/行棋方捕获与钟内 10 秒门禁）
  @visibleForTesting
  void debugEnterSandbox() => _enterSandbox();

  /// 退出沙盘，走真实 [_exitSandbox]（逐步 undo 回退推演着法至进入点）
  @visibleForTesting
  void debugExitSandbox({bool byTimeout = false}) =>
      _exitSandbox(byTimeout: byTimeout);

  /// 当前是否处于沙盘推演态
  @visibleForTesting
  bool get debugInSandbox => _sandbox;
}
