// 翻棋（Banqi）棋盘逻辑
// 4行×8列=32格，32子全暗随机摆放；翻面定色、等级吃子、同级互毁
// 纯数据层，不 import Flutter，不依赖 ChessBoard

import 'dart:math';

import 'chess_model.dart';

/// 翻棋吃子等级映射：king=7 > advisor=6 > elephant=5 > rook=4 > knight=3 > cannon=2 > pawn=1
/// 兵(1)可吃将(7)（循环），大吃小、同级互毁
int banqiPieceRank(ChessType type) {
  switch (type) {
    case ChessType.king:
      return 7;
    case ChessType.advisor:
      return 6;
    case ChessType.elephant:
      return 5;
    case ChessType.rook:
      return 4;
    case ChessType.knight:
      return 3;
    case ChessType.cannon:
      return 2;
    case ChessType.pawn:
      return 1;
  }
}

/// 攻击方 [atkType] 能否吃掉防御方 [defType]（同级=互毁也算 true）
/// 吃子链：将>士>象>车>马>炮>兵>将，末位回环。
/// 兵吃将是循环规则唯一例外，**将不能反向吃兵**；
/// 其余情形按线性等级判定（大吃小、同级互毁）。
bool banqiCanCapture(ChessType atkType, ChessType defType) {
  // 兵吃将（循环）
  if (atkType == ChessType.pawn && defType == ChessType.king) return true;
  // 将不能吃兵（循环方向仅兵→将，反向不成立）
  if (atkType == ChessType.king && defType == ChessType.pawn) return false;
  return banqiPieceRank(atkType) >= banqiPieceRank(defType);
}

/// 联机动作编码（复用 move 消息的 iccs 字符串字段，翻棋坐标 r∈0-3、c∈0-7 均个位数字）：
/// - 翻面：`"F{r}{c}"`（长 3）
/// - 走/吃：`"M{fr}{fc}{tr}{tc}"`（长 5）
String encodeBanqiAction(Point<int> from, Point<int> to, bool reveal) =>
    reveal ? 'F${from.x}${from.y}' : 'M${from.x}${from.y}${to.x}${to.y}';

/// 解码联机动作串为 (from, to, isReveal)；格式非法返回 null。
/// 翻面时 from == to。
(Point<int>, Point<int>, bool)? decodeBanqiAction(String code) {
  if (code.isEmpty) return null;
  final digits = code.substring(1);
  if (code[0] == 'F' && digits.length == 2) {
    final r = int.tryParse(digits[0]), c = int.tryParse(digits[1]);
    if (r == null || c == null) return null;
    final p = Point(r, c);
    return (p, p, true);
  }
  if (code[0] == 'M' && digits.length == 4) {
    final fr = int.tryParse(digits[0]),
        fc = int.tryParse(digits[1]),
        tr = int.tryParse(digits[2]),
        tc = int.tryParse(digits[3]);
    if (fr == null || fc == null || tr == null || tc == null) return null;
    return (Point(fr, fc), Point(tr, tc), false);
  }
  return null;
}

/// 吃子结果枚举
enum BanqiCaptureResult {
  /// 不合法（等级不够）
  invalid,

  /// 空地，纯移动
  moveToEmpty,

  /// 标准吃子（攻击方存活）
  normalCapture,

  /// 同级互毁（双方都移除）
  mutualDestruction,
}

/// 翻棋单步记录，支持悔棋还原
class BanqiMoveRecord {
  final Point<int> from;
  final Point<int> to;
  final ChessPiece movedPiece; // 走动的子（引用，实例全程不变）

  /// 被吃/被翻的目标子（引用）：
  /// - 翻面动作：movedPiece == capturedPiece，仅翻面
  /// - 普通吃子：capturedPiece 是被害者，加入 eaten 列表
  /// - 同级互毁：capturedPiece 也被移除，与 movedPiece 同时加入 eaten 列表
  /// - 纯移动到空格：capturedPiece == null
  final ChessPiece? capturedPiece;
  final bool wasCapturedRevealed; // 目标子被吃/翻之前的 revealed
  final bool isReveal; // 翻面（from==to）
  final bool isCapture; // 吃子（含互毁）
  final bool isMutualDestruction; // 同级互毁
  /// 明→暗翻吃时“攻击方阵亡”：翻开后敌方子等级更高，
  /// 攻击方直接阵亡入被吃列表，防御方留在原位且翻明。
  final bool isAttackerLost;
  /// 明→暗翻吃时“同色翻面”：翻开后为己方子，攻击方原地不动，
  /// 仅防御方翻明；不判非法，不产生吃子。
  final bool isSameColorFlip;
  final bool wasColorAssignment; // 本步是否触发了首次定色

