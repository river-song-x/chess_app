// 对局页 AI 调度职责分片（game_page.dart 的 part 文件）
// 承载：AI 走子触发与过期结果作废、支招搜索、人机重复禁走阈值
part of '../game_page.dart';

/// AI 调度 mixin：引擎走子与支招的异步编排
// 基类为库私有拆分基类，不对外暴露
// ignore: library_private_types_in_public_api
mixin GameAiMixin on _ChessGamePageBase {
  @override
  bool _isAiThinking = false; // AI 是否正在后台搜索（防止重复触发）
  @override
  int _aiGeneration = 0; // AI 搜索代数：棋盘变动（悔棋/重开）时递增，用于作废过期的搜索结果
  @override
  bool _isHintThinking = false; // 支招搜索进行中（按钮转圈与防重复触发）

  /// 人机局 AI 侧的重复禁走阈值：恒比玩家严——只要会复现本局已出现过的
  /// （局面+行方+将军）同形即禁（limit=1），逼 AI 主动变着，不再靠长将/长捉
  /// 刷重复拖死对局；玩家侧仍用设置项阈值。设置项总闸关闭（≤0）时 AI 同关。
  /// 与 [_makeAIMove]、[_checkGameOver] 的 AI 侧裁断同源，避免走子与裁断阈不一致致 AI 卡死
  @override
  int get _aiRepeatLimit =>
      AppSettings.instance.perpetualCheckLimit <= 0
      ? 0
      : ChessAI.kAiRepeatLimit;

  /// 人机对战且玩家执黑（AI 执红先手）时，自动触发 AI 走开局第一步；
  /// 红方恒先行，故仅在 AI 执红时补这一手，玩家执红时由玩家先走
  void _maybeTriggerAiOpening() {
    if (!widget.isPvP && _aiColor == ChessColor.red) {
      Future.delayed(const Duration(milliseconds: 300), () => _makeAIMove());
    }
  }

  /// 触发 AI 走棋：调用 AI 计算最佳走法并执行
  /// 搜索在后台 Isolate 中进行（限时迭代加深），不阻塞 UI 线程；
  /// 通过代数校验丢弃悔棋/重开期间产生的过期结果，防止走棋错乱
  @override
  void _makeAIMove() async {
    if (!mounted) return;
    if (_isGameOver || !_enginePlaysForOpponent) return;
    if (_sandbox) return; // 沙盘中 AI 不介入（退沙盘后若轮到 AI 会补触发）
    if (_currentTurn != _aiColor) return;
    if (_isAiThinking) return; // 避免重复触发并行搜索

    // 置位需走 setState，否则顶栏"AI 思考中"指示器不会重建显示
    setState(() => _isAiThinking = true);
    final generation = ++_aiGeneration;

    Move? aiMove;
    try {
      // 让 AI 以其执子颜色在后台 Isolate 中计算最佳走法
      aiMove = await thinkAiMove(
        _board,
        _aiColor,
        difficulty: widget.difficulty,
        repeatLimit: _aiRepeatLimit,
        skipBook: _isCustom, // 自摆局面不适用标准开局谱
      );
    } finally {
      if (mounted) setState(() => _isAiThinking = false);
    }

    if (!mounted) return;

    // 等待期间棋盘发生了变化（悔棋/重开），丢弃本次结果
    if (generation != _aiGeneration) {
      // 若仍轮到 AI，按最新棋盘重新搜索
      if (!_isGameOver && _enginePlaysForOpponent && _currentTurn == _aiColor) {
        _makeAIMove();
      }
      return;
    }

    if (_isGameOver) return;

    // 拷贝为 final 局部变量，便于在 setState 闭包内通过空安全检查
    final move = aiMove;
    if (move != null) {
      setState(() {
        _board.makeMove(move.from.x, move.from.y, move.to.x, move.to.y);
        _hintMove = null; // AI 落子同样作废未执行的支招
        _currentTurn = _humanColor;

        _checkGameOver();
        _afterMove();
      });
    }
  }

  /// 支招：用 AI 引擎搜索当前行方推荐一手，仅高亮盘面不代走。
  /// 难度取本局难度与中等的较大者（支招应有参考价值，简单局也不给水招）；
  /// 人人局固定中等；开局库/时间倍率等设置由 thinkAiMove 内部统一生效；
  /// 异步期间用全局手数校验：思考中玩家走子/悔棋则丢弃过期结果
  void _showHint() async {
    // 残局且仍在正解线上：提示直接给出棋谱当前主变那着（不走 AI 搜索）；
    // 偏离正解或开启研究后则落入下方通用引擎支招，推荐当前行方的最佳着
    if (_isEndgame && !_egOffBook && !_egResearch) {
      if (_isGameOver || _egAwaitReply || _egOptions.isEmpty) return;
      setState(() => _hintMove = iccsToMove(_egOptions.first.move));
      return;
    }
    if (_isGameOver || _isHintThinking) return;
    if (!_sandbox &&
        _enginePlaysForOpponent &&
        _currentTurn == _aiColor) {
      return; // 轮到引擎接手的对手时无招可支（沙盘中双方均玩家手走，可支）
    }

    final hintColor = _currentTurn;
    final hintDifficulty = widget.isPvP ||
        widget.difficulty == AIDifficulty.easy
        ? AIDifficulty.medium
        : widget.difficulty;
    final plyAtRequest = _board.plyCount;

    setState(() {
      _isHintThinking = true;
      _hintMove = null;
    });

    Move? mv;
    try {
      mv = await thinkAiMove(
        _board,
        hintColor,
        difficulty: hintDifficulty,
        skipBook: _isCustom,
      );
    } finally {
      if (mounted) setState(() => _isHintThinking = false);
    }

    if (!mounted) return;
    if (plyAtRequest != _board.plyCount) return; // 搜索期间盘面已变，招数过期
    if (mv == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('当前方已无合法走法'),
          duration: Duration(seconds: 2),
        ),
      );
      return;
    }
    setState(() => _hintMove = mv);
  }
}
