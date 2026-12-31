// 局面评估基线护栏（评估/搜索升级工程 M0）：
// 在改动评估项之前先钉死行为，任何无意漂移在这里先暴露。
// 五类断言：
// 1. 攻防计数图（P1-a 查表）与反向查询老路径逐分等价；
// 2. 红黑视角反对称 + 180° 镜像（换色）同分；
// 3. 默认开关与代表局面基线分数钉死（防止静态缓冲残留/无意漂移）；
// 4. 暗棋整体短路（开关切换不影响暗棋评估分）；
// 5. 构造盘方向性（多子占优为正、挂兵只扣非行棋方）。
// 另含评估系数覆写/还原入口（--weights）的守卫断言。

import 'dart:math';

import 'package:chess_app/core/chess_ai.dart';
import 'package:chess_app/core/chess_board.dart';
import 'package:chess_app/core/chess_model.dart';
import 'package:chess_app/core/endgame_codec.dart';
import 'package:flutter_test/flutter_test.dart';

void _setSwitches({
  bool attackMap = true,
  bool kingSafety = true,
  bool coordination = true,
  bool hangingMajor = false,
  bool phase = false,
  bool mobility = false,
  bool pawnStructure = false,
}) {
  ChessAI.kEvalAttackMap = attackMap;
  ChessAI.kEvalKingSafety = kingSafety;
  ChessAI.kEvalCoordination = coordination;
  ChessAI.kEvalHangingMajor = hangingMajor;
  ChessAI.kEvalPhase = phase;
  ChessAI.kEvalMobility = mobility;
  ChessAI.kEvalPawnStructure = pawnStructure;
}

void _resetAll() {
  _setSwitches();
  ChessAI.resetEvalWeights();
}

/// 180° 旋转 + 红黑换色（象棋盘面等价镜像）
ChessBoard _rotated180(ChessBoard src) {
  final out = ChessBoard();
  for (int r = 0; r < 10; r++) {
    for (int c = 0; c < 9; c++) {
      out.pieces[r][c] = null;
    }
  }
  out.plyOffset = src.plyOffset;
  for (int r = 0; r < 10; r++) {
    for (int c = 0; c < 9; c++) {
      final p = src.pieces[r][c];
      if (p == null) continue;
      out.pieces[9 - r][8 - c] = ChessPiece(
        type: p.type,
        color: p.color == ChessColor.red ? ChessColor.black : ChessColor.red,
      );
    }
  }
  return out;
}

