// 对局页残局挑战职责分片（game_page.dart 的 part 文件）
// 承载：正解变着树游历、对手棋谱应着、偏离后 AI 接管裁断、
// 研究模式开关、残局悔棋/重开与专属结算弹窗
part of '../game_page.dart';

/// 残局正解线一步完整台阶：该决策点选项集、玩家正解着、对手棋谱应着
/// （杀着落在变着树叶节点时无应着）；悔棋直接还原 options，天然支持分支回退
typedef _EgStep = ({
  List<EndgameNode> options,
  EndgameNode player,
  EndgameNode? opp,
});

/// 残局挑战 mixin：棋谱游历、研究模式与残局专属终局裁断
// 基类为库私有拆分基类，不对外暴露
// ignore: library_private_types_in_public_api
mixin GameEndgameMixin on _ChessGamePageBase {
  /// 正解变着树游历态：_egOptions 为当前决策点的可选正解节点集（空 = 已走完）；
  /// _egSteps 把已走台阶整体入栈（含当时选项集，悔棋时原位还原以支持分支回退）
  final List<_EgStep> _egSteps = [];
  @override
  List<EndgameNode> _egOptions = const [];

  /// 对手棋谱应着在途窗口：玩家着飞完后再单独成帧提交应着（两着动画不糊在一起），
  /// 期间屏蔽点击/悔棋；_egReplyGen 代数用于悔棋/重开时作废在途应着
  @override
  bool _egAwaitReply = false;
  int _egReplyGen = 0;

  /// 是否已偏离正解线：true 后对手交由 AI 接管，真实下到将死/困毙才分胜负
  @override
  bool _egOffBook = false;

  /// 是否处于研究模式（残局专属开关）：开启后红黑双方均由玩家手动轮走，
  /// 正解树游历与 AI 接管全部摘除，终局仅提示、不记通关进度；
  /// 关闭则本题重开回到挑战（研究中任意摆弄后局面已不在正解线上）
  @override
  bool _egResearch = false;

  /// 残局专属单击处理（仅在尚未偏离正解时进入）：选子/改选与常规一致，
  /// 落子命中变着树当前决策点的任一分支正解则提交并自动走主变对手应着
  /// （分帧落地、各走各的飞行动画），应着为空即叶节点杀着、即时通关；
  /// 落子为合法但非正解时不再拒绝，而是接受该着、置 _egOffBook 切换到 AI
  /// 执对手接管，从此进入真实对局
  void _handleEndgameTap(int row, int col) {
    // 未选中：仅选中先行方（玩家）棋子
    if (_selectedPoint == null) {
      final p = _board.pieces[row][col];
      if (p != null && p.color == _egPlayerColor) {
        setState(() => _selectedPoint = Point<int>(row, col));
      }
      return;
    }

    final fr = _selectedPoint!.x;
    final fc = _selectedPoint!.y;

    // 点已选之子 → 取消选中
    if (fr == row && fc == col) {
      setState(() => _selectedPoint = null);
      return;
    }

    final target = Point<int>(row, col);
    if (_board.getSafeLegalMoves(fr, fc).contains(target)) {
      // 比对变着树：落点属于当前决策点任一正解分支即命中棋谱
      final iccs = moveToIccs(Move(from: Point<int>(fr, fc), to: target));
      EndgameNode? hit;
      for (final n in _egOptions) {
        if (n.move == iccs) {
          hit = n;
          break;
        }
      }
      if (hit != null) {
        final player = hit; // 非空拷贝：setState 闭包捕获不参与流类型提升
        // 对手应着取命中节点首子（主变）；无子即本着为终局叶——胜题为杀着、
        // 和题为谱末着（均即时通关）
        final opp = player.children.isEmpty ? null : player.children.first;
        setState(() {
          _board.makeMove(fr, fc, row, col); // 玩家正解着
          _selectedPoint = null;
          _hintMove = null;
          _egSteps.add((options: _egOptions, player: player, opp: opp));
          if (opp == null) {
            // 叶节点终着（胜题杀着/和题谱末着）落地 → 即时通关
            _isGameOver = true;
            _egOptions = const [];
          } else {
            // 下一决策点 = 对手应着之下的玩家选项集（可多路分支）；
            // 应着延至下一帧提交，两着飞行动画不糊在同一帧
            _egOptions = opp.children;
            _egAwaitReply = true;
          }
        });
        _playEndgameMoveSound();
        if (opp == null) {
          SoundService.playCheckmate();
          _showEndgameResult(win: true);
        } else {
          _applyEndgameReply(opp);
        }
        return;
      }
      // 合法但偏离正解：接受这着棋，置 _egOffBook 切换 AI 执对手接管，
      // 从此进入真实对局（玩家仍走 _egPlayerColor，AI 走对侧直到一方被将死）
      setState(() {
        _board.makeMove(fr, fc, row, col);
        _selectedPoint = null;
        _hintMove = null;
        _egOffBook = true;
        _currentTurn = _currentTurn == ChessColor.red
            ? ChessColor.black
            : ChessColor.red;
        _checkGameOver(); // 残局感知：偏离着法若意外将死对手即判胜
        _afterMove();
      });
      if (!_isGameOver && _currentTurn == _aiColor) {
        Future.delayed(const Duration(milliseconds: 300), () => _makeAIMove());
      }
      return;
    }

    // 非合法落点：点己方可走之子则改选，其余取消选中
    final clickedPiece = _board.pieces[row][col];
    setState(() {
      if (clickedPiece != null && clickedPiece.color == _egPlayerColor) {
        _selectedPoint = Point<int>(row, col);
      } else {
        _selectedPoint = null;
      }
    });
  }

  /// 残局走子音效：末子吃子则吃子音，否则走子音（通关音效在调用处另发）
  void _playEndgameMoveSound() {
    if (_board.history.last.eatenPiece != null) {
      SoundService.playCapture();
    } else {
      SoundService.playMove();
    }
  }

  /// 对手棋谱应着的分帧提交：等玩家那着 _ArcMover 飞完（约 450ms）后另起
  /// setState，应着自然获得自己的飞行动画；悔棋/重开递增代数作废在途应着。
  /// 应着自身为叶（无子）仅可能出现在和局题（谱末着由对手走出），落地即通关
  void _applyEndgameReply(EndgameNode opp) {
    final gen = ++_egReplyGen;
    final mv = iccsToMove(opp.move);
    Future.delayed(const Duration(milliseconds: 450), () {
      if (!mounted || gen != _egReplyGen || !_egAwaitReply) return;
      setState(() {
        _board.makeMove(mv.from.x, mv.from.y, mv.to.x, mv.to.y);
        _egAwaitReply = false;
        if (opp.children.isEmpty) {
          _isGameOver = true;
          _egOptions = const [];
        }
      });
      _playEndgameMoveSound();
      if (opp.children.isEmpty) _showEndgameResult(win: true);
    });
  }

  /// 残局真实终局判定（偏离正解进入 AI 对局后）：任一方被将死/困毙即结算，
  /// 其后接重复裁断与 60 回合时钟（口径同常规局，但和棋=未通关不写记录）；
  /// 正解线内不裁断（棋谱短线不循环）
  @override
  void _checkEndgameOver() {
    if (_isGameOver) return;
    // 研究模式：仅将死/困毙提示收尾（不记通关不进下一题），
    // 重复循环与无吃子时钟不裁断——研究时允许随意回环摆弄
    if (_egResearch) {
      if (_board.isCheckmated(_currentTurn)) {
        _isGameOver = true;
        _showResearchResult();
      }
      return;
    }
    if (_board.isCheckmated(_currentTurn)) {
      _isGameOver = true;
      _showEndgameResult(win: _currentTurn != _egPlayerColor);
      return;
    }
    if (!_egOffBook) return;
    // 重复禁走裁断（口径同常规局）：被将方应将豁免、不在此裁；未被将的行棋方
    // 被掏空时——禁集含将→循环带将变不出，行棋方（犯方）判负；全非将→不变作和，本局未通关
    final verdict = ChessAI.repetitionVerdict(
      _board,
      _currentTurn,
      AppSettings.instance.perpetualCheckLimit,
    );
    if (verdict != RepetitionVerdict.playing) {
      _isGameOver = true;
      if (verdict == RepetitionVerdict.moverLoss) {
        final loserName = _currentTurn == ChessColor.red ? '红方' : '黑方';
        _showEndgameResult(
          win: _currentTurn != _egPlayerColor,
          note: '长将禁走不变，$loserName判负！',
        );
      } else {
        _showEndgameResult(win: false, note: '重复局面双方不变作和，本局未通关');
      }
      return;
    }
    if (_board.noCapturePlies >= ChessBoard.kDrawNoCapturePlies) {
      _isGameOver = true;
      _showEndgameResult(win: false, note: '连续 60 步无吃子判和，本局未通关');
    }
  }

  /// 残局结算弹窗：[win] 为真记录通关进度并给“下一题”（和局题走完亦走此路径，
  /// 标题改「妙和达成」）；为假仅给“重玩本题”；
  /// [note] 为裁断类结算（和棋/认输/长将判负）的原因副标题，替代默认反杀文案；
  /// 裁断和棋与认输均不记通关（win=false 路径天然不写 markCleared）
  /// 通关进度与“下一题”均限定在本分类（widget.endgameCollectionId）内
  @override
  Future<void> _showEndgameResult({required bool win, String? note}) async {
    final puzzle = widget.endgame!;
    final cid = widget.endgameCollectionId;
    final svc = EndgameService.instance;
    if (win) svc.markCleared(cid, puzzle.id);
    // 同分类内下一道未通关题；全部通关则无“下一题”
    final next = win ? svc.nextUnclearedIn(cid, puzzle.id) : null;
    final hasNext = next != null;
    final action = await showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (dialogCtx) => AlertDialog(
        title: Stack(
          alignment: Alignment.center,
          children: [
            Text(
              win
                  ? (puzzle.drawPuzzle ? '妙和达成 · 通关！' : '通关！')
                  : (note == null ? '挑战失败' : '终局裁断'),
            ),
            Align(
              alignment: Alignment.centerRight,
              child: IconButton(
                icon: const Icon(Icons.close, size: 22),
                tooltip: '关闭（回到棋盘）',
                onPressed: () => Navigator.of(dialogCtx).pop(),
              ),
            ),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              puzzle.title,
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 6),
            Text(
              note ??
                  (win
                      ? '本集已通关 ${svc.clearedIn(cid)} / ${svc.totalIn(cid)}'
                      : '偏离正解后被反杀，回看正解再战～'),
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 14, color: Colors.grey.shade700),
            ),
          ],
        ),
        actionsAlignment: MainAxisAlignment.center,
        actions: [
          TextButton(
            onPressed: () {
              Navigator.of(dialogCtx).pop();
              _resetEndgame();
            },
            child: const Text('重玩本题'),
          ),
          if (win && hasNext)
            ElevatedButton(
              onPressed: () => Navigator.of(dialogCtx).pop('next'),
              child: const Text('下一题'),
            ),
        ],
      ),
    );
    // 选了“下一题”：用新对局替换当前（旧）对局页而非压栈——
    // 否则在新一局点返回会退回上一局，替换后返回直达选题页
    if (action == 'next' && next != null && mounted) {
      Navigator.of(context).pushReplacement(
        MaterialPageRoute(
          builder: (_) => ChessGamePage(
            isPvP: true,
            endgame: next,
            endgameCollectionId: cid,
          ),
        ),
      );
    }
  }

  /// 残局研究模式开关：开启后棋谱与 AI 全部摘除，红黑双方改由玩家手动轮走
  /// （作废旧在途 AI 搜索与对手在途棋谱应着）；研究中局面不再在正解线上，
  /// 无法携局续挑，故关闭时确认后本题重开；终局态也允许开启，从终局继续摆弄
  Future<void> _toggleResearch() async {
    if (_egResearch) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('退出研究'),
          content: const Text('退出研究将把本题重开，回到挑战模式。继续？'),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('继续研究'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('退出研究'),
            ),
          ],
        ),
      );
      if (ok != true || !mounted) return;
      setState(() => _egResearch = false);
      _resetEndgame();
      return;
    }
    setState(() {
      _aiGeneration++; // 作废在途的 AI 接管搜索
      _egReplyGen++; // 作废在途的对手棋谱应着
      _egAwaitReply = false;
      // 正解线内 _currentTurn 恒停在先行方不随应着翻转，
      // 改按实际末手走子方反推研究方的行棋方（吃子后终点子即末手之子）
      if (_board.history.isNotEmpty) {
        final mv = _board.history.last.move;
        final mover = _board.pieces[mv.to.x][mv.to.y]?.color;
        if (mover != null) {
          _currentTurn = mover == ChessColor.red
              ? ChessColor.black
              : ChessColor.red;
        }
      }
      _egResearch = true;
      _isGameOver = false; // 关掉结算窗后也可开启：从终局/当前局继续探索
      _selectedPoint = null;
      _hintMove = null;
    });
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('研究模式：双方由你轮走，棋谱与 AI 已摘除（不记通关）'),
        duration: Duration(seconds: 2),
      ),
    );
  }

  /// 研究模式终局窗：仅报终局结果，不记通关、无“下一题”；
  /// 「重开本题」保持研究直接重摆，「退出并重开」复位挑战态；
  /// 右上角×仅关窗回棋盘（终局态保留，悔一步复活继续摆弄）
  void _showResearchResult() {
    final loserName = _currentTurn == ChessColor.red ? '红方' : '黑方';
    // 区分绝杀/困毙文案（口径同挑战：无路可走即负，被将为杀、未被将为困毙）
    final reason = _board.isKingInCheck(_currentTurn)
        ? '$loserName被绝杀，无路可走！'
        : '$loserName被困毙，无路可走！';
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        title: Stack(
          alignment: Alignment.center,
          children: [
            const Text('终局 · 研究'),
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
              reason,
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 6),
            Text(
              '研究模式不记通关',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 14, color: Colors.grey.shade700),
            ),
          ],
        ),
        actionsAlignment: MainAxisAlignment.center,
        actions: [
          TextButton(
            onPressed: () {
              Navigator.of(context).pop();
              setState(() => _egResearch = false);
              _resetEndgame();
            },
            child: const Text('退出并重开'),
          ),
          ElevatedButton(
            onPressed: () {
              Navigator.of(context).pop();
              _resetEndgame(); // 保持研究模式，重摆本题
            },
            child: const Text('重摆本题'),
          ),
        ],
      ),
    );
  }

  /// 残局悔棋：
  /// - 研究模式：同人人局逐步回退 1 手；撤回题面起点（空局）时自动退出研究、
  ///   复位挑战（棋谱游历态归零）
  /// - 正解线内（未偏离）：撤销上一台阶（玩家正解着 + 对手棋谱应着共 2 步）回到
  ///   上一个待决策点；若末着为叶节点杀着（无对手应着）则仅撤 1 步复活；
  ///   对手应着在途窗口内禁止悔棋
  /// - 已偏离（AI 接管）：按真实对局悔棋，轮到玩家时撤 2 步（AI+玩家），
  ///   回到空局则自动恢复正解模式；AI 搜索中禁止悔棋
  @override
  void _undoEndgame() {
    if (_egResearch) {
      _aiGeneration++; // 防护：若有残留 AI 搜索在途即作废
      setState(() {
        _hintMove = null;
        _isGameOver = false;
        _board.undoMove(); // 入口已保证非空局，逐步回退 1 手
        _selectedPoint = null;
        // 全程严格红黑交替自题面先行方起算：按剩余手数奇偶还原行方
        _currentTurn = _board.history.length.isEven
            ? _egPlayerColor
            : (_egPlayerColor == ChessColor.red
                  ? ChessColor.black
                  : ChessColor.red);
        if (_board.history.isEmpty) {
          _egResearch = false;
          _egOffBook = false;
          _egSteps.clear();
          _egOptions = widget.endgame!.solution;
        }
      });
      return;
    }
    if (_egOffBook) {
      if (_isAiThinking) return; // AI 搜索中不可悔
      _aiGeneration++; // 作废在途搜索结果
      setState(() {
        _hintMove = null;
        _isGameOver = false;
        final steps =
            (_currentTurn == _egPlayerColor && _board.history.length >= 2)
            ? 2
            : 1;
        for (int i = 0; i < steps; i++) {
          if (_board.history.isNotEmpty) _board.undoMove();
        }
        // 退回题面起点则恢复正解模式（变着树游历态同步复位），重新按棋谱比对
        if (_board.history.isEmpty) {
          _egOffBook = false;
          _egSteps.clear();
          _egOptions = widget.endgame!.solution;
        }
        _selectedPoint = null;
        _currentTurn = _board.history.length.isEven
            ? _egPlayerColor
            : (_egPlayerColor == ChessColor.red
                  ? ChessColor.black
                  : ChessColor.red);
      });
      return;
    }
    // 正解线内：整体回退一个台阶，还原该决策点选项集（分支回退后重选他路正解仍可用）；
    // 末着为叶节点杀着（无应着）时仅撤 1 步复活
    if (_egAwaitReply) return; // 对手应着在途，悔棋禁手
    if (_egSteps.isEmpty) return; // 已在题面起点
    final last = _egSteps.removeLast();
    setState(() {
      _hintMove = null;
      _isGameOver = false;
      _board.undoMove();
      if (last.opp != null) _board.undoMove(); // 有对手应着时再撤玩家正解着
      _egOptions = last.options;
      _selectedPoint = null;
      _currentTurn = _egPlayerColor;
    });
  }

  /// 残局重开：就地复位盘面到题面 FEN、清空变着树游历态/偏离态与选中/终局态
  @override
  void _resetEndgame() {
    _aiGeneration++; // 作废 AI 正在思考中的搜索结果
    _egReplyGen++; // 作废在途的对手棋谱应着
    setState(() {
      fillBoardFromFen(_board, widget.endgame!.fen);
      _egSteps.clear();
      _egOptions = widget.endgame!.solution;
      _egAwaitReply = false;
      _egOffBook = false;
      _selectedPoint = null;
      _hintMove = null;
      _currentTurn = _egPlayerColor;
      _isGameOver = false;
    });
  }
}