  BanqiMoveRecord({
    required this.from,
    required this.to,
    required this.movedPiece,
    this.capturedPiece,
    this.wasCapturedRevealed = false,
    this.isReveal = false,
    this.isCapture = false,
    this.isMutualDestruction = false,
    this.isAttackerLost = false,
    this.isSameColorFlip = false,
    this.wasColorAssignment = false,
  });
}

/// 翻棋棋盘（4×8 格子，非交叉点）
///
/// 行序：row 0 = 上方半场（先翻面者的对家半场，仅作视觉参考），
/// row 3 = 下方半场；col 0 = 最左，col 7 = 最右。
/// 上下半场以"楚河汉界"分隔，但河界不影响走法（所有子走一格）。
class BanqiBoard {
  static const int kRows = 4;
  static const int kCols = 8;
  static const int kCellCount = kRows * kCols; // 32

  /// 棋盘二维数组，每格可能为空(null)或存放一个棋子
  List<List<ChessPiece?>> grid = List.generate(
    kRows,
    (_) => List.filled(kCols, null),
  );

  /// 当前行棋方；首次定色前默认红先手（约定 P1=红，首翻若翻到黑子则
  /// _applyFirstRevealColor 交换语义，见 [revealPiece]）
  ChessColor currentTurn = ChessColor.red;

  /// 是否已经完成首次定色（翻第一颗子时由该子真实颜色决定双方阵营）
  bool colorAssigned = false;

  /// 历史走法栈，用于悔棋
  final List<BanqiMoveRecord> history = [];

  /// 已落盘的红方棋子（被吃或同归于尽），用于侧边展示
  final List<ChessPiece> eatenRed = [];
  final List<ChessPiece> eatenBlack = [];

  /// 上一步走法（用于绘制高亮）
  BanqiMoveRecord? lastMove;

  /// 自最近一次吃子/互毁以来累计的半步数（用于双方僵持判和）
  int pliesSinceLastCapture = 0;

  /// 双方僵持判和阈值：连续 80 步（人人各 40 手）无任何吃子且无翻面即判和；
  /// 翻面也算"动作进展"，因此此阈值仅在"全部子已翻明 + 双方互吃无果"时才会触发
  static const int kDrawStalematePlies = 80;

  /// 历史局面签名列表：每个动作执行完毕后记录一次当前局面 key（用于长捉/重复禁走）
  final List<String> positionKeyHistory = [];

  /// 重复禁走默认阈值：某局面（含行棋方）在历史中已出现 [repeatLimit] 次后，
  /// 再有一着会促成第 [repeatLimit]+1 次同形即判为该着禁走——与标准象棋同口径，
  /// 逼迫造成重复的一方（多为长捉犯方）变着，而非中途自动判和
  static const int kBanqiRepeatLimitDefault = 3;

  /// 实际生效的重复禁走阈值（由 pages/services 层从 AppSettings 下行，默认 [kBanqiRepeatLimitDefault]）；
  /// 0 = 关闭重复禁走
  int repeatLimit = kBanqiRepeatLimitDefault;

  /// 构造并立即初始化
  BanqiBoard({Random? random}) {
    initBoard(random: random);
  }

  /// 联机：从 [encodeSnapshot] 产物（128 元）重建盘面，跳过随机铺子，
  /// 使 Host 与 Guest 从同一暗布局起局（两端隐藏信息严格一致）。
  /// currentTurn/colorAssigned 保持初始约定（红先·未定色），后续动作重放自然演化。
  /// 长度非法抛 [ArgumentError]，交由调用方拒绝进入。
  BanqiBoard.fromSnapshot(List<int> data) {
    if (data.length != kCellCount * 4) {
      throw ArgumentError('BanqiBoard.fromSnapshot: 非法快照长度 ${data.length}');
    }
    int i = 0;
    for (int r = 0; r < kRows; r++) {
      for (int c = 0; c < kCols; c++) {
        final typeIdx = data[i] - 1; // encodeSnapshot 存 type.index+1（0=空格）
        if (typeIdx >= 0 && typeIdx < ChessType.values.length) {
          grid[r][c] = ChessPiece(
            type: ChessType.values[typeIdx],
            color: ChessColor.values[data[i + 1]],
            revealed: data[i + 3] == 1,
          );
        }
        i += 4;
      }
    }
  }

