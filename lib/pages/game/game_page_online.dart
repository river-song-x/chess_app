// 对局页局域网联机职责分片（game_page.dart 的 part 文件）
// 承载：网络回调注册/清理、着法与全量状态收发、悔棋/求和/认输消息流转、
// 断线重连同步（仅 widget.isOnline == true 时生效）
part of '../game_page.dart';

/// 联机 mixin：局域网 P2P 消息收发与两端状态同步
// 基类为库私有拆分基类，不对外暴露
// ignore: library_private_types_in_public_api
mixin GameOnlineMixin on _ChessGamePageBase {
  bool _isHost = true; // 本机是否为 Host（发起方）
  @override
  bool _waitingOpponentMove = false; // 等待对手落子（禁用棋盘交互）
  @override
  bool _undoRequested = false; // 已发出悔棋请求，等待对手回复
  @override
  bool _opponentUndoPending = false; // 对手请求悔棋，等待本机确认
  @override
  bool _disconnected = false; // 对手已断线
  LanServerService get _serverSvc => LanServerService.instance;
  LanClientService get _clientSvc => LanClientService.instance;

  /// 注册网络回调（在 initState 中调用）
  void _setupOnlineListeners() {
    // 确定本机角色：由 lobby_page 通过全局服务状态判断
    _isHost = _serverSvc.isConnected;
    // 注册消息回调
    if (_isHost) {
      _serverSvc.onMessage = _onOnlineMessage;
      _serverSvc.onDisconnected = _onOnlineDisconnected;
      // 接管连接建立回调：跳转前挂在 lobby_page 的 onConnected 指向已销毁的
      // State，断线重连时触发即崩溃，必须在此改绑对局页自身
      _serverSvc.onConnected = _onOnlineReconnected;
    } else {
      _clientSvc.onMessage = _onOnlineMessage;
      _clientSvc.onDisconnected = _onOnlineDisconnected;
      _clientSvc.onConnected = _onOnlineReconnected;
      // 接管握手回调：重连时 Host 会再发一次 handshake，避免打到已销毁的 lobby
      _clientSvc.onHandshake = (_) {};
    }
    // 联机模式等待对手先手（如果当前不是自己的轮次）
    if (_currentTurn != widget.humanColor) {
      _waitingOpponentMove = true;
    }
  }

  /// 清理网络回调（在 dispose 中调用）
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

  /// 向网络发送一步着法
  void _sendOnlineMove(int fromRow, int fromCol, int toRow, int toCol) {
    final iccs = moveToIccs(
      Move(from: Point<int>(fromRow, fromCol), to: Point<int>(toRow, toCol)),
    );
    if (_isHost) {
      _serverSvc.sendMove(iccs);
    } else {
      _clientSvc.sendMove(iccs);
    }
    _waitingOpponentMove = true;
  }

  /// 断线重连成功：Host 作为盘面权威，立即向对方全量同步当前状态；
  /// Guest 侧不主动发（重连后由 _clientSvc.onConnected 触发本函数但 _isHost=false，
  /// 直接返回），等 Host 的 stateSync 到达后在 _applyStateSync 中复位断线态
  void _onOnlineReconnected() {
    if (!mounted) return;
    if (_isHost) {
      _broadcastStateSync();
    }
  }

  /// 组装并广播全量状态（发送方为盘面权威）：开局快照 + 完整着法序列 + 棋钟 + 行方
  void _broadcastStateSync() {
    final flat = <int>[];
    for (final rec in _board.history) {
      final m = rec.move;
      flat.addAll([m.from.x, m.from.y, m.to.x, m.to.y]);
    }
    if (_isHost) {
      _serverSvc.sendStateSync(
        layout: _initialPieceData,
        moves: flat,
        redMs: _matchRemMsRed,
        blackMs: _matchRemMsBlack,
        stepMs: _stepRemMs,
        redTurn: _currentTurn == ChessColor.red,
      );
    } else {
      _clientSvc.sendStateSync(
        layout: _initialPieceData,
        moves: flat,
        redMs: _matchRemMsRed,
        blackMs: _matchRemMsBlack,
        stepMs: _stepRemMs,
        redTurn: _currentTurn == ChessColor.red,
      );
    }
  }

  /// 收到对方全量同步：以发送方为权威重建盘面与棋钟，并解除断线/等待/悔棋锁。
  /// 版本不符或载荷残缺时忽略（保持本机态），避免按错误数据起盘
  void _applyStateSync(Map<String, dynamic> payload) {
    final proto = (payload['protocol'] as num?)?.toInt() ?? 0;
    final layout = (payload['layout'] as List?)?.cast<int>();
    final moves = (payload['moves'] as List?)?.cast<int>();
    if (proto != LanServerService.kProtocolVersion ||
        layout == null ||
        layout.length != 360 ||
        moves == null ||
        moves.length % 4 != 0) {
      debugPrint('Online: stateSync rejected (proto=$proto)');
      return;
    }
    // 从开局快照重建，逐步 makeMove 复原全程（吃子区/翻面/长将键历史随
    // makeMove 同步重建，与 _resumeFromRecord 同源）
    final rebuilt = ChessBoard.fromSnapshot(
      mode: _board.mode,
      pieceData: layout,
      recentMoveData: const [-1, -1, -1, -1, -1, -1, -1, -1],
      positionKeys: const [],
    );
    for (int i = 0; i + 3 < moves.length; i += 4) {
      rebuilt.makeMove(moves[i], moves[i + 1], moves[i + 2], moves[i + 3]);
    }
    setState(() {
      _board = rebuilt;
      _initialPieceData = List<int>.from(layout);
      _currentTurn = payload['redTurn'] == true
          ? ChessColor.red
          : ChessColor.black;
      _waitingOpponentMove = _currentTurn != widget.humanColor;
      _disconnected = false;
      _undoRequested = false;
      _opponentUndoPending = false;
      _hintMove = null;
      _selectedPoint = null;
      _isGameOver = false;
      if (_clockOn) {
        _matchRemMsRed =
            (payload['redMs'] as num?)?.toInt() ?? _matchRemMsRed;
        _matchRemMsBlack =
            (payload['blackMs'] as num?)?.toInt() ?? _matchRemMsBlack;
        _reanchorClock(); // 内含读数发布：同步后的棋钟读数即时上屏
        _stepRemMs = (payload['stepMs'] as num?)?.toInt() ?? _stepRemMs;
        _publishClockDisplay(); // 单步剩余按权威侧覆写后再发布一次
        _startTicker();
      }
    });
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('已与对手同步局面')),
    );
  }

  /// 收到网络消息的统一处理入口
  void _onOnlineMessage(LanMessage msg) {
    if (!mounted) return;
    switch (msg.type) {
      case LanMsgType.move:
        _applyOpponentMove(msg.payload['iccs'] as String? ?? '');
        break;
      case LanMsgType.resign:
        _onOpponentResign();
        break;
      case LanMsgType.drawOffer:
        _onOpponentDrawOffer();
        break;
      case LanMsgType.drawAccept:
        _showDrawDialog(reason: '对手接受求和');
        break;
      case LanMsgType.drawReject:
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('对手拒绝和棋')),
        );
        break;
      case LanMsgType.undoRequest:
        _onOpponentUndoRequest(msg.payload['plyCount'] as int? ?? 1);
        break;
      case LanMsgType.undoAccept:
        _onUndoAccepted();
        break;
      case LanMsgType.undoReject:
        _onUndoRejected();
        break;
      case LanMsgType.stateSync:
        _applyStateSync(msg.payload);
        break;
      case LanMsgType.error:
        final reason = msg.payload['reason'] as String? ?? '未知错误';
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('网络错误：$reason'), backgroundColor: Colors.red.shade700),
        );
        break;
      default:
        break;
    }
  }

  /// 应用对手的着法（从网络接收）
  void _applyOpponentMove(String iccs) {
    if (iccs.length != 4) return;
    try {
      final move = iccsToMove(iccs);
      final fr = move.from.x, fc = move.from.y;
      final tr = move.to.x, tc = move.to.y;
      // 服务端校验：着法必须合法
      if (!_board.isValidMove(fr, fc, tr, tc)) {
        debugPrint('Online: illegal opponent move $iccs, ignored');
        return;
      }
      setState(() {
        _board.makeMove(fr, fc, tr, tc);
        _currentTurn = _currentTurn == ChessColor.red
            ? ChessColor.black
            : ChessColor.red;
        _waitingOpponentMove = false;
        _reanchorClock();
        _checkGameOver();
        _afterMove();
      });
    } catch (e) {
      debugPrint('Online: failed to parse move "$iccs": $e');
    }
  }

  /// 对手认输
  void _onOpponentResign() {
    if (_isGameOver) return;
    final winner = widget.humanColor;
    _showWinnerDialog(winner, reason: '对手认输！');
  }

  /// 收到对手求和，弹窗让本机玩家决定
  void _onOpponentDrawOffer() {
    if (_isGameOver) return;
    showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('对手求和'),
        content: const Text('对方提议和棋，是否同意？'),
        actions: [
          TextButton(
            onPressed: () {
              Navigator.of(ctx).pop(false);
              if (_isHost) {
                _serverSvc.sendDrawReject();
              } else {
                _clientSvc.sendDrawReject();
              }
            },
            child: const Text('拒绝'),
          ),
          FilledButton(
            onPressed: () {
              Navigator.of(ctx).pop(true);
              if (_isHost) {
                _serverSvc.sendDrawAccept();
              } else {
                _clientSvc.sendDrawAccept();
              }
              _showDrawDialog(reason: '双方同意和棋');
            },
            child: const Text('同意和棋'),
          ),
        ],
      ),
    );
  }

  /// 收到对手悔棋请求，弹窗让本机玩家决定（终局态也可同意——悔棋复活）
  void _onOpponentUndoRequest(int plyCount) {
    if (_disconnected || _opponentUndoPending) return;
    _opponentUndoPending = true;
    showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('对手请求悔棋'),
        content: Text('对方希望悔回 $plyCount 步，是否同意？'),
        actions: [
          TextButton(
            onPressed: () {
              Navigator.of(ctx).pop(false);
              _opponentUndoPending = false;
              if (_isHost) {
                _serverSvc.sendUndoReject();
              } else {
                _clientSvc.sendUndoReject();
              }
            },
            child: const Text('拒绝'),
          ),
          FilledButton(
            onPressed: () {
              Navigator.of(ctx).pop(true);
              _opponentUndoPending = false;
              if (_isHost) {
                _serverSvc.sendUndoAccept();
              } else {
                _clientSvc.sendUndoAccept();
              }
              // 执行悔棋
              _doOnlineUndo(plyCount);
            },
            child: const Text('同意悔棋'),
          ),
        ],
      ),
    );
  }

  /// 联机模式悔棋：发送悔棋请求给对手，等待确认
  void _requestOnlineUndo() {
    // 终局态也可发起：与本地人人一致，同意后悔回最后一手复活本局
    if (_undoRequested) return;
    setState(() => _undoRequested = true);
    if (_isHost) {
      _serverSvc.sendUndoRequest();
    } else {
      _clientSvc.sendUndoRequest();
    }
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('悔棋请求已发送，等待对手确认...')),
    );
  }

  /// 对手同意悔棋
  void _onUndoAccepted() {
    if (!mounted) return;
    setState(() => _undoRequested = false);
    // 与本地人人对战一致：恒回退 1 个半着（撤回盘面最后一手）
    _doOnlineUndo(1);
    // 悔棋竞态兜底：发起方以本机终态为准广播全量同步，校正双方盘面
    // （若对手在请求在途时恰好落子，其本地回退会与本机差一手，此处拉齐）
    _broadcastStateSync();
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('对手同意悔棋')),
    );
  }

  /// 对手拒绝悔棋
  void _onUndoRejected() {
    if (!mounted) return;
    setState(() => _undoRequested = false);
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('对手拒绝悔棋')),
    );
  }

  /// 执行联机悔棋（回退 [plyCount] 步，现行语义恒 1 步）；
  /// 终局态一并复活：清胜负标记、重续棋钟、退出等待（行方由手数奇偶推回）
  void _doOnlineUndo(int plyCount) {
    setState(() {
      _hintMove = null;
      _selectedPoint = null;
      for (int i = 0; i < plyCount && _board.history.isNotEmpty; i++) {
        _board.undoMove();
      }
      // 行方按剩余手数奇偶还原（红恒先手）
      _currentTurn = _board.history.length.isEven
          ? ChessColor.red
          : ChessColor.black;
      // 悔棋后如果轮到自己，取消等待状态
      _waitingOpponentMove = _currentTurn != widget.humanColor;
      _isGameOver = false;
      _reanchorClock();
      if (_clockOn) _startTicker();
    });
  }

  /// 对手断线
  void _onOnlineDisconnected() {
    if (!mounted) return;
    setState(() => _disconnected = true);
    _stopClock();
  }

  /// 联机模式发送认输
  void _sendOnlineResign() {
    if (_isHost) {
      _serverSvc.sendResign();
    } else {
      _clientSvc.sendResign();
    }
  }

  /// 联机模式发送求和
  void _sendOnlineDrawOffer() {
    if (_isHost) {
      _serverSvc.sendDrawOffer();
    } else {
      _clientSvc.sendDrawOffer();
    }
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('求和请求已发送')),
    );
  }

  // —— 测试专用接缝（生产代码不调用）——

  /// 应用对方全量同步（重连校正），走真实 [_applyStateSync]（含协议/载荷校验）
  @visibleForTesting
  void debugApplyStateSync(Map<String, dynamic> payload) =>
      _applyStateSync(payload);

  /// 当前对手是否已断线（stateSync 到达后应被复位）
  @visibleForTesting
  bool get debugDisconnected => _disconnected;
}
