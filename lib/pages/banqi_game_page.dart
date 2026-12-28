// 翻棋（Banqi）对战页面
// 支持人人对战、人机对战（多难度）与局域网联机对战（Host 生成布局下发，两端同盘）
// 暂不接入棋钟 / 沙盘 / 复盘 / 历史记录
// 联机 v1：仅走子·翻面同步 + 认输 + 回房间再战（悔棋/求和留后续）

import 'dart:math';

import 'package:flutter/material.dart';

import '../core/banqi_ai.dart';
import '../core/banqi_board.dart';
import '../core/chess_model.dart';
import '../services/banqi_ai_service.dart';
import '../services/lan_server_service.dart';
import '../services/sound_service.dart';
import '../widgets/banqi_board_widget.dart';
import '../widgets/chess_piece_widget.dart';
import 'lobby_page.dart';

/// 翻棋对战入口页
class BanqiGamePage extends StatefulWidget {
  /// AI 阵营（null = 人人对战 / 联机对战）
  final ChessColor? aiColor;

  /// AI 难度
  final BanqiAiDifficulty difficulty;

  /// 是否为局域网联机对战
  final bool isOnline;

  /// 联机暗布局：Host 生成、gameStart 下发的 128 元编码快照，两端从同盘起局；
  /// null = 本端自建随机布局（仅 Host 侧或本地对战）
  final List<int>? onlineLayout;

  const BanqiGamePage({
    super.key,
    this.aiColor,
    this.difficulty = BanqiAiDifficulty.medium,
    this.isOnline = false,
    this.onlineLayout,
  });

  @override
  State<BanqiGamePage> createState() => _BanqiGamePageState();
}

class _BanqiGamePageState extends State<BanqiGamePage> {
  late BanqiBoard _board;
  Point<int>? _selected;
  List<Point<int>> _legalMoves = const [];
  bool _isGameOver = false;
  bool _isAiThinking = false;

  /// 实际 AI 阵营：初始取 widget.aiColor，首次翻面定色后按翻出颜色重算。
  /// （翻棋规则：翻出黑子 → 翻棋者执黑，对手执红先走 → AI 变为红方）
  ChessColor? _actualAiColor;

  // ─── 联机模式状态（仅 widget.isOnline == true 时生效） ───
  LanServerService get _serverSvc => LanServerService.instance;
  LanClientService get _clientSvc => LanClientService.instance;
  bool _isHost = true; // 本机是否 Host（约定 Host 为先翻方 P1）
  bool _disconnected = false; // 对手已断线
  bool _backToLobby = false; // 终局回房间再战：dispose 保留长连接
  ChessColor? _p1Color; // 首翻定色后 P1（先翻方）的阵营色

  /// 本机是否为「先翻方 P1」：联机约定 Host 恒先翻
  bool get _isP1 => _isHost;

