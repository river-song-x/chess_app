// 象棋对战主页面
// 承载对局编排：棋盘渲染装配、触摸命中、走子/悔棋、AI 触发与结果校验、胜负判定
// 职责分片（part 文件，见 lib/pages/game/）：棋钟、沙盘、残局、联机、AI 调度
// 各分片 mixin 均 on _ChessGamePageBase，跨分片访问的成员在基类中抽象声明

import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../core/chess_ai.dart';
import '../core/chess_board.dart';
import '../core/chess_model.dart';
import '../core/endgame_codec.dart';
import '../core/endgame_puzzle.dart';
import '../core/mate_pattern.dart';
import '../services/ai_engine_service.dart';
import '../services/endgame_service.dart';
import '../services/game_record_service.dart';
import '../services/lan_server_service.dart';
import '../services/settings_service.dart';
import '../services/sound_service.dart';
import '../widgets/ai_log_sheet.dart';
import '../widgets/analysis_dialog.dart';
import '../widgets/board_metrics.dart';
import '../widgets/chess_board_widget.dart';
import '../widgets/eval_bar.dart';
import 'lobby_page.dart';
import 'replay_page.dart';

part 'game/game_page_ai.dart';
part 'game/game_page_clock.dart';
part 'game/game_page_endgame.dart';
part 'game/game_page_online.dart';
part 'game/game_page_sandbox.dart';

/// 象棋对战主页面（StatefulWidget）
/// 承载棋盘渲染、用户交互、AI 走棋、游戏状态判定等核心 UI 逻辑
/// 通过 [isPvP] 区分人人/人机，通过 [gameMode] 区分普通/暗棋
/// 传入 [resumeRecord]（存档位记录）时从历史存档续战：
/// 盘面由"初始快照 + 走子序列"重建，行方按手数奇偶还原
/// 传入 [endgame]（残局题）时进入残局挑战模式：玩家恒为题面先行方（红先/黑先
/// 随题面），落子命中正解变着树任意分支时对手自动走主变应着（干脆可复现）；
/// 一旦走偏离正解的合法着，则交由 AI 执对手接管反击，真实下到一方将死/困毙
/// 才结算——可翻盘通关，也可能被反杀判负
/// 对局中可随时开启「研究模式」：棋谱与 AI 全部摘除、红黑改由玩家双手自走，
/// 终局仅提示不记通关（详见 _toggleResearch）
/// 传入 [startFen]（自摆局面）时以该 FEN 为起点开局，走常规对战编排：
/// [isPvP] 决定双方手走还是 [humanColor] 对侧交给 AI；
/// **不写历史对局、不启棋钟、不出存档与沙盘**（纯演练定位：起点非标准开局，
/// 入历史会干扰正常对局列表；沙盘对已是自由手走的自摆局属冗余能力）
class ChessGamePage extends StatefulWidget {
  final bool isPvP; // 是否为人人对战模式（false 为人机对战）
  final AIDifficulty difficulty; // 人机对战的 AI 难度
  final GameMode gameMode; // 游戏模式：普通 / 暗棋
  final ChessColor humanColor; // 人机对战玩家执子颜色（红=先手，黑=后手）
  final GameRecord? resumeRecord; // 存档续局记录（null = 新开一局）
  final EndgamePuzzle? endgame; // 残局题（非 null = 残局挑战模式，忽略其余对战参数）
  final String endgameCollectionId; // 残局题所属分类 id（通关进度落库与"下一题"的命名空间）
  final String? startFen; // 自摆局面起点 FEN（非 null = 演练模式，行方取 FEN 末段）
  final bool isOnline; // 是否为局域网联机对战模式
  final List<int>? onlineLayout; // 联机暗棋：Host 生成、gameStart 下发的编码布局快照，
  // 两端从同一盘起局；null = 常规初始化（标准棋/非联机）
  // 联机棋钟配置（Host 下发为权威，两端据此一致初始化；非联机取本机设置）：
  final bool onlineMatchOn; // 联机是否启用对战时长
  final bool onlineStepOn; // 联机是否启用单步时限
  final int onlineMatchMinutes; // 联机单边总时长（分钟）
  final int onlineStepSeconds; // 联机单步时限（秒）

  const ChessGamePage({
    super.key,
    required this.isPvP,
    this.difficulty = AIDifficulty.medium,
    this.gameMode = GameMode.normal,
    this.humanColor = ChessColor.red,
    this.resumeRecord,
    this.endgame,
    this.endgameCollectionId = '',
    this.startFen,
    this.isOnline = false,
    this.onlineLayout,
    this.onlineMatchOn = false,
    this.onlineStepOn = false,
    this.onlineMatchMinutes = 10,
    this.onlineStepSeconds = 30,
  });

  @override
  State<ChessGamePage> createState() => _ChessGamePageState();
}

/// 对局页共享基类：声明各职责分片（game/ 下 part 文件的 mixin）之间
/// 跨分片访问的状态与接口。具体实现在 _ChessGamePageState（核心对局态）
/// 或对应 mixin 中；分片内部私有成员不在此暴露
abstract class _ChessGamePageBase extends State<ChessGamePage> {
  // —— 核心对局态（_ChessGamePageState 实现）——
  // 字段在基类声明、分片 mixin 落地；分片对字段/抽象接口的再声明会触发
  // overridden_fields 提示，属本拆分模式的固有形态，整体豁免
  // ignore: overridden_fields
  // 注意 _board 不可声明为 late final：联机重连的 _applyStateSync 会以重建
  // 盘面二次整体替换（_initialPieceData 同理，见 _ChessGamePageState 说明），
  // final 二次写会抛 LateInitializationError 令重连校正崩溃
  late ChessBoard _board; // 棋盘数据与规则对象
  // ignore: overridden_fields
  late List<int> _initialPieceData; // 开局瞬间盘面快照（历史记录的回放起点）
  // ignore: overridden_fields
  Point<int>? _selectedPoint; // 当前选中的棋子坐标（null 表示未选中）
  // ignore: overridden_fields
  ChessColor _currentTurn = ChessColor.red; // 当前轮到哪方走棋（红方先行）
  // ignore: overridden_fields
  bool _isGameOver = false; // 游戏是否已结束
  // ignore: overridden_fields
  Move? _hintMove; // 支招高亮（推荐走法起/终点），棋盘一变即清零

  /// 玩家执子颜色与 AI 执子颜色：AI 恒为玩家对侧，红方始终先行
  ChessColor get _humanColor;
  ChessColor get _aiColor;

  /// 是否残局挑战 / 自摆演练模式
  bool get _isEndgame;
  bool get _isCustom;

  /// 残局：玩家执子色（恒为题面先行方）
  ChessColor get _egPlayerColor;

  /// 对手是否由引擎接管走子（人机局 / 残局偏离正解后）
  bool get _enginePlaysForOpponent;

  /// 终局裁断与走子后收尾（音效/将军提示），主类实现
  void _checkGameOver();
  void _afterMove();

  // —— 棋钟接口（GameClockMixin 实现）——
  bool get _clockOn;
  bool get _matchOn;
  bool get _stepOn;
  int get _matchRemMsRed;
  set _matchRemMsRed(int v);
  int get _matchRemMsBlack;
  set _matchRemMsBlack(int v);
  int get _stepRemMs;
  set _stepRemMs(int v);
  void _startTicker();
  void _stopClock();
  void _reanchorClock();

  /// 棋钟读数（ValueNotifier）：时钟栏局部刷新的数据源；
  /// 沙盘切换/stateSync 等影响读数的路径需调 _publishClockDisplay 发布
  // 引用经 mixin 落地实现解析，unused_element 属误报（同下方豁免口径）
  // ignore: unused_element
  ValueNotifier<ClockDisplay> get _clockDisplay;
  void _publishClockDisplay();

  // —— 沙盘接口（GameSandboxMixin 实现）——
  // 主文件对这些成员的引用经 mixin 落地实现解析，分析器对基类声明的
  // unused_element 判定属误报，以下同此定点豁免
  // ignore: unused_element
  bool get _sandbox;
  // ignore: unused_element
  set _sandbox(bool v);
  // ignore: unused_element
  int get _sandboxBasePly;
  ChessColor get _sandboxRealTurn;
  // ignore: unused_element
  bool get _sandboxAllowed;
  void _exitSandbox({bool byTimeout});