  /// 初始化：清空棋盘与历史，将 16 红 + 16 黑共 32 子随机打乱背面朝上铺满
  void initBoard({Random? random}) {
    for (int r = 0; r < kRows; r++) {
      for (int c = 0; c < kCols; c++) {
        grid[r][c] = null;
      }
    }
    history.clear();
    eatenRed.clear();
    eatenBlack.clear();
    lastMove = null;
    currentTurn = ChessColor.red;
    colorAssigned = false;
    pliesSinceLastCapture = 0;
    positionKeyHistory.clear();

    // 标准象棋 16 子清单（不含帅/将额外副本，king 各 1 颗）
    const pieceTypes = <ChessType>[
      ChessType.king,
      ChessType.advisor,
      ChessType.advisor,
      ChessType.elephant,
      ChessType.elephant,
      ChessType.rook,
      ChessType.rook,
      ChessType.knight,
      ChessType.knight,
      ChessType.cannon,
      ChessType.cannon,
      ChessType.pawn,
      ChessType.pawn,
      ChessType.pawn,
      ChessType.pawn,
      ChessType.pawn,
    ];

    // 拼成 32 子（16 红 + 16 黑），全部初始未翻面
    final pieces = <ChessPiece>[];
    for (final t in pieceTypes) {
      pieces.add(ChessPiece(type: t, color: ChessColor.red, revealed: false));
    }
    for (final t in pieceTypes) {
      pieces.add(ChessPiece(type: t, color: ChessColor.black, revealed: false));
    }

    final rnd = random ?? Random();
    pieces.shuffle(rnd);

    int idx = 0;
    for (int r = 0; r < kRows; r++) {
      for (int c = 0; c < kCols; c++) {
        grid[r][c] = pieces[idx++];
      }
    }
  }

  // ─── 查询接口 ───

  bool _inBounds(int r, int c) => r >= 0 && r < kRows && c >= 0 && c < kCols;

  /// 上下左右相邻判定（不走斜线）
  bool isAdjacent(int r1, int c1, int r2, int c2) =>
      (r1 - r2).abs() + (c1 - c2).abs() == 1;

  /// 是否可以翻面：格子在界内、有子、未翻面
  bool canReveal(int r, int c) =>
      _inBounds(r, c) && grid[r][c] != null && !grid[r][c]!.revealed;

  /// 当前行棋方是否有任何合法动作（包括翻面、走子、吃子）
  bool hasAnyLegalMove() {
    // 1. 翻面：任何暗子都可翻
    for (int r = 0; r < kRows; r++) {
      for (int c = 0; c < kCols; c++) {
        final p = grid[r][c];
        if (p != null && !p.revealed) return true;
      }
    }
    // 2. 走子/吃子：当前行棋方任一已翻面子能走/吃
    for (int r = 0; r < kRows; r++) {
      for (int c = 0; c < kCols; c++) {
        final p = grid[r][c];
        if (p == null || !p.revealed) continue;
        if (p.color != currentTurn) continue;
        if (_moveTargets(r, c).isNotEmpty) return true;
      }
    }
    return false;
  }

  /// 获取 (r, c) 处棋子的所有合法走/吃目标格（不含翻面）
  List<Point<int>> getLegalMoves(int r, int c) {
    if (!_inBounds(r, c)) return const [];
    final p = grid[r][c];
    if (p == null || !p.revealed) return const [];
    if (p.color != currentTurn) return const [];
    return _moveTargets(r, c);
  }