  @override
  void initState() {
    super.initState();
    SoundService.init();
    if (widget.isOnline) {
      // 联机：Host 若无外部布局则本地随机生成一份（自己与自己用同盘），
      // Guest 用 gameStart 下发的 onlineLayout；两端从同一暗布局起局
      _board = BanqiBoard.fromSnapshot(
        widget.onlineLayout ?? BanqiBoard().encodeSnapshot(),
      );
      _isHost = _serverSvc.isConnected; // 与 game_page 同源判定角色
      _actualAiColor = null; // 联机无 AI
      WidgetsBinding.instance.addPostFrameCallback((_) => _setupOnlineListeners());
      return;
    }
    _board = BanqiBoard();
    _actualAiColor = widget.aiColor;
    // AI 先手时自动走第一步
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _triggerAiMoveIfNeeded();
    });
  }

  /// 联机：注册网络回调，接管 lobby 遗留回调（防重连打到已销毁 State 崩溃）
  void _setupOnlineListeners() {
    if (_isHost) {
      _serverSvc.onMessage = _onOnlineMessage;
      _serverSvc.onDisconnected = _onOnlineDisconnected;
      _serverSvc.onConnected = _onOnlineReconnected;
    } else {
      _clientSvc.onMessage = _onOnlineMessage;
      _clientSvc.onDisconnected = _onOnlineDisconnected;
      _clientSvc.onConnected = _onOnlineReconnected;
      _clientSvc.onHandshake = (_) {};
    }
  }

  void _teardownOnlineListeners() {
    if (_isHost) {
      _serverSvc.onMessage = null;
      _serverSvc.onDisconnected = null;
      _serverSvc.onConnected = null;
    } else {
      _clientSvc.onMessage = null;
      _clientSvc.onDisconnected = null;
      _clientSvc.onConnected = null;
      _clientSvc.onHandshake = null;
    }
  }

  /// 联机：当前是否轮到我动作。未定色前 P1(Host) 先翻；定色后按我的阵营色
  bool get _isMyTurnOnline {
    if (!_board.colorAssigned) return _isP1;
    final myColor = _p1Color == null
        ? null
        : (_isP1 ? _p1Color : _opposite(_p1Color!));
    return myColor != null && _board.currentTurn == myColor;
  }

  static ChessColor _opposite(ChessColor c) =>
      c == ChessColor.red ? ChessColor.black : ChessColor.red;

  /// 首翻定色：若本步触发定色，记录 P1 阵营色（翻出子颜色即先翻方颜色）
  void _captureP1ColorIfAssigned() {
    if (_board.history.isNotEmpty &&
        _board.history.last.wasColorAssignment) {
      _p1Color = _board.history.last.movedPiece.color;
    }
  }

  @override
  void dispose() {
    // 联机非回房间再战：拆回调并断开连接；回房间则保留长连接交回 lobby_page 接管
    if (widget.isOnline) {
      _teardownOnlineListeners();
      if (!_backToLobby) {
        _serverSvc.stop();
        _clientSvc.disconnect();
      }
    }
    super.dispose();
  }

  /// 是否为 AI 模式
  bool get _isAiMode => widget.aiColor != null;

  /// AI 是否该走棋（使用动态 _actualAiColor 而非静态 widget.aiColor）
  /// 未定色时，若 AI 颜色与 currentTurn 一致则 AI 应先翻（用户选了"后手"）
  bool get _isAiTurn {
    if (!_isAiMode || _isGameOver) return false;
    if (!_board.colorAssigned) {
      // 首翻前：currentTurn 固定 red，widget.aiColor==red 时 AI 先翻
      return _actualAiColor == _board.currentTurn;
    }
    return _board.currentTurn == _actualAiColor;
  }

  // ─── 交互 ───

  /// 棋盘单击处理：未选中 → 翻面或选中己方；已选中 → 走/吃/换选/取消
  ///
  /// 翻面优先：未选中时点击暗子直接翻面（一步回合即交棒）；
  /// 已选中时点击非相邻暗子仅取消选中，避免误触翻面。
  void _onTap(Point<int> cell) {
    if (_isGameOver || _isAiThinking) return; // AI 思考中禁止交互
    // 联机：断线或非本方回合禁止操作（回合归属由 _isMyTurnOnline 裁定）
    if (widget.isOnline && (_disconnected || !_isMyTurnOnline)) return;
    // 未定色时若轮到 AI 先翻，屏蔽人类操作
    if (!_board.colorAssigned && _isAiTurn) return;
    final r = cell.x, c = cell.y;
    final piece = _board.grid[r][c];

    if (_selected != null) {
      final sr = _selected!.x, sc = _selected!.y;

      // 1. 点击已选子 → 取消
      if (sr == r && sc == c) {
        _clearSelection();
        return;
      }

      // 2. 点击合法目标 → 走子/吃子（含翻吃）
      if (_legalMoves.contains(cell)) {
        final ok = _board.makeMove(sr, sc, r, c);
        if (!ok) {
          // 仅可能发生在“目标已翻明且同色或等级不够”等预测防御，
          // 而这类目标本来就不会进入 legalMoves；保留安全分支
          _clearSelection();
          return;
        }
        final rec = _board.history.last;
        final hadRemoval =
            rec.isCapture || rec.isAttackerLost || rec.isMutualDestruction;
        setState(_clearSelection);
        if (hadRemoval) {
          SoundService.playCapture();
        } else {
          // 普通移动或同色翻吃（同色翻吃也归为“翻面”动作）
          SoundService.playMove();
        }
        _checkGameOver();
        // 联机：本步为有效动作即广播给对手（含致终局那手，与标准局一致）
        if (widget.isOnline && !_disconnected) {
          _sendOnlineAction(from: Point(sr, sc), to: Point(r, c), reveal: false);
        }
        _triggerAiMoveIfNeeded(); // 玩家走完后检查是否需要 AI 走棋
        return;
      }

      // 3. 点击己方另一已翻面子 → 切换选中
      if (piece != null &&
          piece.revealed &&
          piece.color == _board.currentTurn) {
        setState(() {
          _selected = cell;
          _legalMoves = _board.getLegalMoves(r, c);
        });
        return;
      }

      // 4. 其他（含点击非相邻暗子、空点、对手明子） → 取消选中
      _clearSelection();
      return;
    }

    // —— 未选中状态 ——

    // 5. 点击暗子 → 翻面（动作即结束本步）
    if (piece != null && !piece.revealed) {
      final ok = _board.revealPiece(r, c);
      if (!ok) return;
      // 首次定色：翻出的颜色决定玩家阵营，AI 阵营随之确定
      if (_board.history.last.wasColorAssignment) {
        _actualAiColor = _board.currentTurn; // 交棒后 currentTurn 即 AI 方
        if (widget.isOnline) _captureP1ColorIfAssigned();
      }
      setState(() {});
      SoundService.playMove();
      _checkGameOver();
      // 联机：翻面也是一个动作，广播给对手
      if (widget.isOnline && !_disconnected) {
        _sendOnlineAction(from: Point(r, c), to: Point(r, c), reveal: true);
      }
      _triggerAiMoveIfNeeded(); // 玩家翻棋后检查是否需要 AI 走棋
      return;
    }

    // 6. 点击己方明子 → 选中并显示走法
    if (piece != null &&
        piece.revealed &&
        piece.color == _board.currentTurn) {
      setState(() {
        _selected = cell;
        _legalMoves = _board.getLegalMoves(r, c);
      });
      return;
    }
  }

  void _clearSelection() {
    setState(() {
      _selected = null;
      _legalMoves = const [];
    });
  }

  void _undo() {
    if (_board.history.isEmpty || _isAiThinking) return;
    // AI 模式下一次悔棋两步（悔掉 AI + 悔掉玩家）
    if (_isAiMode && _board.history.length >= 2) {
      _board.undoMove(); // 悔掉 AI 的
      _board.undoMove(); // 悔掉玩家的
    } else {
      _board.undoMove();
    }
    // 若悔回到未定色状态，恢复初始 aiColor
    if (!_board.colorAssigned) {
      _actualAiColor = widget.aiColor;
    }
    setState(() {
      _selected = null;
      _legalMoves = const [];
      _isGameOver = false;
    });
    // 悔棋后若轮到 AI（后手悔回初始态、或“先手”悔到奇数步后需 AI 重走）
    // 同步尝试 + postFrame 保底，确保 AI 一定触发
    _triggerAiMoveIfNeeded();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_isAiThinking) _triggerAiMoveIfNeeded();
    });
  }

  void _reset() {
    setState(() {
      _board = BanqiBoard();
      _selected = null;
      _legalMoves = const [];
      _isGameOver = false;
      _isAiThinking = false;
      _actualAiColor = widget.aiColor;
    });
    // AI 先手时自动走第一步
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _triggerAiMoveIfNeeded();
    });
  }

  void _checkGameOver() {
    if (!_board.isGameOver()) return;
    final winner = _board.getWinner();
    final reason = _board.getGameEndReason();
    setState(() => _isGameOver = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _showResultDialog(winner, reason);
    });
  }

  // ─── 联机：动作同步 ───

  // 动作编解码使用 core 层 [encodeBanqiAction]/[decodeBanqiAction]（可直接单测）

  void _sendOnlineAction({
    required Point<int> from,
    required Point<int> to,
    required bool reveal,
  }) {
    final code = encodeBanqiAction(from, to, reveal);
    if (_isHost) {
      _serverSvc.sendMove(code);
    } else {
      _clientSvc.sendMove(code);
    }
  }

  /// 收到对手消息：走子/翻面 + 认输（联机 v1 不含悔棋/求和）
  void _onOnlineMessage(LanMessage msg) {
    if (!mounted) return;
    switch (msg.type) {
      case LanMsgType.move:
        _applyOpponentAction(msg.payload['iccs'] as String? ?? '');
        break;
      case LanMsgType.resign:
        _onOpponentResign();
        break;
      default:
        break; // 其余类型翻棋局忽略
    }
  }

  /// 应用对手动作：先校验是否轮到对方，再走子/翻面；非法/越序静默丢弃
  void _applyOpponentAction(String code) {
    if (_isGameOver || _disconnected) return;
    // 回合守卫：未定色时只有 P1 能先翻；定色后必须轮到对方
    if (_isMyTurnOnline) {
      debugPrint('Banqi online: unexpected action while my turn, ignored');
      return;
    }
    final decoded = decodeBanqiAction(code);
    if (decoded == null) {
      debugPrint('Banqi online: malformed action "$code"');
      return;
    }
    final from = decoded.$1, to = decoded.$2, reveal = decoded.$3;
    final ok = reveal
        ? _board.revealPiece(from.x, from.y)
        : _board.makeMove(from.x, from.y, to.x, to.y);
    if (!ok) {
      debugPrint('Banqi online: illegal opponent action $code, ignored');
      return;
    }
    final rec = _board.history.last;
    if (rec.wasColorAssignment) _captureP1ColorIfAssigned();
    final hadRemoval =
        rec.isCapture || rec.isAttackerLost || rec.isMutualDestruction;
    setState(() {
      _selected = null;
      _legalMoves = const [];
    });
    if (hadRemoval) {
      SoundService.playCapture();
    } else {
      SoundService.playMove();
    }
    _checkGameOver();
  }

  /// 对手认输：本机胜
  void _onOpponentResign() {
    if (_isGameOver) return;
    final me = _isP1
        ? (_p1Color ?? ChessColor.red)
        : (_p1Color == null ? null : _opposite(_p1Color!));
    final winner = me ?? _opposite(_board.currentTurn);
    setState(() => _isGameOver = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _showResultDialog(winner, '对手认输！');
    });
  }

  /// 本机认输：发信号 + 本机判负
  void _resignOnline() {
    if (_isGameOver || _disconnected) return;
    if (_isHost) {
      _serverSvc.sendResign();
    } else {
      _clientSvc.sendResign();
    }
    final myColor = _p1Color == null
        ? (_isP1 ? ChessColor.red : ChessColor.black)
        : (_isP1 ? _p1Color! : _opposite(_p1Color!));
    final winner = _opposite(myColor);
    setState(() => _isGameOver = true);
    _showResultDialog(winner, '你已认输！');
  }

  /// 断线：叠遮罩并禁止交互（重连由 LanClientService 自动退避尝试）
  void _onOnlineDisconnected() {
    if (!mounted) return;
    setState(() => _disconnected = true);
  }

  /// 重连成功：清除断线态恢复对局（翻棋 v1 不做全量重同步，
  /// 断线期间若有动作漏发可能导致盘面分叉，建议回房间再战）
  void _onOnlineReconnected() {
    if (!mounted) return;
    setState(() => _disconnected = false);
  }

  /// 终局回房间再战：保留长连接，用 LobbyPage 替换本页
  void _backToLobbyAndRematch() {
    _backToLobby = true;
    Navigator.of(context).pushReplacement(
      MaterialPageRoute(builder: (_) => const LobbyPage()),
    );
  }

  // ─── AI 走棋 ───

  /// 检查是否需要 AI 走棋，如果是则触发
  void _triggerAiMoveIfNeeded() {
    if (!_isAiTurn || _isGameOver || _isAiThinking) return;
    _executeAiMove();
  }

  /// 执行 AI 走棋
  Future<void> _executeAiMove() async {
    if (!_isAiTurn || _isGameOver) return;
    setState(() => _isAiThinking = true);

    final aiColor = _actualAiColor!;
    final action = await thinkBanqiAiMove(
      _board,
      aiColor,
      difficulty: widget.difficulty,
    );

    if (!mounted) return;

    setState(() => _isAiThinking = false);

    if (action == null) return;

    // 执行 AI 动作
    bool ok;
    bool wasCapture = false;
    if (action.isReveal) {
      ok = _board.revealPiece(action.to.x, action.to.y);
      // AI 首翻定色：翻出的颜色即 AI 阵营
      if (ok && _board.history.last.wasColorAssignment) {
        _actualAiColor = _board.history.last.movedPiece.color;
      }
    } else {
      ok = _board.makeMove(action.from.x, action.from.y, action.to.x, action.to.y);
      if (ok) {
        final rec = _board.history.last;
        wasCapture = rec.isCapture || rec.isAttackerLost || rec.isMutualDestruction;
      }
    }

    if (!ok) {
      // AI 动作执行失败（极罕见，如盘面状态与快照不一致）：延迟重试
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _triggerAiMoveIfNeeded();
      });
      return;
    }

    setState(() {});
    if (wasCapture) {
      SoundService.playCapture();
    } else {
      SoundService.playMove();
    }
    _checkGameOver();
  }

  void _showResultDialog(ChessColor? winner, String reason) {
    final String title;
    final Color titleColor;
    if (winner == null) {
      title = '和棋！';
      titleColor = Colors.brown.shade800;
    } else if (widget.isOnline) {
      // 联机以我方视角呈现胜负（双方盘面颜色一致，仅文案换口吻）
      final myColor = _p1Color == null
          ? (_isP1 ? ChessColor.red : ChessColor.black)
          : (_isP1 ? _p1Color! : _opposite(_p1Color!));
      if (winner == myColor) {
        title = '你赢了！';
        titleColor = Colors.green.shade800;
      } else {
        title = '你输了';
        titleColor = Colors.red.shade900;
      }
    } else {
      title = winner == ChessColor.red ? '红方胜利！' : '黑方胜利！';
      titleColor = winner == ChessColor.red
          ? Colors.red.shade900
          : Colors.black87;
    }
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: Text(
          title,
          textAlign: TextAlign.center,
          style: TextStyle(color: titleColor, fontWeight: FontWeight.bold),
        ),
        content: Text(
          reason,
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 14, color: Colors.grey.shade700),
        ),
        actionsAlignment: MainAxisAlignment.center,
        actions: [
          if (widget.isOnline && _disconnected)
            TextButton(
              onPressed: () {
                Navigator.of(ctx).pop();
                _backToLobbyAndRematch();
              },
              child: const Text('回房间'),
            ),
          ElevatedButton(
            onPressed: () {
              Navigator.of(ctx).pop();
              if (widget.isOnline) {
                _backToLobbyAndRematch();
              } else {
                _reset();
              }
            },
            child: Text(widget.isOnline ? '回房间再战' : '再来一局'),
          ),
        ],
      ),
    );
  }

  // ─── 渲染 ───

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFFF5E6C8),
      appBar: AppBar(
        title: Text(widget.isOnline
            ? '翻棋联机'
            : (_isAiMode ? '翻棋人机 · ${_difficultyLabel()}' : '翻棋对战')),
        backgroundColor: Colors.purple.shade700,
        foregroundColor: Colors.white,
        elevation: 0,
      ),
      body: SafeArea(
        child: Column(
          children: [
            _buildStatusStrip(),
            Expanded(child: _buildBoardArea()),
            _buildEatenPiecesRow(),
            _buildActionBar(),
          ],
        ),
      ),
    );
  }

  /// 顶部回合 / 定色状态条
  Widget _buildStatusStrip() {
    final assigned = _board.colorAssigned;
    final turnColor = _board.currentTurn;
    final isAiTurnNow = _isAiTurn && _isAiThinking;
    final String text;
    if (widget.isOnline) {
      // 联机：按回合归属提示“轮到你 / 等待对手”（断线优先显示）
      if (_disconnected) {
        text = '对手已断线，等待重连…';
      } else if (!assigned) {
        text = _isP1
            ? '你先翻定色（翻到哪色即执哪色）'
            : '等待对手先翻定色…';
      } else {
        text = _isMyTurnOnline ? '轮到你行动' : '等待对手行动…';
      }
    } else if (!assigned) {
      final aiFirst = _isAiMode && _actualAiColor == _board.currentTurn;
      text = aiFirst
          ? 'AI 先翻定色中…'
          : '请翻棋定色 · 先翻定阵营（翻到哪色即执哪色）';
    } else if (isAiTurnNow) {
      text = 'AI 思考中…';
    } else {
      final who = turnColor == ChessColor.red ? '红方' : '黑方';
      final suffix = (_isAiMode && turnColor == _actualAiColor) ? '（AI）' : '';
      text = '轮到 $who$suffix';
    }
    final color = !assigned
        ? Colors.brown.shade800
        : (turnColor == ChessColor.red ? Colors.red.shade900 : Colors.black);
    final icon = !assigned
        ? Icons.help_outline
        : (isAiTurnNow
              ? Icons.psychology
              : (turnColor == ChessColor.red
                  ? Icons.circle
                  : Icons.circle_outlined));

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      color: Colors.brown.shade50,
      child: Row(
        children: [
          Icon(icon, size: 18, color: color),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.bold,
                color: color,
              ),
            ),
          ),
          if (_isGameOver)
            Text(
              '游戏结束',
              style: TextStyle(
                fontSize: 13,
                color: Colors.grey.shade700,
                fontStyle: FontStyle.italic,
              ),
            ),
          if (isAiTurnNow)
            const SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
        ],
      ),
    );
  }

  String _difficultyLabel() {
    switch (widget.difficulty) {
      case BanqiAiDifficulty.easy:
        return '简单';
      case BanqiAiDifficulty.medium:
        return '中等';
      case BanqiAiDifficulty.hard:
        return '困难';
    }
  }

  /// 棋盘区域：保持 8.8:5.4 宽高比并居中；联机断线时叠全遮罩禁止交互
  Widget _buildBoardArea() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: AspectRatio(
          aspectRatio: 8.8 / 5.4,
          child: Stack(
            fit: StackFit.expand,
            children: [
              BanqiBoardWidget(
                board: _board,
                selectedPoint: _selected,
                legalMoves: _legalMoves,
                onTap: _onTap,
              ),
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
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                          const SizedBox(height: 6),
                          Text(
                            '等待重连中（60秒超时）',
                            style: TextStyle(
                              fontSize: 14,
                              color: Colors.white70,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  /// 已吃子展示行：左右各一栏（红被吃 / 黑被吃）
  Widget _buildEatenPiecesRow() {
    const miniRadius = 12.0;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: Colors.brown.shade50.withValues(alpha: 0.6),
        border: Border(top: BorderSide(color: Colors.brown.shade200)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: _buildEatenPile(
              '红被吃',
              _board.eatenRed,
              miniRadius,
              Colors.red.shade700,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: _buildEatenPile(
              '黑被吃',
              _board.eatenBlack,
              miniRadius,
              Colors.black87,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildEatenPile(
    String label,
    List<ChessPiece> pieces,
    double radius,
    Color color,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '$label ${pieces.length}',
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.bold,
            color: color,
          ),
        ),
        const SizedBox(height: 4),
        SizedBox(
          height: radius * 2 + 4,
          child: pieces.isEmpty
              ? Text(
                  '—',
                  style: TextStyle(color: Colors.grey.shade500, fontSize: 12),
                )
              : SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      for (final p in pieces)
                        Padding(
                          padding: const EdgeInsets.only(right: 4),
                          child: ChessPieceMini(piece: p, radius: radius),
                        ),
                    ],
                  ),
                ),
        ),
      ],
    );
  }

  Widget _buildActionBar() {
    // 联机 v1：无悔棋/重开，仅保留认输（终局后由弹窗走回房间再战）
    if (widget.isOnline) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            OutlinedButton.icon(
              onPressed: (_isGameOver || _disconnected) ? null : _resignOnline,
              icon: const Icon(Icons.flag),
              label: const Text('认输'),
              style: OutlinedButton.styleFrom(
                foregroundColor: Colors.red.shade700,
                side: BorderSide(color: Colors.red.shade300),
              ),
            ),
          ],
        ),
      );
    }
    final canUndo = _board.history.isNotEmpty && !_isAiThinking;
    final canReset = !_isAiThinking;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
        children: [
          OutlinedButton.icon(
            onPressed: canUndo ? _undo : null,
            icon: const Icon(Icons.undo),
            label: const Text('悔棋'),
            style: OutlinedButton.styleFrom(
              foregroundColor: Colors.brown.shade800,
              side: BorderSide(color: Colors.brown.shade400),
            ),
          ),
          ElevatedButton.icon(
            onPressed: canReset ? _reset : null,
            icon: const Icon(Icons.refresh),
            label: const Text('重开'),
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.purple.shade700,
              foregroundColor: Colors.white,
            ),
          ),
        ],
      ),
    );
  }
}