  // —— AI 调度接口（GameAiMixin 实现）——
  bool get _isAiThinking;
  int get _aiGeneration;
  set _aiGeneration(int v);
  bool get _isHintThinking;
  // ignore: unused_element
  int get _aiRepeatLimit;
  void _makeAIMove();

  // —— 残局挑战接口（GameEndgameMixin 实现）——
  List<EndgameNode> get _egOptions;
  // ignore: unused_element
  set _egOptions(List<EndgameNode> v);
  bool get _egAwaitReply;
  bool get _egOffBook;
  bool get _egResearch;
  // ignore: unused_element
  void _checkEndgameOver();
  // ignore: unused_element, unused_element_parameter
  Future<void> _showEndgameResult({required bool win, String? note});
  // ignore: unused_element
  void _undoEndgame();
  // ignore: unused_element
  void _resetEndgame();

  // —— 联机接口（GameOnlineMixin 实现）——
  // ignore: unused_element
  bool get _waitingOpponentMove;
  // ignore: unused_element
  bool get _undoRequested;
  // ignore: unused_element
  bool get _opponentUndoPending;
  // ignore: unused_element
  bool get _disconnected;

  // —— 结算弹窗（主类实现，各分片终局路径共用）——
  void _showWinnerDialog(ChessColor winner, {required String reason});
  void _showDrawDialog({required String reason});
}