  /// 内部：在已确认是己方明子的前提下，枚举可走的相邻格
  List<Point<int>> _moveTargets(int r, int c) {
    final result = <Point<int>>[];
    final piece = grid[r][c]!;
    for (final d in _directions) {
      final tr = r + d[0], tc = c + d[1];
      if (!_inBounds(tr, tc)) continue;
      final target = grid[tr][tc];
      if (target == null) {
        result.add(Point(tr, tc));
        continue;
      }
      // 暗子：可走上去翻吃（按"明子等级 ≥ 目标可能等级"做几何裁剪：
      // 只要目标可能是低等或同级即可——暗子身份未知，保守允许所有翻吃，
      // 实际翻明后由 _resolveCapture 判定是否互毁/失败，见 makeMove）
      if (!target.revealed) {
        result.add(Point(tr, tc));
        continue;
      }
      // 已翻明：同色不可吃
      if (target.color == piece.color) continue;
      if (banqiCanCapture(piece.type, target.type)) result.add(Point(tr, tc));
    }
    return result;
  }

  static const List<List<int>> _directions = [
    [-1, 0],
    [1, 0],
    [0, -1],
    [0, 1],
  ];

  /// 判定 (fr, fc) → (tr, tc) 的吃子/移动合法性，不改动棋盘
  /// 返回 [BanqiCaptureResult]；调用方据此决定是否走子
  BanqiCaptureResult evaluateMove(int fr, int fc, int tr, int tc) {
    if (!_inBounds(fr, fc) || !_inBounds(tr, tc)) {
      return BanqiCaptureResult.invalid;
    }
    if (fr == tr && fc == tc) return BanqiCaptureResult.invalid;
    final piece = grid[fr][fc];
    final target = grid[tr][tc];
    if (piece == null) return BanqiCaptureResult.invalid;
    if (!piece.revealed) return BanqiCaptureResult.invalid;
    if (piece.color != currentTurn) return BanqiCaptureResult.invalid;
    if (!isAdjacent(fr, fc, tr, tc)) return BanqiCaptureResult.invalid;
    if (target == null) return BanqiCaptureResult.moveToEmpty;
    // 暗子：允许走上去翻吃（翻明后若发现是己方子或等级不够则本次走非法，
    // 由 makeMove 二次校验拒绝）
    if (!target.revealed) return BanqiCaptureResult.normalCapture;
    // 同色明子不可吃
    if (target.color == piece.color) return BanqiCaptureResult.invalid;
    if (!banqiCanCapture(piece.type, target.type)) {
      return BanqiCaptureResult.invalid;
    }
    if (banqiPieceRank(piece.type) == banqiPieceRank(target.type)) {
      return BanqiCaptureResult.mutualDestruction;
    }
    return BanqiCaptureResult.normalCapture;
  }

  // ─── 执行动作 ───

  /// 翻面：把 (r, c) 处的暗子翻为明子；本步结束后切换行棋方
  /// 返回 false 表示不合法（已翻面 / 越界 / 游戏已结束）
  ///
  /// 首次翻面语义：翻出的颜色决定翻棋者阵营，翻面本身算一步，交棒给对手。
  /// 后续翻面同理：翻面算一步，交棒给对手。
  bool revealPiece(int r, int c) {
    if (!canReveal(r, c)) return false;
    final piece = grid[r][c]!;
    final wasAssignment = !colorAssigned;
    if (wasAssignment) {
      colorAssigned = true;
      // 翻出的颜色决定翻棋者阵营：先对齐再交棒
      currentTurn = piece.color;
    }
    piece.revealed = true;
    history.add(
      BanqiMoveRecord(
        from: Point(r, c),
        to: Point(r, c),
        movedPiece: piece,
        capturedPiece: piece, // 同实例
        wasCapturedRevealed: false,
        isReveal: true,
        wasColorAssignment: wasAssignment,
      ),
    );
    lastMove = history.last;
    _switchTurn(); // 翻面算一步，交棒给对手
    _recordPosition();
    return true;
  }