void main() {
  setUp(_resetAll);
  tearDown(_resetAll);

  test('攻防计数图与反向查询逐分等价（关闭 b/c/d 时）', () {
    final boards = <ChessBoard>[
      ChessBoard(),
      boardFromFen('3k5/9/9/9/4p4/9/9/9/9/4R3K w'),
      boardFromFen('4k4/9/9/9/9/2r1c4/9/4C4/3N5/4K4 w'),
    ];
    // 随机子力盘：覆盖兵/马车炮/将士象各类攻防形状（含无将残局盘）
    final rnd = Random(20261231);
    for (int s = 0; s < 12; s++) {
      final b = ChessBoard();
      for (int r = 0; r < 10; r++) {
        for (int c = 0; c < 9; c++) {
          b.pieces[r][c] = null;
        }
      }
      final n = 8 + rnd.nextInt(18);
      for (int k = 0; k < n; k++) {
        final r = rnd.nextInt(10);
        final c = rnd.nextInt(9);
        b.pieces[r][c] = ChessPiece(
          type: ChessType.values[rnd.nextInt(ChessType.values.length)],
          color: rnd.nextBool() ? ChessColor.red : ChessColor.black,
        );
      }
      boards.add(b);
    }
    for (final b in boards) {
      for (final ai in ChessColor.values) {
        for (final mover in <ChessColor?>[
          null,
          ChessColor.red,
          ChessColor.black,
        ]) {
          _setSwitches(
            attackMap: true,
            kingSafety: false,
            coordination: false,
            hangingMajor: false,
          );
          final withMap = ChessAI.evaluateBoard(b, ai, mover: mover);
          _setSwitches(
            attackMap: false,
            kingSafety: false,
            coordination: false,
            hangingMajor: false,
          );
          final byLookup = ChessAI.evaluateBoard(b, ai, mover: mover);
          expect(
            withMap,
            byLookup,
            reason: 'attack map = lookup, ai=$ai mover=$mover',
          );
        }
      }
    }
  });

  test('红黑视角反对称 + 180° 镜像同分', () {
    final boards = <ChessBoard>[
      ChessBoard(),
      boardFromFen(
        'r1bakab1r/9/1cn3nc1/p1p1p1p1p/9/9/P1P1P1P1P/1CN3NC1/9/1RBAKAB1R w',
      ),
      boardFromFen('4k4/9/9/9/9/2r1c4/9/4C4/3N5/4K4 w'),
      boardFromFen('3k5/4a4/4b4/9/9/9/9/4N4/4C4/4K4 w'),
      boardFromFen('3k5/9/9/9/4p4/9/9/9/9/4R3K w'),
    ];
    for (final b in boards) {
      final sRed = ChessAI.evaluateBoard(b, ChessColor.red);
      final sBlack = ChessAI.evaluateBoard(b, ChessColor.black);
      expect(sRed, -sBlack, reason: '同一盘红黑视角必须严格相反');
      final rot = _rotated180(b);
      expect(
        ChessAI.evaluateBoard(rot, ChessColor.red),
        sBlack,
        reason: '180° 换色镜像后红方分应等于原盘黑方分',
      );
      expect(ChessAI.evaluateBoard(rot, ChessColor.black), sRed);
    }
  });

  test('默认开关与代表局面基线分数钉死', () {
    expect(ChessAI.kEvalAttackMap, isTrue);
    expect(ChessAI.kEvalKingSafety, isTrue);
    expect(ChessAI.kEvalCoordination, isTrue);
    expect(ChessAI.kEvalHangingMajor, isFalse);
    expect(ChessAI.kEvalPhase, isFalse);
    expect(ChessAI.kEvalMobility, isFalse);
    expect(ChessAI.kEvalPawnStructure, isFalse);

    // 基线分数：任何评估改动必须同步更新此处并在提交说明里解释差异
    final cases = <(String, ChessBoard, int, int)>[
      ('标准开局(ply=0, 出子激励开启)', ChessBoard(), 0, 0),
      (
        '中局不对称盘',
        boardFromFen(
          'r1bakab1r/9/1cn3nc1/p1p1p1p1p/9/9/P1P1P1P1P/1CN3NC1/9/1RBAKAB1R w',
        ),
        20,
        -20,
      ),
      ('残局盘', boardFromFen('4k4/9/9/9/9/2r1c4/9/4C4/3N5/4K4 w'), -535, 535),
      ('挂兵盘', boardFromFen('3k5/9/9/9/4p4/9/9/9/9/4R3K w'), 1050, -1050),
      ('残缺子力盘', boardFromFen('3k5/4a4/4b4/9/9/9/9/4N4/4C4/4K4 w'), 580, -580),
    ];
    for (final (name, board, redExpect, blackExpect) in cases) {
      expect(
        ChessAI.evaluateBoard(board, ChessColor.red),
        redExpect,
        reason: '$name 红方基线分',
      );
      expect(
        ChessAI.evaluateBoard(board, ChessColor.black),
        blackExpect,
        reason: '$name 黑方基线分',
      );
    }
    // 反复/交替调用不残留静态缓冲（兵缓冲/攻击图/大子清单）状态
    final mid = boardFromFen(
      'r1bakab1r/9/1cn3nc1/p1p1p1p1p/9/9/P1P1P1P1P/1CN3NC1/9/1RBAKAB1R w',
    );
    for (int i = 0; i < 3; i++) {
      ChessAI.evaluateBoard(ChessBoard(), ChessColor.red);
      expect(ChessAI.evaluateBoard(mid, ChessColor.red), 20);
    }
  });

  test('暗棋整体短路：开关切换不改变暗棋评估分', () {
    final dark = ChessBoard(mode: GameMode.dark);
    dark.pieces[0][0] = null; // 制造非平衡盘，避免评估分恒为 0 掩盖问题
    _setSwitches(
      attackMap: true,
      kingSafety: true,
      coordination: true,
      hangingMajor: true,
      phase: true,
      mobility: true,
      pawnStructure: true,
    );
    final allOnRed = ChessAI.evaluateBoard(dark, ChessColor.red);
    final allOnBlack = ChessAI.evaluateBoard(dark, ChessColor.black);
    _setSwitches(
      attackMap: false,
      kingSafety: false,
      coordination: false,
      hangingMajor: false,
      phase: false,
      mobility: false,
      pawnStructure: false,
    );
    expect(ChessAI.evaluateBoard(dark, ChessColor.red), allOnRed);
    expect(ChessAI.evaluateBoard(dark, ChessColor.black), allOnBlack);
  });

  test('构造盘方向性：多子占优为正，挂兵只扣非行棋方', () {
    final quiet = boardFromFen('3k5/9/9/9/9/9/9/9/9/5K3 w');
    expect(ChessAI.evaluateBoard(quiet, ChessColor.red), 0);
    expect(ChessAI.evaluateBoard(quiet, ChessColor.black), 0);

    final redRook = boardFromFen('3k5/9/9/9/9/R8/9/9/9/5K3 w');
    expect(ChessAI.evaluateBoard(redRook, ChessColor.red), greaterThan(0));
    expect(ChessAI.evaluateBoard(redRook, ChessColor.black), lessThan(0));

    // 无保护黑卒被红车盯住：行棋方为黑（兵主）时豁免，其余照扣半兵 50
    final hanging = boardFromFen('3k5/9/9/9/4p4/9/9/9/9/4R3K w');
    final base = ChessAI.evaluateBoard(hanging, ChessColor.red);
    final moverIsOwner = ChessAI.evaluateBoard(
      hanging,
      ChessColor.red,
      mover: ChessColor.black,
    );
    final moverIsFoe = ChessAI.evaluateBoard(
      hanging,
      ChessColor.red,
      mover: ChessColor.red,
    );
    expect(moverIsOwner, base - 50);
    expect(moverIsFoe, base);

    // 有己方车保护的黑卒：不被判挂兵，行棋方切换同分
    final guarded = boardFromFen('3k5/9/9/9/r3p4/9/9/9/9/4R3K w');
    final gBase = ChessAI.evaluateBoard(guarded, ChessColor.red);
    expect(
      ChessAI.evaluateBoard(guarded, ChessColor.red, mover: ChessColor.black),
      gBase,
    );
    expect(
      ChessAI.evaluateBoard(guarded, ChessColor.red, mover: ChessColor.red),
      gBase,
    );
  });

  test('王安全符号方向性：己方王城暴露扣分、对方暴露加分', () {
    // 红方自己缺双士双象 + 黑车在盘（含邻格压迫）：开王安全必须扣分
    final redExposed = boardFromFen('3k5/9/9/9/9/9/9/9/9/r3K4 w');
    _setSwitches(coordination: false, kingSafety: false);
    final redOff = ChessAI.evaluateBoard(redExposed, ChessColor.red);
    _setSwitches(coordination: false, kingSafety: true);
    final redOn = ChessAI.evaluateBoard(redExposed, ChessColor.red);
    expect(redOn - redOff, -195);
    expect(redOn, lessThan(redOff));

    // 黑方缺双士双象 + 红车在盘：对红方必须加分
    final blackExposed = boardFromFen('3k5/9/9/9/9/9/9/9/9/R3K4 w');
    _setSwitches(coordination: false, kingSafety: false);
    final blackOff = ChessAI.evaluateBoard(blackExposed, ChessColor.red);
    _setSwitches(coordination: false, kingSafety: true);
    final blackOn = ChessAI.evaluateBoard(blackExposed, ChessColor.red);
    expect(blackOn - blackOff, 180);
    expect(blackOn, greaterThan(blackOff));
  });

  test('P2-1 阶段感知：王安全按剩余车马炮衰减，边界不倒号', () {
    int evalKs(ChessBoard b, {required bool phase, required bool ks}) {
      _setSwitches(
        attackMap: true,
        kingSafety: ks,
        coordination: false,
        hangingMajor: false,
        phase: phase,
      );
      return ChessAI.evaluateBoard(b, ChessColor.red);
    }

    const highFen = 'r2aka2r/9/c1b3b1c/n7n/9/9/9/C7C/N7N/R4K2R w';
    const lowFen = 'r2aka3/9/2b3b2/9/9/9/9/9/9/R4K3 w';
    const pawnFen = '3k5/9/9/9/9/9/9/9/3p5/4K4 w';
    const overFen = 'r1rakar1r/9/r1b3b1r/9/9/9/9/R1R3R1R/R1R3R1R/3K5 w';

    // phase=12（满车马炮）：因子 (12+2)/(12+2)=1，开关不改变分值
    final high = boardFromFen(highFen);
    final highBase = evalKs(high, phase: false, ks: false);
    final highOff = evalKs(high, phase: false, ks: true);
    final highOn = evalKs(high, phase: true, ks: true);
    expect(highOff - highBase, -180);
    expect(highOn, highOff);

    // phase=2（仅双方各一车）：180 → 51，仍为扣分（不反向奖励受攻）
    final low = boardFromFen(lowFen);
    final lowBase = evalKs(low, phase: false, ks: false);
    final lowOff = evalKs(low, phase: false, ks: true);
    final lowOn = evalKs(low, phase: true, ks: true);
    expect(lowOff - lowBase, -180);
    expect(lowOn - lowBase, -51);
    expect(lowOn, lessThan(lowBase));
    expect((lowOn - lowBase).abs(), lessThan((lowOff - lowBase).abs()));

    // phase=0（残局仅剩兵）：邻格压迫 30 → 4，仍为扣分
    final pawn = boardFromFen(pawnFen);
    final pawnBase = evalKs(pawn, phase: false, ks: false);
    final pawnOff = evalKs(pawn, phase: false, ks: true);
    final pawnOn = evalKs(pawn, phase: true, ks: true);
    expect(pawnOff - pawnBase, -30);
    expect(pawnOn - pawnBase, -4);
    expect(pawnOn, lessThan(pawnBase));

    // 车马炮总数超 12（异常/随机盘）：钳制到 12，因子仍为 1
    final over = boardFromFen(overFen);
    final overOff = evalKs(over, phase: false, ks: true);
    final overOn = evalKs(over, phase: true, ks: true);
    expect(overOn, overOff);

    // phaseKingFloor 可调：12 → 因子 (2+12)/(12+12)=14/24，180 → 105
    expect(ChessAI.applyEvalWeights({'phaseKingFloor': 12}), isEmpty);
    expect(evalKs(low, phase: true, ks: true) - lowBase, -105);
    // 非负钳制：负数 floor 当 0 处理，仍不产生正向奖励
    expect(ChessAI.applyEvalWeights({'phaseKingFloor': -5}), isEmpty);
    final negFloor = evalKs(low, phase: true, ks: true);
    expect(negFloor - lowBase, -30);
    expect(negFloor, lessThan(lowBase));
    ChessAI.resetEvalWeights();
  });

  test('P2-2 机动性：马可达步与炮空格/瞄准口径锁死', () {
    int evalMob(
      ChessBoard b, {
      required bool mobility,
      ChessColor ai = ChessColor.red,
    }) {
      _setSwitches(
        attackMap: true,
        kingSafety: true,
        coordination: true,
        hangingMajor: false,
        phase: false,
        mobility: mobility,
      );
      return ChessAI.evaluateBoard(b, ai);
    }

    int mobDelta(ChessBoard b, {ChessColor ai = ChessColor.red}) {
      final off = evalMob(b, mobility: false, ai: ai);
      final on = evalMob(b, mobility: true, ai: ai);
      return on - off;
    }

    // 马：中心 8 步 vs 角落 2 步，差值 (8-2)*3 = 18
    final centerKnight = boardFromFen('4k4/9/9/9/4N4/9/9/9/9/8K w');
    final cornerKnight = boardFromFen('4k4/9/9/9/9/9/9/9/9/N7K w');
    expect(mobDelta(centerKnight), 24);
    expect(mobDelta(cornerKnight), 6);
    expect(mobDelta(centerKnight) - mobDelta(cornerKnight), 18);
    expect(mobDelta(centerKnight, ai: ChessColor.black), -24);

    // 炮：空旷底线炮平移到四向共 16 格，空格项封顶 6
    final emptyCannon = boardFromFen('4k4/9/9/9/9/9/9/9/9/C7K w');
    expect(mobDelta(emptyCannon), 6);
    // 炮架后仅己子（红帅）：挡路不算有效瞄准，仍为 6
    final ownBehind = boardFromFen('4k4/9/9/9/9/9/9/9/9/C2p4K w');
    expect(mobDelta(ownBehind), 6);
    // 炮架后为敌子：6（空格封顶）+ 5（有效瞄准）= 11
    final enemyBehind = boardFromFen('4k4/9/9/9/9/9/9/9/9/C1p2r2K w');
    expect(mobDelta(enemyBehind), 11);

    // 权重可调：空格封顶 0 后只剩瞄准项
    expect(ChessAI.applyEvalWeights({'cannonSpaceCap': 0}), isEmpty);
    expect(mobDelta(emptyCannon), 0);
    expect(mobDelta(ownBehind), 0);
    expect(mobDelta(enemyBehind), 5);
    ChessAI.resetEvalWeights();
    expect(mobDelta(enemyBehind), 11);

    // 机动性开启时镜像/反对称仍成立
    _setSwitches(
      attackMap: true,
      kingSafety: true,
      coordination: true,
      hangingMajor: false,
      phase: false,
      mobility: true,
    );
    for (final b in <ChessBoard>[
      ChessBoard(),
      boardFromFen('r2aka2r/9/c1b3b1c/n7n/9/9/9/C7C/N7N/R4K2R w'),
    ]) {
      final sRed = ChessAI.evaluateBoard(b, ChessColor.red);
      final sBlack = ChessAI.evaluateBoard(b, ChessColor.black);
      expect(sRed, -sBlack);
      expect(ChessAI.evaluateBoard(_rotated180(b), ChessColor.red), sBlack);
    }
  });

  test('P2-3 兵型：连兵/叠兵/通路兵与 phase 残局加权', () {
    int evalPs(ChessBoard b, {required bool pawnStructure}) {
      _setSwitches(
        attackMap: true,
        kingSafety: true,
        coordination: true,
        hangingMajor: false,
        phase: false,
        mobility: false,
        pawnStructure: pawnStructure,
      );
      return ChessAI.evaluateBoard(b, ChessColor.red);
    }

    int psDelta(ChessBoard b) =>
        evalPs(b, pawnStructure: true) - evalPs(b, pawnStructure: false);

    // 连兵：红方相邻列同行一对 +10（黑兵错行仅作阻挡，不连不成通路）
    final connected = boardFromFen('4k4/9/3p5/9/2p6/9/2PP5/9/9/8K w');
    expect(psDelta(connected), 10);

    // 叠兵：同列前后两兵 -12（单黑兵阻挡双方通路）
    final stacked = boardFromFen('4k4/9/2p6/9/9/2P6/2P6/9/9/8K w');
    expect(psDelta(stacked), -12);

    // 通路兵：phase=0 且推进 2 行 → 6 + 3*2 = 12
    final passed = boardFromFen('4k4/9/9/9/2P6/9/9/9/9/8K w');
    expect(psDelta(passed), 12);

    // 邻列前方有敌兵挡路 → 双方均不成通路，兵型差 0
    final blocked = boardFromFen('4k4/9/1p7/9/2P6/9/9/9/9/8K w');
    expect(psDelta(blocked), 0);

    // 满车马炮 phase=12：同一通路兵衰减为 12*(12-12+2)/14 = 1
    final tapered = boardFromFen(
      'r2aka2r/9/c1b3b1c/n7n/2P6/9/9/C7C/N7N/R4K2R w',
    );
    expect(psDelta(tapered), 1);

    // phase floor 可调：12 → 12*(12-12+12)/(12+12) = 6
    expect(ChessAI.applyEvalWeights({'pawnPassedPhaseFloor': 12}), isEmpty);
    expect(psDelta(tapered), 6);
    ChessAI.resetEvalWeights();
    expect(psDelta(tapered), 1);

    // 兵型开启时镜像/反对称仍成立
    _setSwitches(
      attackMap: true,
      kingSafety: true,
      coordination: true,
      hangingMajor: false,
      phase: false,
      mobility: false,
      pawnStructure: true,
    );
    for (final b in <ChessBoard>[
      ChessBoard(),
      boardFromFen('r2aka2r/9/c1b3b1c/n7n/9/9/9/C7C/N7N/R4K2R w'),
      connected,
    ]) {
      final sRed = ChessAI.evaluateBoard(b, ChessColor.red);
      final sBlack = ChessAI.evaluateBoard(b, ChessColor.black);
      expect(sRed, -sBlack);
      expect(ChessAI.evaluateBoard(_rotated180(b), ChessColor.red), sBlack);
    }
  });

  test('评估系数覆写与还原（--weights 调参入口）', () {
    expect(ChessAI.applyEvalWeights({'notAKey': 1}), ['notAKey']);
    expect(ChessAI.applyEvalWeights({'rookOpenFile': 33}), isEmpty);
    expect(ChessAI.kRookOpenFile, 33);
    ChessAI.resetEvalWeights();
    expect(ChessAI.kRookOpenFile, ChessAI.evalWeightDefaults['rookOpenFile']);

    // 默认表内所有键均可写、可还原（新增系数漏登记会在此失败）
    for (final entry in ChessAI.evalWeightDefaults.entries) {
      expect(
        ChessAI.applyEvalWeights({entry.key: entry.value + 1}),
        isEmpty,
        reason: '系数键 ${entry.key} 未接入 setter',
      );
    }
    ChessAI.resetEvalWeights();
    expect(ChessAI.applyEvalWeights(ChessAI.evalWeightDefaults), isEmpty);
  });
}