/// 象棋对战页面的状态类：保留核心对局编排（初始化/走子/悔棋/终局裁断/
/// 结算弹窗/存档/build），棋钟、沙盘、残局、联机、AI 调度已分片至
/// game/ 下 part 文件的 mixin
class _ChessGamePageState extends _ChessGamePageBase
    with
        GameClockMixin,
        GameSandboxMixin,
        GameEndgameMixin,
        GameOnlineMixin,
        GameAiMixin {
  // 核心对局态字段（_board/_initialPieceData/_selectedPoint/_currentTurn/
  // _isGameOver/_hintMove）在基类 _ChessGamePageBase 中声明，本类直接使用。
  // 注意 _initialPieceData 不可声明为 late final：initState/续局/重开三处
  // 都会重新赋值，final 二次写会抛 LateInitializationError
  //（曾致“再来一局”点击无响应）
  bool _showEvalBar =
      AppSettings.instance.evalBarDefaultOpen; // 初始展开态跟随设置项（默认收起）

  /// 本局刚写入历史对局的记录（终局时缓存，供"复盘→在棋盘上复盘"
  /// 跳转回放页作为数据源；与历史页打开同一局完全同源）
  GameRecord? _lastRecord;

  // —— 联机模式状态已迁至 GameOnlineMixin，仅保留本机导航标志 ——
  bool _backToLobby = false; // 终局后回房间再战：dispose 时保留长连接

  // —— 棋钟字段已迁至 GameClockMixin，沙盘字段已迁至 GameSandboxMixin ——

  /// 玩家执子颜色与 AI 执子颜色：AI 恒为玩家对侧，红方始终先行
  /// 残局模式下玩家恒为题面先行方（_egPlayerColor），AI 接管时执其对侧
  @override
  ChessColor get _humanColor => _isEndgame ? _egPlayerColor : widget.humanColor;

  @override
  ChessColor get _aiColor =>
      _humanColor == ChessColor.red ? ChessColor.black : ChessColor.red;

  /// 是否 180° 翻转棋盘视角：常规玩法仅人机且玩家执黑时翻转；
  /// 残局按玩家实际执子色自适应（黑先题翻转，让自己的子始终在下方）；
  /// 联机模式玩家执黑时翻转
  bool get _flipped =>
      _isEndgame
      ? _egPlayerColor == ChessColor.black
      : widget.isOnline
      ? widget.humanColor == ChessColor.black
      : !widget.isPvP && widget.humanColor == ChessColor.black;

  // —— 残局挑战模式状态（仅 widget.endgame != null 时生效）——
  /// 是否处于残局模式
  @override
  bool get _isEndgame => widget.endgame != null;

  /// 是否处于自摆演练模式（起点由玩家摆好，不记不计时）
  @override
  bool get _isCustom => widget.startFen != null;

  // —— 正解变着树游历态与残局开关字段已迁至 GameEndgameMixin ——

  /// 玩家执子色：恒为题面先行方（FEN 行方字段决定红先/黑先）
  @override
  ChessColor get _egPlayerColor =>
      (widget.endgame?.redTurn ?? true) ? ChessColor.red : ChessColor.black;

  /// 对手是否由引擎接管走子：残局偏离正解后（研究模式开启则摘除），
  /// 或常规人机对战轮到 AI 时
  @override
  bool get _enginePlaysForOpponent =>
      _isEndgame ? (_egOffBook && !_egResearch) : !widget.isPvP;

  // —— AI 重复禁走阈值已迁至 GameAiMixin（_aiRepeatLimit）——

  @override
  void initState() {
    super.initState();
    SoundService.init();
    // 残局模式：按题面 FEN 摆盘、以变着树顶层作玩家首着选项，先行方即玩家，
    // 不走 AI、不写对局记录
    if (_isEndgame) {
      final p = widget.endgame!;
      _board = boardFromFen(p.fen);
      _initialPieceData = _board.encodePieceSnapshot();
      _egOptions = p.solution;
      _currentTurn = p.redTurn ? ChessColor.red : ChessColor.black;
      return;
    }
    // 自摆局面：按玩家摆好的 FEN 起盘，行方取 FEN 末段。plyOffset 取默认
    // 40 手（boardFromFen 入参），天然避开开局抖动/出子激励等手数门控逻辑；
    // 不启棋钟（_initClock 内部门控），故此处不进 _initClock
    if (_isCustom) {
      _board = boardFromFen(widget.startFen!);
      _initialPieceData = _board.encodePieceSnapshot();
      _currentTurn = redTurnOfFen(widget.startFen!)
          ? ChessColor.red
          : ChessColor.black;
      _maybeTriggerAiOpening();
      return;
    }
    final resume = widget.resumeRecord;
    if (resume != null && resume.inProgress) {
      _resumeFromRecord(resume);
      return;
    }
    if (widget.onlineLayout != null) {
      // 联机暗棋：双方从 Host 下发的同一布局快照起局（本地重随机会导致两边错盘）。
      // fromSnapshot 空历史/空键基线即开局态，与 initBoard 语义等价
      _board = ChessBoard.fromSnapshot(
        mode: widget.gameMode,
        pieceData: widget.onlineLayout!,
        recentMoveData: const [-1, -1, -1, -1, -1, -1, -1, -1],
        positionKeys: const [],
      );
    } else {
      _board = ChessBoard(mode: widget.gameMode);
    }
    // 固化开局盘面：暗棋布局随机，回放必须从真实起点重建（重开时在
    // _resetGame 里重新捕获）
    _initialPieceData = _board.encodePieceSnapshot();
    _initClock();
    _maybeTriggerAiOpening();
    // 联机模式：注册网络回调
    if (widget.isOnline) {
      _setupOnlineListeners();
    }
  }

  /// 存档续局：fromSnapshot 复原起点后逐步 makeMove 重建全程
  /// （吃子区/翻面态/长将键历史随 makeMove 同步重建，悔棋/终局/再存档
  /// 与正常对局无差别）；行方按剩余手数奇偶还原（红恒先手），
  /// 落在 AI 侧时（存档窗口极端情形）补触发一手
  void _resumeFromRecord(GameRecord record) {
    _board = ChessBoard.fromSnapshot(
      mode: record.mode,
      pieceData: record.initialPieceData,
      recentMoveData: const [-1, -1, -1, -1, -1, -1, -1, -1],
      positionKeys: const [],
    );
    for (final m in record.moves) {
      _board.makeMove(m[0], m[1], m[2], m[3]);
    }
    _initialPieceData = List<int>.from(record.initialPieceData);
    _currentTurn = _board.history.length.isEven
        ? ChessColor.red
        : ChessColor.black;
    // 续局恢复棋钟：存档带了双方剩余秒数则据此续走，否则按当前设置取满时长
    _initClock(redSec: record.redRemSec, blackSec: record.blackRemSec);
    if (!widget.isPvP && _currentTurn == _aiColor) {
      Future.delayed(const Duration(milliseconds: 300), () => _makeAIMove());
    }
  }

  /// 保存本局为存档：覆盖式全局仅留最新存档位，可在历史对局页"继续"；
  /// 存档不立即消费——中途退出后下次仍可从存档继续，续至终局时随
  /// append 自动删除旧存档（见 GameRecordService）
  void _saveSaveSlot() {
    // 沙盘中禁存：history 含推演着法，会污染存档（按钮同步置灰兑底）
    if (_isGameOver || _sandbox || _isAiThinking || _board.history.isEmpty) {
      return;
    }
    final now = DateTime.now();
    // 后台落盘不阻塞交互（内存表同步已更新，历史页经变更监听自刷），
    // 写盘经服务内串行队列保证顺序，显式 unawaited 标注
    unawaited(
      GameRecordService.saveSlot(
        GameRecord(
          id: now.microsecondsSinceEpoch.toString(),
          time: now,
          mode: _board.mode,
          isPvP: widget.isPvP,
          difficultyText: widget.isPvP ? '' : _getDifficultyText(),
          humanColor: _humanColor,
          winner: null,
          // 进行中存档的胜负位置空（读档判据）
          reason: '对局中',
          initialPieceData: _initialPieceData,
          moves: [
            for (final r in _board.history)
              [r.move.from.x, r.move.from.y, r.move.to.x, r.move.to.y],
          ],
          // 棋钟存档：写入当前双方剩余秒数（向上取整），未开时长存 null
          redRemSec: _matchOn ? (_matchRemMsRed / 1000).ceil() : null,
          blackRemSec: _matchOn ? (_matchRemMsBlack / 1000).ceil() : null,
        ),
      ),
    );
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('已保存本局，可在“历史对局”中继续'),
        duration: Duration(seconds: 2),
      ),
    );
  }

  /// 人机开局补触发已迁至 GameAiMixin（_maybeTriggerAiOpening）

  // =========================================================================
  // 棋钟（仅人人对战、非残局）：已迁至 game/game_page_clock.dart
  // =========================================================================

  // =========================================================================
  // 沙盘推演：已迁至 game/game_page_sandbox.dart
  // =========================================================================

  @override
  void dispose() {
    _stopClock();
    // 联机模式：清理网络回调并彻底关闭房间/连接，
    // 避免退出对局后单例残留旧 socket 影响下一局；
    // 回房间再战（_backToLobby）时保留连接，交由 lobby_page 接管
    if (widget.isOnline && !_backToLobby) {
      _teardownOnlineListeners();
      _serverSvc.stop();
      _clientSvc.disconnect();
    }
    // 不销毁 SoundService 静态播放器：页面异步销毁可能晚于新一局 initState，
    // 销毁后 _initialized 仍为 true 不会重建，导致新一局音效永久失效
    super.dispose();
  }

  /// 检查游戏是否结束并弹出胜负对话框
  /// 判定顺序：将/帅被吃 → 暗棋自曝判定 → 将帅照面 → 绝杀/困毙
  /// → 重复禁走裁断（掏空判负/判和）→ 60 回合（120 半步）无吃子判和
  @override
  void _checkGameOver() {
    // 残局走真实终局判定（不写对局记录、走专属结算弹窗）
    if (_isEndgame) {
      _checkEndgameOver();
      return;
    }
    // 1. 将/帅被吃直接判负
    final bool redKingAlive = _board.isKingAlive(ChessColor.red);
    final bool blackKingAlive = _board.isKingAlive(ChessColor.black);

    if (!redKingAlive || !blackKingAlive) {
      _showWinnerDialog(
        !blackKingAlive ? ChessColor.red : ChessColor.black,
        reason: "吃将胜利！",
      );
      return;
    }

    // 暗棋模式：走子翻面后可能自曝，走单独判定逻辑
    if (_board.isDarkMode) {
      _checkDarkGameOver();
      return;
    }

    // 2. 将帅照面违规（由当前走子方的对手造成，当前走子方胜）：
    //    对手被逼与帅照面即“对面笑/白脸将”杀，故冠以杀法名
    if (_board.areKingsFacingEachOther()) {
      final ChessColor ruleBreaker = _currentTurn == ChessColor.red
          ? ChessColor.black
          : ChessColor.red;
      final ChessColor winner = _currentTurn;
      _showWinnerDialog(
        winner,
        reason: "「对面笑」照面！${ruleBreaker == ChessColor.red ? '红方' : '黑方'}无路可走！",
      );
      return;
    }

    // 3. 当前方无合法走法 → 被绝杀/困毙，另一方获胜
    if (_board.isCheckmated(_currentTurn)) {
      final loser = _currentTurn;
      final ChessColor winner = loser == ChessColor.red
          ? ChessColor.black
          : ChessColor.red;
      _showWinnerDialog(winner, reason: _mateReason(loser));
      return;
    }

    // 4. 重复禁走裁断：未被将的行棋方全部着法被同形禁走清空（被禁走清空即判，
    // 无兜底放行）——被将方应将豁免、不会走到这里；清空者按禁集含将与否裁决：
    // 含将即循环带将变不出→行棋方（长将犯方）判负；全为非将着互摆→双方无犯不变作和。
    // 人机局 AI 行棋方用更严的 [_aiRepeatLimit]（与 _makeAIMove 同源），玩家行棋方用设置项
    final moverRepeatLimit =
        (_enginePlaysForOpponent && _currentTurn == _aiColor)
        ? _aiRepeatLimit
        : AppSettings.instance.perpetualCheckLimit;
    final verdict = ChessAI.repetitionVerdict(
      _board,
      _currentTurn,
      moverRepeatLimit,
    );
    if (verdict == RepetitionVerdict.moverLoss) {
      final loser = _currentTurn == ChessColor.red ? '红方' : '黑方';
      _showWinnerDialog(
        _currentTurn == ChessColor.red ? ChessColor.black : ChessColor.red,
        reason: '长将禁走不变，$loser判负！',
      );
      return;
    }
    if (verdict == RepetitionVerdict.draw) {
      _showDrawDialog(reason: '重复局面双方不变作和');
      return;
    }

    // 5. 60 回合无吃子保险丝（官方口径：双方各走一次计 1 回合，阈值
    // 见 kDrawNoCapturePlies=120 半步）：僵持死局强制判和
    if (_board.noCapturePlies >= ChessBoard.kDrawNoCapturePlies) {
      _showDrawDialog(reason: '连续 60 回合（120 手）无吃子，判和');
    }
  }

  /// 绝杀/困毙终局的胜利文案：调用杀型识别器把笼统"绝杀"换成具名杀法。
  /// [loser] 被杀方（无合法着法的一方）；识别为通用绝杀时保持原文案。
  String _mateReason(ChessColor loser) {
    final winner = loser == ChessColor.red ? ChessColor.black : ChessColor.red;
    final pattern = MatePatternRecognizer.recognize(
      _board,
      winner,
      loser,
      lastMove: _board.lastMove,
    );
    switch (pattern) {
      case MatePattern.kunBi:
        return '困毙！无路可走！';
      case MatePattern.generic:
        return '绝杀！无路可走！';
      default:
        return '「${pattern.label}」绝杀！';
    }
  }

  /// 暗棋模式游戏结束判定
  /// 暗棋走子会翻面，可能导致自曝：被将军、被绝杀、将帅照面均判走子方负
  void _checkDarkGameOver() {
    // mover 为刚走完棋的一方（自曝判定针对走子方）
    final mover = _currentTurn == ChessColor.red
        ? ChessColor.black
        : ChessColor.red;

    final bool moverInCheck = _board.isKingInCheck(mover);
    final bool moverCheckmated = _board.isCheckmated(mover);
    final bool kingsFacing = _board.areKingsFacingEachOther();

    if (moverInCheck || moverCheckmated || kingsFacing) {
      String reason;
      if (kingsFacing) {
        reason = "自曝照面！${mover == ChessColor.red ? '红方' : '黑方'}判负！";
      } else if (moverCheckmated) {
        reason = "自曝绝杀！${mover == ChessColor.red ? '红方' : '黑方'}判负！";
      } else {
        reason = "自曝被将！${mover == ChessColor.red ? '红方' : '黑方'}判负！";
      }
      final ChessColor winner = mover == ChessColor.red
          ? ChessColor.black
          : ChessColor.red;
      _showWinnerDialog(winner, reason: reason);
    }
  }

  /// 弹出游戏结束对话框，显示胜利方与胜利原因，提供"再来一局"按钮；
  /// 右上角×仅关闭弹窗回棋盘（终局态保留），便于没注意到被将杀时
  /// 查看盘面并通过悔棋复活本局（见 _undo 的终局复活分支）
  /// [winner] 获胜方颜色，[reason] 胜利原因说明
  @override
  void _showWinnerDialog(ChessColor winner, {required String reason}) {
    _stopClock(); // 终局停钟（超时路径已由 tick 触发，此处幂等）
    _isGameOver = true;
    _lastRecord = _saveGameRecord(winner, reason); // 终局写入历史并缓存供复盘跳转
    // 根据模式显示不同的胜利文案（人机模式按 AI 侧标注 AI/你）
    String winnerText;
    if (widget.isPvP) {
      winnerText = winner == ChessColor.red ? "红方胜利！" : "黑方胜利！";
    } else {
      final winnerName = winner == ChessColor.red ? "红方" : "黑方";
      winnerText = winner == _aiColor
          ? "$winnerName（AI）胜利！"
          : "$winnerName（你）胜利！";
    }

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        // 标题只留短固定文案；旧版把长原因塞进 Spacer+Flexible 对半
        // 挤压的标题行，窄屏折成 3 行甚至把按钮顶出屏幕
        title: Stack(
          alignment: Alignment.center,
          children: [
            const Text('游戏结束'),
            // 右上角×：仅关闭弹窗回棋盘（终局态保留，可悔棋复活）
            Align(
              alignment: Alignment.centerRight,
              child: IconButton(
                icon: const Icon(Icons.close, size: 22),
                tooltip: '关闭（回到棋盘，可悔棋复活）',
                onPressed: () => Navigator.of(context).pop(),
              ),
            ),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              winnerText,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 22,
                fontWeight: FontWeight.bold,
                color: winner == ChessColor.red
                    ? Colors.red.shade800
                    : Colors.black,
              ),
            ),
            const SizedBox(height: 6),
            // 胜利原因降为副标题小字，长文案自然换行不挤窗
            Text(
              reason,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 14, color: Colors.grey.shade700),
            ),
          ],
        ),
        actionsAlignment: MainAxisAlignment.center,
        actions: [
          if (!_board.isDarkMode)
            TextButton(
              onPressed: () {
                Navigator.of(context).pop();
                _reviewAnalysis(winnerText);
              },
              child: const Text('复盘分析'),
            ),
          ElevatedButton(
            onPressed: () {
              Navigator.of(context).pop();
              if (widget.isOnline) {
                _backToLobbyAndRematch();
              } else {
                _resetGame();
              }
            },
            child: Text(widget.isOnline ? '回房间再战' : '再来一局'),
          ),
        ],
      ),
    );
  }

  /// 联机终局后回房间：保留 WebSocket 长连接，用 LobbyPage 替换本页，
  /// 双方在房间内重新准备后开新局（dispose 依 _backToLobby 标志跳过拆连接）
  void _backToLobbyAndRematch() {
    _backToLobby = true;
    Navigator.of(context).pushReplacement(
      MaterialPageRoute(builder: (_) => const LobbyPage()),
    );
  }

  /// 弹出和棋结算对话框：无胜方，同样写历史记录（isDraw）并提供“再来一局”；
  /// 右上角×仅关窗回棋盘（终局态保留，可悔棋复活），与胜负结算窗同构
  @override
  void _showDrawDialog({required String reason}) {
    _stopClock(); // 终局停钟
    _isGameOver = true;
    _lastRecord = _saveGameRecord(null, reason, isDraw: true); // 和棋写历史并缓存供复盘

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        title: Stack(
          alignment: Alignment.center,
          children: [
            const Text('游戏结束'),
            Align(
              alignment: Alignment.centerRight,
              child: IconButton(
                icon: const Icon(Icons.close, size: 22),
                tooltip: '关闭（回到棋盘，可悔棋复活）',
                onPressed: () => Navigator.of(context).pop(),
              ),
            ),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '和棋！',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 22,
                fontWeight: FontWeight.bold,
                color: Colors.brown.shade800,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              reason,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 14, color: Colors.grey.shade700),
            ),
          ],
        ),
        actionsAlignment: MainAxisAlignment.center,
        actions: [
          if (!_board.isDarkMode)
            TextButton(
              onPressed: () {
                Navigator.of(context).pop();
                _reviewAnalysis('和棋');
              },
              child: const Text('复盘分析'),
            ),
          ElevatedButton(
            onPressed: () {
              Navigator.of(context).pop();
              if (widget.isOnline) {
                _backToLobbyAndRematch();
              } else {
                _resetGame();
              }
            },
            child: Text(widget.isOnline ? '回房间再战' : '再来一局'),
          ),
        ],
      ),
    );
  }

  /// 复盘分析：关闭结算窗后弹出引擎分析弹窗（仅非暗棋局提供——暗棋评估
  /// 会泄露暗子真实子力、且暗子走法非确定，分析无意义）。
  /// 走子序列与起点快照取自当前终局态的 _board.history / _initialPieceData，
  /// 与历史存档、回放完全同源
  void _reviewAnalysis(String resultTitle) {
    final record = _lastRecord;
    AnalysisDialog.show(
      context,
      mode: _board.mode,
      initialPieceData: _initialPieceData,
      moves: [
        for (final r in _board.history)
          [r.move.from.x, r.move.from.y, r.move.to.x, r.move.to.y],
      ],
      resultTitle: resultTitle,
      // 分析完成后“在棋盘上复盘”：带已算好的分析结果跳转回放页（无需重算）
      onOpenBoard: record == null
          ? null
          : (analysis) {
              if (!mounted) return;
              Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) =>
                      ReplayPage(record: record, analysis: analysis),
                ),
              );
            },
    );
  }

  // =========================================================================
  // 认输 / 求和
  // =========================================================================

  /// 人机求和接受阈值：AI 视角评估分 ≤ 此值即接受（分差不大说明赢不动，
  /// 宁可吃子占优也将不死则放和；被落后时更乐意接受，故只设上限不设下限）
  static const int kDrawAcceptEvalGap = 100;

  /// 认输：确认后走子方投子直接判负——人机局为玩家侧、人人局为当前行棋方，
  /// 复用胜负结算窗写历史记录；残局口径：认输=挑战失败，不写对局记录
  Future<void> _resign() async {
    if (_isGameOver) return;
    // 联机模式：直接发认输消息
    if (widget.isOnline) {
      _sendOnlineResign();
      final loser = widget.humanColor;
      final loserName = loser == ChessColor.red ? '红方' : '黑方';
      _showWinnerDialog(
        loser == ChessColor.red ? ChessColor.black : ChessColor.red,
        reason: '$loserName认输（投子判负）！',
      );
      return;
    }
    final loser = _isEndgame
        ? _egPlayerColor
        : (widget.isPvP ? _currentTurn : _humanColor);
    final loserName = loser == ChessColor.red ? '红方' : '黑方';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('认输'),
        content: Text(
          _isEndgame
              ? '确定认输？认输即挑战失败（不记通关）。'
              : '确定$loserName投子认输？认输后本局直接判负。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('继续对局'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('认输'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted || _isGameOver) return;
    if (_isEndgame) {
      _isGameOver = true;
      unawaited(_showEndgameResult(win: false, note: '认输——挑战失败'));
      return;
    }
    _showWinnerDialog(
      loser == ChessColor.red ? ChessColor.black : ChessColor.red,
      reason: '$loserName认输（投子判负）！',
    );
  }

  /// 求和：人人局弹窗由对方（当前行棋方）定夺，同意即和；
  /// 人机局与残局偏离后按评估分差裁断——AI 占优不超过 kDrawAcceptEvalGap
  /// 则接受，否则拒绝且可反复求和（局面变化后分差可能收窄）；
  /// 暗棋不提供求和按钮（评估分泄露暗子真实子力，无法公开裁断）；
  /// 残局口径：和棋=未通关，不写对局记录
  Future<void> _offerDraw() async {
    if (_isGameOver || _board.isDarkMode) return;
    // 联机模式：发送求和请求，等待对手回复
    if (widget.isOnline) {
      _sendOnlineDrawOffer();
      return;
    }
    if (widget.isPvP && !_isEndgame) {
      final answer = _currentTurn == ChessColor.red ? '黑方' : '红方';
      final agreed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('求和'),
          content: Text('对方提议和棋，$answer是否同意？'),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('拒绝，继续对局'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('同意和棋'),
            ),
          ],
        ),
      );
      if (!mounted) return;
      if (agreed == true && !_isGameOver) {
        _showDrawDialog(reason: '双方同意和棋');
      } else if (agreed == false) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('$answer拒绝和棋，对局继续'),
            duration: const Duration(seconds: 2),
          ),
        );
      }
      return;
    }
    // 人机/残局偏离：玩家提议，AI 按局面分差裁断（AI 视角：大优才拒和）
    final aiScore = ChessAI.evaluateBoard(
      _board,
      _aiColor,
      mover: _currentTurn,
    );
    if (aiScore <= kDrawAcceptEvalGap) {
      if (_isEndgame) {
        _isGameOver = true;
        unawaited(_showEndgameResult(win: false, note: 'AI 接受求和，本局未通关'));
      } else {
        _showDrawDialog(reason: 'AI 接受求和');
      }
    } else if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('AI 占优，拒绝和棋（可稍后再求）'),
          duration: Duration(seconds: 2),
        ),
      );
    }
  }

  // =========================================================================
  // 残局挑战模式：已迁至 game/game_page_endgame.dart
  // =========================================================================

  /// 测试专用：向当前棋盘注入题盘并复位对局态，
  /// 供结算弹窗等终局场景回归测试构造指定局面（生产代码不调用）
  @visibleForTesting
  void debugSetPuzzleBoard(void Function(ChessBoard board) surgery) {
    surgery(_board);
    setState(() {
      _selectedPoint = null;
      _hintMove = null;
      _currentTurn = ChessColor.red;
      _isGameOver = false;
    });
  }

  /// 测试专用：暴露棋盘数据供断言（如重开后子数复位）
  @visibleForTesting
  ChessBoard get debugBoard => _board;

  /// 测试专用：暴露当前行棋方与终局标志（供沙盘退出行方还原、
  /// 超时判负置终局等回归断言；生产代码不调用）
  @visibleForTesting
  ChessColor get debugCurrentTurn => _currentTurn;

  @visibleForTesting
  bool get debugIsGameOver => _isGameOver;

  /// 重置游戏到初始状态：重开棋盘、清空选中、红方先行、游戏未结束
  void _resetGame() {
    if (_isEndgame) {
      _resetEndgame();
      return;
    }
    if (_isCustom) {
      _resetCustom();
      return;
    }
    _aiGeneration++; // 作废 AI 正在思考中的搜索结果
    setState(() => _board.reset());
    _afterReset();
  }

  /// 自摆局重开：必须就地重摆回起点 FEN——`_board.reset()` 会回到**标准开局**，
  /// 对自摆局是错盘。fillBoardFromFen 内部会清吃子区/历史并重建
  /// 重复局与长将键基线（残留上一局计数会导致开局不久即误判和/负）
  void _resetCustom() {
    _aiGeneration++; // 作废 AI 正在思考中的搜索结果
    setState(() {
      fillBoardFromFen(_board, widget.startFen!);
      _initialPieceData = _board.encodePieceSnapshot();
      _selectedPoint = null;
      _hintMove = null;
      _currentTurn = redTurnOfFen(widget.startFen!)
          ? ChessColor.red
          : ChessColor.black;
      _isGameOver = false;
      _sandbox = false;
    });
    _maybeTriggerAiOpening(); // 玩家执黑时，重开后仍由 AI（红）先行
  }

  /// 常规局重置后的公共收尾（刷新回放起点、复位行方与棋钟）
  void _afterReset() {
    setState(() {
      _initialPieceData = _board.encodePieceSnapshot(); // 重开局刷新回放起点
      _selectedPoint = null;
      _hintMove = null; // 重开作废旧支招
      _currentTurn = ChessColor.red;
      _isGameOver = false;
      _sandbox = false; // 重开丢弃沙盘推演态（整局已重置，无需再回退）
      _initClock(); // 重开按当前设置重置棋钟（满时长）
    });
    _maybeTriggerAiOpening(); // 玩家执黑时，重开后仍由 AI（红）先行
  }

  /// 走子后播放对应的音效
  @override
  void _afterMove() {
    final lastRecord = _board.history.last;

    if (lastRecord.eatenPiece != null) {
      SoundService.playCapture();
    } else {
      SoundService.playMove();
    }

    if (_isGameOver) {
      SoundService.playCheckmate();
    } else if (_board.isKingInCheck(_currentTurn)) {
      SoundService.playCheck();
    }
  }

  // =========================================================================
  // 联机模式（局域网 P2P）：已迁至 game/game_page_online.dart
  // =========================================================================

  // =========================================================================
  // 触摸解析
  // =========================================================================
  Point<int>? _parseBoardPosition(Offset localPosition, Size size) =>
      BoardMetrics.hitTest(localPosition, size, flip: _flipped);

  /// (row, col) 处棋子的归属颜色：
  /// 暗棋按翻明状态/半场归属（未翻明子由行号定色），普通模式即棋子自身颜色
  ChessColor _effectiveColorOf(ChessPiece piece, int row) => _board.isDarkMode
      ? piece.getEffectiveColor(_board.mode, row)
      : piece.color;

  /// 重复禁走是否约束本页玩家选着：暗棋豁免（将军信息不可靠）、
  /// 设置 limit=0 关闭、残局正解线内以棋谱为准不过滤（偏离后 AI 接管即生效）、
  /// 研究模式豁免（允许回环摆弄）、沙盘豁免（推演可自由回环，键历史退盘即复原）
  bool get _repeatFilterOn =>
      !_board.isDarkMode &&
      !_sandbox &&
      AppSettings.instance.perpetualCheckLimit > 0 &&
      !(_isEndgame && (!_egOffBook || _egResearch));

  /// (fr,fc)→(tr,tc) 是否为行棋方被重复禁走的促着（AI 与人类同受约束）
  bool _isBannedTap(int fr, int fc, int tr, int tc) =>
      _repeatFilterOn &&
      ChessAI.isMoveBanned(
        _board,
        fr,
        fc,
        tr,
        tc,
        _currentTurn,
        AppSettings.instance.perpetualCheckLimit,
      );

  /// 统一的棋盘单击处理（普通/暗棋 × 人人/人机 共用一套交互）
  /// 由像素点击反算交叉点行列后转交 [_handleTapCell]。
  void _handleTap(TapDownDetails details, BuildContext context) {
    final renderBox = context.findRenderObject() as RenderBox;
    final pos = _parseBoardPosition(details.localPosition, renderBox.size);
    if (pos == null) return;
    _handleTapCell(pos.x, pos.y);
  }

  /// 棋盘单击核心（按真实行列）：手指点击（经 [_handleTap] 反算坐标）与读屏
  /// 无障碍语义激活（直接给行列）都落到此处，保证规则、禁走、交钟、联机发送、
  /// AI 触发完全一致。
  /// 流程：未选中 → 选中己方棋子；已选中 → 点自身取消 / 点合法目标走子 /
  /// 点己方其他棋子切换选中 / 其余（空点、不可达敌子）取消选中
  void _handleTapCell(int row, int col) {
    // 游戏结束、轮到引擎接手的对手（常规人机 AI 侧 / 残局偏离后，沙盘中
    // 双方均玩家手走不受此限）或对手棋谱应着在途窗口时，忽略玩家点击
    if (_isGameOver ||
        (!_sandbox &&
            _enginePlaysForOpponent &&
            _currentTurn == _aiColor) ||
        (_isEndgame && _egAwaitReply) ||
        (widget.isOnline && _waitingOpponentMove) ||
        (widget.isOnline && _disconnected) ||
        (widget.isOnline && _undoRequested) ||
        (widget.isOnline && _opponentUndoPending)) {
      return;
    }

    // 残局且尚未偏离正解也未开研究：交由专属处理（比对棋谱/自动应着/切 AI）；
    // 一旦 _egOffBook 或 _egResearch，则落入下方常规走子流程
    // （研究模式下双方均由玩家手走，偏离后则由引擎应一步）
    if (_isEndgame && !_egOffBook && !_egResearch) {
      _handleEndgameTap(row, col);
      return;
    }

    setState(() {
      final clickedPiece = _board.pieces[row][col];

      // 未选中任何棋子：尝试选中当前回合方的棋子
      if (_selectedPoint == null) {
        if (clickedPiece != null &&
            _effectiveColorOf(clickedPiece, row) == _currentTurn) {
          _selectedPoint = Point<int>(row, col);
        }
        return;
      }

      final fromRow = _selectedPoint!.x;
      final fromCol = _selectedPoint!.y;
      final selectedPiece = _board.pieces[fromRow][fromCol];

      // 选中棋子不存在（异常情况），清空选中
      if (selectedPiece == null) {
        _selectedPoint = null;
        return;
      }

      // 点击已选中棋子本身 → 取消选中
      if (fromRow == row && fromCol == col) {
        _selectedPoint = null;
        return;
      }

      // 点击合法目标 → 走子/吃子
      // （合法目标必不为己方占位，故与"切换选中"分支无冲突，顺序无关）
      if (_board
          .getSafeLegalMoves(fromRow, fromCol)
          .contains(Point<int>(row, col))) {
        // 重复禁走：合法但促超限同形的着对玩家同样禁走（提示后不代走）
        if (_isBannedTap(fromRow, fromCol, row, col)) {
          _selectedPoint = null;
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('重复同形已被规则禁止，请变着'),
              duration: Duration(seconds: 2),
            ),
          );
          return;
        }
        _board.makeMove(fromRow, fromCol, row, col);
        _selectedPoint = null;
        _hintMove = null; // 落子即消化支招，高亮不再适用新局面
        // 走子后切换回合到对方
        _currentTurn = _currentTurn == ChessColor.red
            ? ChessColor.black
            : ChessColor.red;
        if (_sandbox) {
          // 沙盘：不交接棋钟（单步钟继续扣实战行棋方）、不判终局只提示杀棋
          _sandboxNotifyMate();
        } else {
          _reanchorClock(); // 行方交接：重置单步钟并锚定墙钟
          _checkGameOver();
        }
        _afterMove();
        // 联机模式：落子后发送给对手。注意不能用 !_isGameOver 做守卫——
        // 上面 _checkGameOver() 已把「本步致杀」置为终局，那样恰好会把
        // 绝杀那一手拦下不发，导致本机弹杀窗而对手棋盘停在上一手两边分叉。
        // 本方法入口已拦截 _isGameOver，能走到此处必是本步刚落的有效着，
        // 无论是否致杀都须照发，让对手同步看到这步并各自弹出一致结算。
        if (widget.isOnline && !_disconnected) {
          _sendOnlineMove(fromRow, fromCol, row, col);
        }
        return;
      }

      // 点击己方另一颗可走棋子（暗棋含明棋与暗子）→ 切换选中
      if (clickedPiece != null &&
          _effectiveColorOf(clickedPiece, row) == _currentTurn) {
        _selectedPoint = Point<int>(row, col);
        return;
      }

      // 不可达的空白或敌方棋子 → 取消选中
      _selectedPoint = null;
    });

    // 走子后轮到引擎接手的对手 → 触发 AI 搜索（人机模式 / 残局偏离后；
    // 沙盘中 AI 全程不介入）
    if (!_sandbox &&
        !_isGameOver &&
        _enginePlaysForOpponent &&
        _currentTurn == _aiColor) {
      Future.delayed(const Duration(milliseconds: 300), () => _makeAIMove());
    }
  }

  // =========================================================================
  // AI 走子与支招：已迁至 game/game_page_ai.dart
  // =========================================================================

  /// 将本局写入历史记录：走子序列取自 history（已是含悔棋后的真实路径），
  /// 起点用开局瞬间固化的快照，回放时逐步 makeMove 即可确定性重现全程。
  /// 和棋终局传 [winner]=null 且 [isDraw]=true（区分于存档局的 winner=null）
  /// 返回构造的记录（调用方缓存后可直接传给回放页复盘）
  GameRecord _saveGameRecord(
    ChessColor? winner,
    String reason, {
    bool isDraw = false,
  }) {
    final now = DateTime.now();
    final record = GameRecord(
      id: now.microsecondsSinceEpoch.toString(),
      time: now,
      mode: _board.mode,
      isPvP: widget.isPvP,
      difficultyText: widget.isPvP ? '' : _getDifficultyText(),
      humanColor: _humanColor,
      winner: winner,
      isDraw: isDraw,
      reason: reason,
      initialPieceData: _initialPieceData,
      moves: [
        for (final r in _board.history)
          [r.move.from.x, r.move.from.y, r.move.to.x, r.move.to.y],
      ],
    );
    // 自摆演练局不入历史：仍构造 record 并缓存到 _lastRecord，
    // 终局弹窗的「复盘分析」链路与在棋盘上复盘照常可用，只是不落库；
    // 落盘后台串行（内存表已同步更新），显式 unawaited 标注
    if (!_isCustom) unawaited(GameRecordService.append(record));
    return record;
  }

  /// 获取 AI 难度的中文显示文本
  String _getDifficultyText() {
    switch (widget.difficulty) {
      case AIDifficulty.easy:
        return '简单';
      case AIDifficulty.medium:
        return '中等';
      case AIDifficulty.hard:
        return '困难';
    }
  }

  /// 悔棋：人人模式撤销 1 步；人机模式 AI 已应棋时撤销 2 步（AI + 玩家各 1 步），
  /// AI 尚未落子（思考中）时仅撤销玩家 1 步，均恢复轮到玩家；
  /// 已终局（关掉结算弹窗后点悔棋）时先复活本局：AI 致终局的最后一手
  /// 连同玩家前一手一起撤销（玩家获得规避机会），玩家自己走出终局则仅撤 1 手
  void _undo() {
    // 联机模式：悔棋需对手确认；终局态放开（同意后悔一手复活）
    if (widget.isOnline) {
      if (_disconnected || _undoRequested) return;
      if (_board.history.isEmpty) return;
      _requestOnlineUndo();
      return;
    }
    if (_isEndgame) {
      _undoEndgame();
      return;
    }
    if (_sandbox) {
      // 沙盘悔棋：只撤推演着且不退过进入点；棋钟不重置不交接
      // （沙盘期间一直在扣实战行棋方， undo 不影响扣时对象）
      if (_board.history.length <= _sandboxBasePly) return;
      setState(() {
        _board.undoMove();
        _selectedPoint = null;
        _hintMove = null;
        _currentTurn = _currentTurn == ChessColor.red
            ? ChessColor.black
            : ChessColor.red;
      });
      return;
    }
    _aiGeneration++; // 作废 AI 正在思考中的搜索结果，防止悔棋后旧结果落盘

    setState(() {
      _hintMove = null; // 局面回退，未执行的支招作废
      if (_isGameOver) {
        // 终局复活：人机局末手若属 AI（其绝杀/吃将得手），多撤一手连玩家劣着一起回退
        int steps = 1;
        if (!widget.isPvP && _board.history.length >= 2) {
          final mv = _board.history.last.move; // 末手走完后棋子恒在终点
          final mover = _board.pieces[mv.to.x][mv.to.y];
          if (mover != null && mover.color == _aiColor) steps = 2;
        }
        for (int i = 0; i < steps; i++) {
          _board.undoMove();
        }
        _selectedPoint = null;
        // 红恒先手：撤销后按剩余手数奇偶还原行方，四模式统一成立
        _currentTurn = _board.history.length.isEven
            ? ChessColor.red
            : ChessColor.black;
        _isGameOver = false;
      } else if (widget.isPvP) {
        // 双人模式：撤销 1 步
        if (_board.undoMove()) {
          _selectedPoint = null;
          _currentTurn = (_currentTurn == ChessColor.red)
              ? ChessColor.black
              : ChessColor.red;
        }
      } else if (_currentTurn == _aiColor) {
        // 人机模式：玩家刚走完、AI 还没落子（含思考中），最后一步是玩家的，只撤销 1 步
        if (_board.history.isNotEmpty) {
          _board.undoMove(); // 撤销玩家的走法
          _selectedPoint = null;
          _currentTurn = _humanColor; // 重新轮到玩家
        }
      } else if (_board.history.length >= 2) {
        // 人机模式：AI 已应过一步，撤销 2 步（AI 1步 + 玩家 1步）
        _board.undoMove(); // 撤销 AI 的走法
        _board.undoMove(); // 撤销玩家的走法
        _selectedPoint = null;
        _currentTurn = _humanColor; // 重新轮到玩家
      }
    });

    // 悔棋后行方可能变更：重置单步钟并锚定墙钟；若之前因终局（超时/复活）
    // 停过钟、现又回到进行中则重新起走（棋钟仅人人局激活）
    if (_clockOn) {
      _reanchorClock();
      if (!_isGameOver) _startTicker();
    }

    // 终局复活后一般恰轮到玩家；极端情形（如一着速败局）轮到 AI 时补触发一手
    if (!widget.isPvP && !_isGameOver && _currentTurn == _aiColor) {
      Future.delayed(const Duration(milliseconds: 300), () => _makeAIMove());
    }
  }

  /// 构建对战页面 UI：顶部信息栏（模式 + 当前回合）+ 棋盘绘制区 + 底部控制栏
  @override
  Widget build(BuildContext context) {
    // 计算当前选中棋子的安全合法走法（用于绘制落子提示点）；
    // 重复禁走的促着不再提示（玩家与 AI 同受约束，见 _isBannedTap）
    List<Point<int>> legalMoves = _selectedPoint != null
        ? _board.getSafeLegalMoves(_selectedPoint!.x, _selectedPoint!.y)
        : <Point<int>>[];
    if (_selectedPoint != null && _repeatFilterOn) {
      legalMoves = legalMoves
          .where(
            (p) =>
                !_isBannedTap(_selectedPoint!.x, _selectedPoint!.y, p.x, p.y),
          )
          .toList();
    }

    // 根据模式与难度生成顶部标题文案（残局开启研究时标注「研究」）
    final String modeTitle = _isEndgame
        ? '${_egResearch ? '研究' : '残局'}·${widget.endgame!.title}'
        : _isCustom
        ? '自摆演练'
        : widget.isOnline
        ? (_board.isDarkMode ? '联机暗棋' : '局域网对战')
        : _sandbox
        ? '沙盘推演'
        : _board.isDarkMode
        ? '暗棋对战'
        : (widget.isPvP ? '人人对战' : '人机对战 (${_getDifficultyText()})');
    final String turnTitle = _currentTurn == ChessColor.red ? '红方' : '黑方';
    final Color turnColor = _currentTurn == ChessColor.red
        ? Colors.red
        : Colors.black;

    // 局面评估改到展开时才在 EvalBar 处现算（纯静态读盘，不走搜索）；
    // 暗棋不做评估条（evaluateBoard 暗棋近似会泄露暗子真实子力）

    return Scaffold(
      // 顶栏只留标题与返回：功能按钮已全部下移底部控制栏
      //（拇指热区更易触达，新增功能不再挤压标题区）
      appBar: AppBar(
        title: const Text('中国象棋'),
        centerTitle: true,
      ),

      backgroundColor: const Color(0xFFF5E6C8),
      body: Column(
        children: [
          // 游戏信息栏（显示模式和当前回合）
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 16),
            decoration: BoxDecoration(
              color: Colors.brown.shade100,
              border: Border(
                bottom: BorderSide(color: Colors.brown.shade300, width: 1),
              ),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceEvenly,
              children: [
                // 左侧：游戏模式（文案短，少占配额）
                Expanded(
                  flex: 2,
                  child: Text(
                    modeTitle,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.bold,
                      color: Colors.brown.shade800,
                    ),
                  ),
                ),
                // 分隔线
                Container(width: 1, height: 20, color: Colors.brown.shade400),
                // 右侧：当前回合（长文案主区，多占配额；
                // FittedBox 兜底窄屏等比缩小，避免“已结束 · 可悔棋复活”溢出）
                Expanded(
                  flex: 3,
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.center,
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        // AI 后台搜索期间显示转圈指示，避免长考时疑似卡死
                        if (!widget.isPvP && _isAiThinking) ...[
                          const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Colors.brown,
                            ),
                          ),
                          const SizedBox(width: 6),
                        ],
                        // 沙盘态小徽标：明示当前盘面是推演分支而非实战
                        if (_sandbox) ...[
                          Icon(
                            Icons.science,
                            size: 15,
                            color: Colors.teal.shade700,
                          ),
                          const SizedBox(width: 6),
                        ],
                        Icon(Icons.circle, color: turnColor, size: 16),
                        const SizedBox(width: 6),
                        Text(
                          // 关掉结算弹窗后棋盘处于终局态：明示可悔棋复活或重开，
                          // 避免点击无响应疑似卡死
                          _isGameOver
                              ? '已结束 · 可悔棋复活'
                              : '$turnTitle回合',
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.bold,
                            color: turnColor,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),

          // 棋钟栏（仅人人局且开启任一限时时显示）
          if (_clockOn) _buildClockBar(),

          // 局面评估横条：红左黑右、等分=均势、红优红多（暗棋不提供，默认收起）
          if (!_board.isDarkMode && _showEvalBar)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
              child: EvalBar(
                scoreRed: ChessAI.evaluateBoard(
                  _board,
                  ChessColor.red,
                  mover: _currentTurn,
                ),
              ),
            ),

          // 棋盘区域：保持 9:10 比例，使用 GestureDetector 捕获点击，CustomPaint 绘制
          Expanded(
            child: Center(
              child: AspectRatio(
                aspectRatio: 9 / 10,
                child: Container(
                  margin: const EdgeInsets.all(16),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    // 沙盘态：木色底与棕框改冷色压暗，与实战盘面一眼区分
                    color: _sandbox
                        ? const Color(0xFFD7CFC0)
                        : const Color(0xFFE8C39E),
                    border: Border.all(
                      color: _sandbox
                          ? Colors.teal.shade300
                          : Colors.brown.shade800,
                      width: 4,
                    ),
                    boxShadow: const [
                      BoxShadow(blurRadius: 10, color: Colors.black26),
                    ],
                  ),
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      return GestureDetector(
                        onTapDown: (details) => _handleTap(details, context),
                        child: Stack(
                          fit: StackFit.passthrough,
                          children: [
                            ChessBoardWidget(
                              board: _board,
                              selectedPoint: _selectedPoint,
                              legalMoves: legalMoves,
                              flip: _flipped,
                              hintMove: _hintMove,
                              // 无障碍：读屏激活交叉点时复用同一按格走子核心
                              onCellTap: (p) => _handleTapCell(p.x, p.y),
                            ),
                            // 沙盘遮罩：整面盘面压暗强化「非实战」感知；
                            // IgnorePointer 让点击穿透，推演走子不受影响
                            if (_sandbox)
                              Positioned.fill(
                                child: IgnorePointer(
                                  child: DecoratedBox(
                                    decoration: BoxDecoration(
                                      color: Colors.blueGrey.withValues(
                                        alpha: 0.18,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            // 联机断线遮罩
                            if (widget.isOnline && _disconnected)
                              Positioned.fill(
                                child: Container(
                                  color: Colors.black.withValues(alpha: 0.55),
                                  child: Center(
                                    child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(Icons.wifi_off,
                                            size: 48, color: Colors.red.shade300),
                                        const SizedBox(height: 12),
                                        const Text(
                                          '对手已断线',
                                          style: TextStyle(
                                              fontSize: 20,
                                              color: Colors.white,
                                              fontWeight: FontWeight.bold),
                                        ),
                                        const SizedBox(height: 6),
                                        Text(
                                          '等待重连中（60秒超时判负）',
                                          style: TextStyle(
                                              fontSize: 14,
                                              color: Colors.white70),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            // 联机等待对手落子不再加浮层提示：棋钟行方高亮与
                            // 顶栏回合已足够表达等待态，叠字反而干扰观盘
                          ],
                        ),
                      );
                    },
                  ),
                ),
              ),
            ),
          ),

          // 底部控制栏：原顶栏动作键整体下移（手机拇指热区更易触达）；
          // 左侧工具图标 + 右侧悔棋主按钮，SafeArea 避开系统导航条
          SafeArea(
            top: false,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              decoration: BoxDecoration(
                color: Colors.brown.shade100,
                border: Border(
                  top: BorderSide(color: Colors.brown.shade300, width: 1),
                ),
              ),
              child: Row(
                children: [
                  // 工具图标组：窄屏下可横向滚动兜底，避免按钮总数超过屏宽时
                  // RenderFlex 溢出（黄黑警告条）
                  Expanded(
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        children: [
                          // 支招按钮：AI 推荐当前行方一手并高亮起终点，不代走；
                          // 搜索中转圈代替图标；轮到 AI/终局/思考中禁用；联机模式隐藏
                          if (!widget.isOnline)
                          IconButton(
                            icon: _isHintThinking
                                ? const SizedBox(
                              width: 20,
                              height: 20,
                              child: CircularProgressIndicator(
                                strokeWidth: 2.5,
                                color: Colors.amber,
                              ),
                            )
                                : const Icon(
                              Icons.lightbulb,
                              color: Colors.amber,
                            ),
                            tooltip: '支招（提示下一步）',
                            onPressed:
                            _isGameOver ||
                                _isHintThinking ||
                                (!widget.isPvP &&
                                    !_sandbox &&
                                    _currentTurn == _aiColor)
                                ? null
                                : _showHint,
                          ),
                          // 沙盘开关（仅常规对局，残局有研究、暗棋防泄暗子）：
                          // 从当前实战局面分支手走推演，退出自动回退恢复实战态；
                          // 棋钟照走扣实战行棋方，剩 10 秒自动退出
                          if (_sandboxAllowed)
                            IconButton(
                              icon: Icon(
                                Icons.science,
                                color: _sandbox ? Colors.teal : null,
                              ),
                              tooltip: _sandbox
                                  ? '退出沙盘（恢复实战局面）'
                                  : '沙盘推演（从当前局面分支试走）',
                              onPressed: _isGameOver ||
                                  _isAiThinking ||
                                  _isHintThinking
                                  ? null
                                  : () => _sandbox
                                        ? _exitSandbox()
                                        : _enterSandbox(),
                            ),
                          // 研究模式开关（仅残局）：开启后双方由玩家手走，
                          // 棋谱/AI 摘除、不记通关；关闭则确认后本题重开
                          if (_isEndgame)
                            IconButton(
                              icon: Icon(
                                Icons.splitscreen,
                                color: _egResearch
                                    ? Colors.brown.shade800
                                    : null,
                              ),
                              tooltip: _egResearch
                                  ? '退出研究（本题重开回到挑战）'
                                  : '研究模式（自己走两边）',
                              onPressed: _toggleResearch,
                            ),
                          // 评估条显隐开关：按需展开查看实时局面分（暗棋不提供，
                          // 残局仅研究模式提供——正解线/AI 接管局泄露评估无意义）
                          if (!_board.isDarkMode && (!_isEndgame || _egResearch))
                            IconButton(
                              icon: Icon(
                                _showEvalBar ? Icons.visibility_off : Icons
                                    .visibility,
                                color: _showEvalBar ? Colors.brown : null,
                              ),
                              tooltip: _showEvalBar
                                  ? '隐藏评估条'
                                  : '显示评估条',
                              onPressed: () {
                                setState(() => _showEvalBar = !_showEvalBar);
                                // 顺手记住本次选择，下次进对局页即此状态（与设置页同一存储）
                                AppSettings.instance.setEvalBarDefaultOpen(
                                    _showEvalBar);
                              },
                            ),
                          // AI 日志开关：弹出搜索日志面板（仅 debug/profile 模式显示，正式版自动隐藏）
                          if (!kReleaseMode)
                            IconButton(
                              icon: const Icon(Icons.receipt_long),
                              tooltip: 'AI 日志',
                              onPressed: () =>
                                  showModalBottomSheet(
                                    context: context,
                                    isScrollControlled: true,
                                    builder: (context) => const AiLogSheet(),
                                  ),
                            ),
                          // 存档按钮：进行中的局面写入存档位（历史对局页可继续）；
                          // 空局/终局/AI 思考中不可存（首手前存档无意义，思考中状态不稳定）；
                          // 残局与自摆演练局不入对局存档（残局进度由 EndgameService
                          // 单独记录，自摆局定位为纯演练不入库），不出按钮；联机模式隐藏
                          if (!_isEndgame && !_isCustom && !widget.isOnline)
                            IconButton(
                            icon: const Icon(Icons.save),
                            tooltip: '保存本局（存档）',
                            onPressed: (
                                _isGameOver || _sandbox || _isAiThinking ||
                                    _board.history.isEmpty
                            )
                                ? null
                                : _saveSaveSlot,
                          ),
                          // 求和/认输：终局、AI 思考中禁用；暗棋不出求和按钮
                          //（评估分泄露暗子信息）；残局仅偏离正解（AI 接管）且
                          // 未开研究时可用（研究无胜负结算概念），
                          // 对手应着在途窗口同样禁用
                          if ((!_isEndgame ||
                                  (_egOffBook &&
                                      !_egResearch &&
                                      !_board.isDarkMode)))
                            IconButton(
                              icon: const Icon(
                                Icons.handshake,
                                color: Colors.brown,
                              ),
                              tooltip: '求和',
                              onPressed:
                              (_isGameOver || _sandbox ||
                                  _isAiThinking ||
                                  (_isEndgame && _egAwaitReply))
                                  ? null
                                  : _offerDraw,
                            ),
                          if (!_isEndgame || (_egOffBook && !_egResearch))
                            IconButton(
                              icon: const Icon(
                                Icons.flag,
                                color: Colors.redAccent,
                              ),
                              tooltip: '认输（投子判负）',
                              onPressed:
                              (_isGameOver || _sandbox ||
                                  _isAiThinking ||
                                  (_isEndgame && _egAwaitReply))
                                  ? null
                                  : _resign,
                            ),
                          // 重新开始按钮（联机模式隐藏：重开仅重置本机盘面，
                          // 不通知对手，会造成两边局面分叉）
                          if (!widget.isOnline)
                          IconButton(
                            icon: const Icon(Icons.refresh),
                            tooltip: '重新开始',
                            onPressed: _resetGame,
                          ),
                        ],
                      ),
                    ),
                  ),
                  // 悔棋主按钮（无历史走法时禁用）：终局后点击即复活本局；
                  // 沙盘中以进入点为底线（不可退过实战局面）
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: FilledButton.icon(
                      onPressed: _board.history.length <=
                              (_sandbox ? _sandboxBasePly : 0)
                          ? null
                          : _undo,
                      icon: const Icon(Icons.undo),
                      label: const Text('悔棋'),
                      style: FilledButton.styleFrom(
                        backgroundColor: Colors.brown.shade700,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