  /// 走子 / 吃子 / 同级互毁：执行 (fr,fc)→(tr,tc) 的移动
  /// 返回 false 表示走法非法（含翻吃时发现是己方子或等级不够）
  bool makeMove(int fr, int fc, int tr, int tc) {
    if (!_inBounds(fr, fc) || !_inBounds(tr, tc)) return false;
    final piece = grid[fr][fc];
    final target = grid[tr][tc];
    if (piece == null) return false;
    if (!piece.revealed) return false;
    if (piece.color != currentTurn) return false;
    if (!isAdjacent(fr, fc, tr, tc)) return false;

    bool isCapture = false;
    bool isMutual = false;
    bool isAttackerLost = false;
    bool isSameColorFlip = false;
    bool capturedWasRevealed = false;

    if (target != null) {
      capturedWasRevealed = target.revealed;
      if (!target.revealed) {
        // 明→暗：无条件翻面，然后根据真实面对面对判结果
        target.revealed = true;
        if (target.color == piece.color) {
          // 同色：仅翻面，攻击方原地不动，不产生吃子
          isSameColorFlip = true;
        } else {
          final canAtk = banqiCanCapture(piece.type, target.type);
          final canDef = banqiCanCapture(target.type, piece.type);
          if (canAtk && canDef) {
            // 同级互毁
            isCapture = true;
            isMutual = true;
          } else if (canAtk) {
            // 攻方吃掉防方（包括“兵吃将”循环例外）
            isCapture = true;
          } else {
            // 包含两种情形：
            //   1) 攻方 rank < 防方 rank → 防方反向吃攻方
            //   2) 将吃兵（循环屏蔽）→ 兵反向克将
            isAttackerLost = true;
          }
        }
      } else {
        // 明→明：严格判定，不合法直接拒绝
        if (target.color == piece.color) {
          return false;
        }
        if (!banqiCanCapture(piece.type, target.type)) {
          return false;
        }
        isCapture = true;
        isMutual = banqiPieceRank(piece.type) == banqiPieceRank(target.type);
      }
    }

    // 提交走子
    final record = BanqiMoveRecord(
      from: Point(fr, fc),
      to: Point(tr, tc),
      movedPiece: piece,
      capturedPiece: target,
      wasCapturedRevealed: capturedWasRevealed,
      isCapture: isCapture,
      isMutualDestruction: isMutual,
      isAttackerLost: isAttackerLost,
      isSameColorFlip: isSameColorFlip,
    );
    history.add(record);
    lastMove = record;

    if (isSameColorFlip) {
      // 同色翻面：盘面仅 target.revealed 已变，攻击方仍在 (fr,fc)
      // 不重置 pliesSinceLastCapture（无吃子，也不 +1，跟纯翻面一致）
    } else if (isMutual) {
      // 同级互毁：双方都移除并加入被吃列表
      eatenAdd(target!);
      eatenAdd(piece);
      grid[tr][tc] = null;
      grid[fr][fc] = null;
      pliesSinceLastCapture = 0;
    } else if (isCapture) {
      // 普通吃子：目标移除，攻击方落位
      eatenAdd(target!);
      grid[tr][tc] = piece;
      grid[fr][fc] = null;
      pliesSinceLastCapture = 0;
    } else if (isAttackerLost) {
      // 攻击方阵亡：攻方入被吃列表，防御方留在原位且保持翻明
      eatenAdd(piece);
      grid[fr][fc] = null;
      // grid[tr][tc] 仍为 target（已翻明）
      pliesSinceLastCapture = 0;
    } else {
      // 移动到空格
      grid[tr][tc] = piece;
      grid[fr][fc] = null;
      pliesSinceLastCapture++;
    }

    _switchTurn();
    _recordPosition();
    return true;
  }

  /// 撤销上一步动作
  bool undoMove() {
    if (history.isEmpty) return false;
    final record = history.removeLast();

    if (record.isReveal) {
      // 翻面悔棋：把目标子翻回背面
      record.movedPiece.revealed = false;
      if (record.wasColorAssignment) {
        // 首次翻面的前向动作同时做了“对齐 currentTurn”与“交棒”，
        // 撤销时一步回到初始态：currentTurn=red, colorAssigned=false
        colorAssigned = false;
        currentTurn = ChessColor.red;
      } else {
        _switchTurn();
      }
    } else {
      final mover = record.movedPiece;
      final cap = record.capturedPiece;
      if (record.isSameColorFlip) {
        // 同色翻吃：只回滚防御方的翻面，盘面位置不变
        cap!.revealed = record.wasCapturedRevealed;
      } else if (record.isAttackerLost) {
        // 攻方阵亡：将 mover 从被吃列表回取并放回原位；防方仍在原位，回滚翻面
        _eatenRemoveLast(mover);
        grid[record.from.x][record.from.y] = mover;
        if (cap != null) {
          cap.revealed = record.wasCapturedRevealed;
          // grid[to] 本身仍指向 cap，无需重新赋值
        }
      } else if (cap != null) {
        if (record.isMutualDestruction) {
          // 互毁时两个子都在被吃列表，分别还原并放回棋盘
          _eatenRemoveLast(cap);
          grid[record.to.x][record.to.y] = cap;
          cap.revealed = record.wasCapturedRevealed;
          // 还原攻击子
          _eatenRemoveLast(mover);
          grid[record.from.x][record.from.y] = mover;
          // 攻击子本来就已翻明（走子时已 revealed），保持 true
        } else {
          // 普通吃子（包括明→暗翻吃与明→明）
          _eatenRemoveLast(cap);
          // 还原目标子翻面状态
          cap.revealed = record.wasCapturedRevealed;
          grid[record.to.x][record.to.y] = cap;
          // 还原走动的子
          grid[record.from.x][record.from.y] = mover;
        }
      } else {
        // 纯移动
        grid[record.from.x][record.from.y] = mover;
        grid[record.to.x][record.to.y] = null;
      }
      pliesSinceLastCapture = _recomputePliesSinceCapture();
      _switchTurn();
    }

    lastMove = history.isNotEmpty ? history.last : null;
    if (positionKeyHistory.isNotEmpty) positionKeyHistory.removeLast();
    return true;
  }

  /// 重新计算"自最近一次吃子以来的步数"：回溯 history 找最近一次带
  /// isCapture 的记录；翻面(isReveal)不算吃子但也不算"进展"——本简化口径下
  /// 翻面同样会让 pliesSinceLastCapture++（见 makeMove 末尾的 ++），故这里
  /// 以"自最近一次 isCapture 之后的所有非 capture 记录数"为准
  int _recomputePliesSinceCapture() {
    int n = 0;
    for (int i = history.length - 1; i >= 0; i--) {
      final r = history[i];
      if (r.isCapture || r.isAttackerLost) break;
      n++;
    }
    return n;
  }

  void _eatenRemoveLast(ChessPiece p) {
    if (p.color == ChessColor.red) {
      if (eatenRed.isNotEmpty) eatenRed.removeLast();
    } else {
      if (eatenBlack.isNotEmpty) eatenBlack.removeLast();
    }
  }

  void _switchTurn() {
    currentTurn = currentTurn == ChessColor.red
        ? ChessColor.black
        : ChessColor.red;
  }

  /// 将吃掉的子加入被吃列表（按颜色分轨，供侧边展示）
  void eatenAdd(ChessPiece p) {
    if (p.color == ChessColor.red) {
      eatenRed.add(p);
    } else {
      eatenBlack.add(p);
    }
  }

  // ─── 终局判定 ───

  /// 该颜色在棋盘上是否还有未吃的子（不论明暗）
  int remainingCount(ChessColor color) {
    int n = 0;
    for (int r = 0; r < kRows; r++) {
      for (int c = 0; c < kCols; c++) {
        final p = grid[r][c];
        if (p != null && p.color == color) n++;
      }
    }
    return n;
  }

  /// 是否终局
  bool isGameOver() {
    // 一方棋子全部被吃光（棋盘上无该色子）—— 另一方胜
    if (remainingCount(ChessColor.red) == 0 ||
        remainingCount(ChessColor.black) == 0) {
      return true;
    }
    // 当前行棋方无任何合法动作（包括翻面）—— 对方胜
    if (colorAssigned && !hasAnyLegalMove()) return true;
    // 长时间无吃子僵持判和
    if (pliesSinceLastCapture >= kDrawStalematePlies) return true;
    // 注：同一局面重复不再中途自动判和，改由上层按「重复禁走」过滤可走之着，
    //     只有走到无任何非禁着可走（掏空）时才收口作和（见 allMovesForbiddenByRepetition）
    return false;
  }

  /// 终局胜方；null 表示和棋
  ChessColor? getWinner() {
    final int redRem = remainingCount(ChessColor.red);
    final int blackRem = remainingCount(ChessColor.black);
    if (redRem == 0 && blackRem == 0) return null;
    if (redRem == 0) return ChessColor.black;
    if (blackRem == 0) return ChessColor.red;
    // 当前行棋方无路可走 → 对方胜
    if (!hasAnyLegalMove()) {
      return currentTurn == ChessColor.red
          ? ChessColor.black
          : ChessColor.red;
    }
    // 僵持判和
    if (pliesSinceLastCapture >= kDrawStalematePlies) return null;
    return null;
  }

  /// 终局原因文案（不含胜方名，由调用方拼接）
  String getGameEndReason() {
    final int redRem = remainingCount(ChessColor.red);
    final int blackRem = remainingCount(ChessColor.black);
    if (redRem == 0 || blackRem == 0) {
      return '一方棋子全部被吃光';
    }
    if (!hasAnyLegalMove()) return '无路可走';
    if (pliesSinceLastCapture >= kDrawStalematePlies) return '长期无吃子，判和';
    return '游戏结束';
  }

  // ─── 局面签名与重复检测 ───

  /// 计算当前局面的唯一签名字符串。
  /// 编码方式：每格 1 个 char（空格='0'，有子=(type.index+1)*4+color.index*2+revealed+1 映射为 ASCII），
  /// 末尾追加 'R'/'B' 表示当前行棋方。
  String computePositionKey() {
    final sb = StringBuffer();
    for (int r = 0; r < kRows; r++) {
      for (int c = 0; c < kCols; c++) {
        final p = grid[r][c];
        if (p == null) {
          sb.writeCharCode(48); // '0' = 空格
        } else {
          final v = (p.type.index + 1) * 4 + p.color.index * 2 +
              (p.revealed ? 1 : 0) + 1;
          sb.writeCharCode(v + 48);
        }
      }
    }
    sb.write(currentTurn == ChessColor.red ? 'R' : 'B');
    return sb.toString();
  }

  /// 记录当前局面签名到历史（每个动作执行完毕后调用）
  void _recordPosition() {
    positionKeyHistory.add(computePositionKey());
  }

  /// 判断行棋方走这一着（走/吃或翻面）是否为「重复禁着」：
  /// 模拟落子后得到目标局面 key，若该 key 在本步之前已在历史中出现 [limit] 次
  /// （即再走即促成第 [limit]+1 次同形）则返回 true（禁止）。
  /// [limit] <= 0 或历史为空时一律不禁。与标准象棋 ChessAI.isMoveBanned 同口径。
  /// 注意：本方法会临时修改棋盘再撤销，不应处于搜索递归内部。
  bool isRepetitionForbidden({
    required int fr,
    required int fc,
    required int tr,
    required int tc,
    required bool isReveal,
    int limit = 1,
  }) {
    if (limit <= 0 || positionKeyHistory.isEmpty) return false;
    // 躲捉豁免（与标准象棋 ChessAI._isChaseEvasion 同口径）：被捉方移动那颗
    // 正遭对方攻击、且反吃不了攻击者的明子属允许着法，一律不禁——否则纯局面
    // 重复计数对捉方/被捉方对称，会把该变着的板子错打到被捉方头上。豁免后
    // 变着压力只落在长捉犯方。翻面(isReveal)不改已翻面数、天然不复现旧形，无需豁免。
    if (!isReveal && _isChaseEvasion(fr, fc)) return false;
    // 模拟执行（makeMove/revealPiece 会把新 key 记入历史末尾）
    final ok = isReveal
        ? revealPiece(fr, fc)
        : makeMove(fr, fc, tr, tc);
    if (!ok) return false; // 非法动作不参与禁走判定
    final key = positionKeyHistory.last;
    int count = 0;
    for (final k in positionKeyHistory) {
      if (k == key) count++;
    }
    // 撤销（同步回退刚记入的 key）
    undoMove();
    // count 含本步新落的一次，之前已出现 count-1 次；>= limit 即促第 limit+1 次同形 → 禁
    return count - 1 >= limit;
  }

  /// 是否「躲捉」：行棋方正要移动的 (fr,fc) 明子当前正被对方至少一颗明子攻击，
  /// 且它无法反吃任一攻击它的子（若能吃回则为互捉/对咬，不豁免）。
  /// 与标准象棋不同点：翻棋无将军概念，王(将)对他子的吃子威胁同样是「捉」，
  /// 故攻击者不排除 king。仅在移动**当前**局面判定，不模拟落子。
  bool _isChaseEvasion(int fr, int fc) {
    if (!_inBounds(fr, fc)) return false;
    final piece = grid[fr][fc];
    if (piece == null || !piece.revealed) return false;
    final opp = piece.color == ChessColor.red
        ? ChessColor.black
        : ChessColor.red;
    final attackers = <Point<int>>[];
    for (final d in _directions) {
      final ar = fr + d[0], ac = fc + d[1];
      if (!_inBounds(ar, ac)) continue;
      final a = grid[ar][ac];
      if (a == null || !a.revealed || a.color != opp) continue;
      if (banqiCanCapture(a.type, piece.type)) attackers.add(Point(ar, ac));
    }
    if (attackers.isEmpty) return false; // 未被攻击，非躲捉
    // 被移动的子能吃掉任一攻击它的子 → 互捉/对咬，不算单方被捉，不豁免
    final myTargets = _moveTargets(fr, fc).toSet();
    for (final atk in attackers) {
      if (myTargets.contains(atk)) return false;
    }
    return true;
  }

  /// 当前行棋方是否至少有一个「非重复禁着」的合法动作（走/吃/翻面）。
  /// [limit] <= 0 时退化为 [hasAnyLegalMove]（不禁走）。
  bool hasAnyNonForbiddenMove({required int limit}) {
    if (limit <= 0) return hasAnyLegalMove();
    // 1. 翻面：任一暗子翻了不会促成重复 → 有可走
    for (int r = 0; r < kRows; r++) {
      for (int c = 0; c < kCols; c++) {
        if (!canReveal(r, c)) continue;
        if (!isRepetitionForbidden(
            fr: r, fc: c, tr: r, tc: c, isReveal: true, limit: limit)) {
          return true;
        }
      }
    }
    // 2. 走子/吃子：当前行棋方任一明子有非禁目标
    for (int r = 0; r < kRows; r++) {
      for (int c = 0; c < kCols; c++) {
        final p = grid[r][c];
        if (p == null || !p.revealed || p.color != currentTurn) continue;
        for (final t in _moveTargets(r, c)) {
          if (!isRepetitionForbidden(
              fr: r, fc: c, tr: t.x, tc: t.y, isReveal: false, limit: limit)) {
            return true;
          }
        }
      }
    }
    return false;
  }

  /// 是否「重复掏空死锁」：已定色、行棋方盘面上有可走之着，但每一着都会促成超限同形而被禁。
  /// 这就是“没有其他走法”的状态：本地人类只能点求和，引擎无子可动则自动不变作和。
  /// 注：物理无路可走（包括无暗子可翻）属判负，不走本口径。
  bool allMovesForbiddenByRepetition({required int limit}) {
    if (!colorAssigned || limit <= 0) return false;
    if (!hasAnyLegalMove()) return false; // 真物理无子可动 = 判负，非本口径
    return !hasAnyNonForbiddenMove(limit: limit);
  }

  // ─── 快照（用于存档/回放预留，本次先不接入 GameRecordService） ───

  /// 编码盘面为整型列表：每格 4 个 int（type+1, color, positionType+1, revealed）
  List<int> encodeSnapshot() {
    final data = List<int>.filled(kCellCount * 4, 0);
    int i = 0;
    for (int r = 0; r < kRows; r++) {
      for (int c = 0; c < kCols; c++) {
        final p = grid[r][c];
        if (p != null) {
          data[i] = p.type.index + 1;
          data[i + 1] = p.color.index;
          data[i + 2] = p.positionType.index + 1;
          data[i + 3] = p.revealed ? 1 : 0;
        }
        i += 4;
      }
    }
    return data;
  }

  /// 编码走子序列：每步 5 个 int（from.r, from.c, to.r, to.c, isReveal?1:0）
  List<int> encodeMoveHistory() {
    final data = <int>[];
    for (final r in history) {
      data.addAll([
        r.from.x,
        r.from.y,
        r.to.x,
        r.to.y,
        r.isReveal ? 1 : 0,
      ]);
    }
    return data;
  }
}
