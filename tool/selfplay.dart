// 引擎自弈 A/B 裁判（评估/搜索升级工程 P0 第二件套）。
//
// 用途：同一构建内红黑互搏（校验搜索自洽/回归），或两个构建（分支/开关
// 差异）各自跑出战绩再对比胜率——评估项改动是否涨棋，以这里为准，
// 不以"看起来更聪明"为准。
//
// 用法（纯 Dart 直跑，core 层已无 Flutter 依赖）：
//   dart run tool/selfplay.dart --games 20 --depth 4 --seed 7 [--tag vA]
//   [--eval off|all|king|coord|hang] 双方统一评估预设（P1 开关同码 A/B）
//   [--eval-red all --eval-black off] 头对头：一方新评估一方基线（须 --time 0）
// 判负口径与规则层一致：将死/困毙皆负（isCheckmated），
// 同一局面三现判和，半回合上限按剩余子力价值判（象棋实战无真正和棋，
// 这里的和是工程截断，统计里单列）。
//
// A/B 流程：改动前后各跑相同 --games/--seed，比 胜负差 与 平均每步耗时
// （评估变贵会吃搜索深度，两头都要看）。战绩接近 50% 时加大盘数再下结论。

import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:chess_app/core/chess_ai.dart';
import 'package:chess_app/core/chess_board.dart';
import 'package:chess_app/core/chess_model.dart';

/// 按预设名覆写 ChessAI 的评估开关（同码 A/B 的入口）。
/// P1：a=攻防计数图（地基），king=P1-b 王安全，coord=P1-c 协同，hang=P1-d 大子悬兵；
/// P2：phase=阶段感知，mob=机动性，pawn=兵型。
/// off=全关（回退原始评估：挂兵走 _isAttackedBy 老路径）；
/// 每个分支显式写全 7 个开关，避免逐着分色切换时残留上一预设的状态。
void applyEval(String name) {
  if (name == 'keep') return; // 不动，用编译期默认
  switch (name) {
    case 'off':
      ChessAI.kEvalAttackMap = false;
      ChessAI.kEvalKingSafety = false;
      ChessAI.kEvalCoordination = false;
      ChessAI.kEvalHangingMajor = false;
      ChessAI.kEvalPhase = false;
      ChessAI.kEvalMobility = false;
      ChessAI.kEvalPawnStructure = false;
    case 'all': // P1 四项全开（不含 P2）
      ChessAI.kEvalAttackMap = true;
      ChessAI.kEvalKingSafety = true;
      ChessAI.kEvalCoordination = true;
      ChessAI.kEvalHangingMajor = true;
      ChessAI.kEvalPhase = false;
      ChessAI.kEvalMobility = false;
      ChessAI.kEvalPawnStructure = false;
    case 'king':
      ChessAI.kEvalAttackMap = true;
      ChessAI.kEvalKingSafety = true;
      ChessAI.kEvalCoordination = false;
      ChessAI.kEvalHangingMajor = false;
      ChessAI.kEvalPhase = false;
      ChessAI.kEvalMobility = false;
      ChessAI.kEvalPawnStructure = false;
    case 'coord':
      ChessAI.kEvalAttackMap = true;
      ChessAI.kEvalKingSafety = false;
      ChessAI.kEvalCoordination = true;
      ChessAI.kEvalHangingMajor = false;
      ChessAI.kEvalPhase = false;
      ChessAI.kEvalMobility = false;
      ChessAI.kEvalPawnStructure = false;
    case 'hang':
      ChessAI.kEvalAttackMap = true;
      ChessAI.kEvalKingSafety = false;
      ChessAI.kEvalCoordination = false;
      ChessAI.kEvalHangingMajor = true;
      ChessAI.kEvalPhase = false;
      ChessAI.kEvalMobility = false;
      ChessAI.kEvalPawnStructure = false;
    case 'fixed': // P1 编译默认基线（显式写全，供分色头对头当基线）
      ChessAI.kEvalAttackMap = true;
      ChessAI.kEvalKingSafety = true;
      ChessAI.kEvalCoordination = true;
      ChessAI.kEvalHangingMajor = false;
      ChessAI.kEvalPhase = false;
      ChessAI.kEvalMobility = false;
      ChessAI.kEvalPawnStructure = false;
    case 'phase': // P1 默认基线 + P2-1
      ChessAI.kEvalAttackMap = true;
      ChessAI.kEvalKingSafety = true;
      ChessAI.kEvalCoordination = true;
      ChessAI.kEvalHangingMajor = false;
      ChessAI.kEvalPhase = true;
      ChessAI.kEvalMobility = false;
      ChessAI.kEvalPawnStructure = false;
    case 'mob': // P1 默认基线 + P2-2
      ChessAI.kEvalAttackMap = true;
      ChessAI.kEvalKingSafety = true;
      ChessAI.kEvalCoordination = true;
      ChessAI.kEvalHangingMajor = false;
      ChessAI.kEvalPhase = false;
      ChessAI.kEvalMobility = true;
      ChessAI.kEvalPawnStructure = false;
    case 'pawn': // P1 默认基线 + P2-3
      ChessAI.kEvalAttackMap = true;
      ChessAI.kEvalKingSafety = true;
      ChessAI.kEvalCoordination = true;
      ChessAI.kEvalHangingMajor = false;
      ChessAI.kEvalPhase = false;
      ChessAI.kEvalMobility = false;
      ChessAI.kEvalPawnStructure = true;
    case 'p2all': // P1 默认基线 + P2 三项全开
      ChessAI.kEvalAttackMap = true;
      ChessAI.kEvalKingSafety = true;
      ChessAI.kEvalCoordination = true;
      ChessAI.kEvalHangingMajor = false;
      ChessAI.kEvalPhase = true;
      ChessAI.kEvalMobility = true;
      ChessAI.kEvalPawnStructure = true;
    default:
      stderr.writeln(
        '未知 --eval 预设: $name'
        '（可用 off|all|king|coord|hang|fixed|phase|mob|pawn|p2all|keep）',
      );
      exit(2);
  }
}

/// 解析 `key=v1,key2=v2` 权重覆写串
Map<String, int> _parseWeights(String raw) {
  final result = <String, int>{};
  for (final part in raw.split(',')) {
    final item = part.trim();
    if (item.isEmpty) continue;
    final kv = item.split('=');
    if (kv.length != 2) {
      stderr.writeln('--weights 条目须为 key=value: $item');
      exit(2);
    }
    final key = kv[0].trim();
    final value = int.tryParse(kv[1].trim());
    if (value == null) {
      stderr.writeln('--weights 系数值须为整数: $item');
      exit(2);
    }
    result[key] = value;
  }
  return result;
}

/// 校验权重键名存在（对应 ChessAI.evalWeightDefaults）
void _validateWeights(String label, Map<String, int> weights) {
  for (final key in weights.keys) {
    if (!ChessAI.evalWeightDefaults.containsKey(key)) {
      stderr.writeln(
        '$label 未知系数键: $key'
        '（可用: ${ChessAI.evalWeightDefaults.keys.join(', ')}）',
      );
      exit(2);
    }
  }
}

/// 应用某一方的评估配置：预设开关 + 全局权重 + 分色权重
void _applySideEval(
  String preset,
  Map<String, int> sideWeights,
  Map<String, int> globalWeights,
) {
  applyEval(preset);
  ChessAI.resetEvalWeights();
  if (globalWeights.isNotEmpty) ChessAI.applyEvalWeights(globalWeights);
  if (sideWeights.isNotEmpty) ChessAI.applyEvalWeights(sideWeights);
}

class _Opts {
  int games = 10;
  int depth = 4;
  int timeMs = 0; // 0 = 不限时（确定性优先）
  int maxPlies = 240; // 半回合上限（工程截断）
  int seed = 7;
  String tag = 'run';
  bool quiet = true; // 静音引擎逐层日志
  bool ok = true;
  bool swapColors = false; // 双开：同一对局 seed 红黑互换各下一局（A/B 消先后手偏置）

  // 评估开关：global 为 --eval（双方同预设）；red/black 为头对头分色覆写，
  // 若给出则优先于 global，并在每步落子前按当行方切换
  String evalGlobal = 'keep';
  String evalRed = 'keep';
  String evalBlack = 'keep';

  // 评估系数覆写：global 对所有方生效，red/black 为分色覆写（逐着切换）
  final Map<String, int> weightsGlobal = {};
  final Map<String, int> weightsRed = {};
  final Map<String, int> weightsBlack = {};

  bool get asymmetricEval =>
      evalRed != 'keep' ||
      evalBlack != 'keep' ||
      weightsRed.isNotEmpty ||
      weightsBlack.isNotEmpty;

  int _intArg(String flag, String v) {
    final n = int.tryParse(v);
    if (n == null) {
      stderr.writeln('参数 $flag 需要整数: $v');
      ok = false;
      return 0;
    }
    return n;
  }

  _Opts.parse(List<String> args) {
    for (int i = 0; i < args.length; i++) {
      final flag = args[i];
      if (flag == '--verbose') {
        quiet = false;
        continue;
      }
      if (flag == '--swap') {
        swapColors = true;
        continue;
      }
      if (i + 1 >= args.length) {
        stderr.writeln('参数缺值: $flag');
        ok = false;
        break;
      }
      final v = args[++i];
      switch (flag) {
        case '--games':
          games = _intArg(flag, v);
        case '--depth':
          depth = _intArg(flag, v);
        case '--time':
          timeMs = _intArg(flag, v);
        case '--max-plies':
          maxPlies = _intArg(flag, v);
        case '--seed':
          seed = _intArg(flag, v);
        case '--tag':
          tag = v;
        case '--eval':
          evalGlobal = v;
        case '--eval-red':
          evalRed = v;
        case '--eval-black':
          evalBlack = v;
        case '--weights':
          weightsGlobal.addAll(_parseWeights(v));
        case '--weights-red':
          weightsRed.addAll(_parseWeights(v));
        case '--weights-black':
          weightsBlack.addAll(_parseWeights(v));
        default:
          stderr.writeln('未知参数: $flag');
          ok = false;
      }
    }
    // 头对头模式：未显式指定的一侧落到 global（未给 global 时，
    // 若另一端给了预设则取 off 基线；仅在给权重时取 keep 默认基线），
    // 否则会静默沿用编译默认值，A/B 语义不确定
    if (asymmetricEval) {
      final hasExplicitPreset = evalRed != 'keep' || evalBlack != 'keep';
      final fallback = evalGlobal != 'keep'
          ? evalGlobal
          : (hasExplicitPreset ? 'off' : 'keep');
      if (evalRed == 'keep') evalRed = fallback;
      if (evalBlack == 'keep') evalBlack = fallback;
    }
  }
}

void main(List<String> rawArgs) {
  final opts = _Opts.parse(rawArgs);
  if (!opts.ok) {
    stderr.writeln(
      '用法: dart run tool/selfplay.dart '
      '[--games N] [--depth D] [--time MS] [--max-plies P] [--seed S] '
      '[--tag NAME] [--verbose]\n'
      '     --eval off|all|king|coord|hang|fixed|phase|mob|pawn|p2all|keep'
      '   双方统一预设评估开关\n'
      '     --eval-red P --eval-black P        头对头分色预设（A/B 用，'
      '优先于 --eval）\n'
      '     --swap                             双开：同一 seed 红黑互换各下一局'
      '（须偶数 --games 且 --time 0）\n'
      '     --weights k=v,...                  覆写评估系数（全局，可用键见 '
      'ChessAI.evalWeightDefaults）\n'
      '     --weights-red k=v,... / --weights-black k=v,...'
      '  分色系数覆写（须 --time 0）',
    );
    exit(2);
  }
  _validateWeights('--weights', opts.weightsGlobal);
  _validateWeights('--weights-red', opts.weightsRed);
  _validateWeights('--weights-black', opts.weightsBlack);
  if (opts.swapColors) {
    if (!opts.asymmetricEval) {
      stderr.writeln('--swap 仅用于分色头对头 A/B（需 --eval-red/--weights-red 等）');
      exit(2);
    }
    if (opts.games.isOdd) {
      stderr.writeln('--swap 须配合偶数 --games（红黑成对）');
      exit(2);
    }
  }
  if (opts.asymmetricEval && opts.timeMs > 0) {
    stderr.writeln(
      '头对头 --eval-red/--eval-black/--weights-red/--weights-black '
      '须配合 --time 0（确定性）',
    );
    exit(2);
  }
  if (!opts.asymmetricEval) {
    _applySideEval(opts.evalGlobal, const {}, opts.weightsGlobal);
  }
  // 引擎 _log 走 print：Zone 里吞掉，只保留战绩输出（--verbose 关闭静音）
  final spec = opts.quiet
      ? ZoneSpecification(print: (self, parent, zone, line) {})
      : null;
  runZoned(() => _run(opts), zoneSpecification: spec);
}

void _run(_Opts opts) {
  int redWins = 0, blackWins = 0, draws = 0;
  int totalPlies = 0;
  final watch = Stopwatch();
  // 换边 A/B 的 A 方视角统计（A 方 = --eval-red/--weights-red 配置；
  // 双开奇数局 A 方执黑，偶数局 A 方执红）
  int candWins = 0, candLosses = 0;
  int candRedGames = 0, candRedWins = 0;
  int candBlackGames = 0, candBlackWins = 0;

  for (int g = 0; g < opts.games; g++) {
    final board = ChessBoard();
    // 双开：奇数局互换红黑配置（同一 pair 共享 seed，消除先后手偏置）
    final swapThisGame = opts.swapColors && g.isOdd;
    final redPreset = swapThisGame ? opts.evalBlack : opts.evalRed;
    final blackPreset = swapThisGame ? opts.evalRed : opts.evalBlack;
    final redWeights = swapThisGame ? opts.weightsBlack : opts.weightsRed;
    final blackWeights = swapThisGame ? opts.weightsRed : opts.weightsBlack;
    final candidateColor = opts.asymmetricEval
        ? (swapThisGame ? ChessColor.black : ChessColor.red)
        : null;
    ChessColor turn = ChessColor.red;
    String? verdict;
    int ply = 0;
    for (; ply < opts.maxPlies; ply++) {
      // 每着的 rng 由 (seed, 对局号, 手数) 决定：整局可精确复现；
      // 双开成对局共用 pair 号，使红黑互换的两局开局随机序列一致
      final seedGame = opts.swapColors ? g ~/ 2 : g;
      final rng = Random(opts.seed * 1000003 + seedGame * 1009 + ply);
      if (opts.asymmetricEval) {
        // 头对头：落子前按当行方切开关与系数（静态量，逐着切换无竞态）
        final isRed = turn == ChessColor.red;
        _applySideEval(
          isRed ? redPreset : blackPreset,
          isRed ? redWeights : blackWeights,
          opts.weightsGlobal,
        );
      }
      watch.start();
      final move = ChessAI.getBestMoveTimed(
        board,
        turn,
        maxDepth: opts.depth,
        timeLimitMs: opts.timeMs,
        rng: rng,
      );
      watch.stop();
      if (move == null) break; // 无着可走（将死/困毙方负）
      board.makeMove(move.from.x, move.from.y, move.to.x, move.to.y);
      turn = turn == ChessColor.red ? ChessColor.black : ChessColor.red;
      // 局面重三判和（行棋后检查）：重复局面检测用 48 位哈希
      final keys = board.getRecentPositionKeys(60);
      final keyNow = board.computeHash();
      if (keys.where((k) => k == keyNow).length >= 2) {
        verdict = '和(重复局面)';
        draws++;
        break;
      }
      if (ply + 1 == opts.maxPlies) {
        // 工程截断：按剩余子力判
        final mat = _materialScore(board);
        verdict = mat > 0
            ? '和(半回合上限,红多子$mat)'
            : mat < 0
            ? '和(半回合上限,黑多子${-mat})'
            : '和(半回合上限,均势)';
        draws++;
        break;
      }
    }
    // 循环自然结束或因 break：若还没判出，则当前行棋方无着=负
    verdict ??= '';
    if (verdict == '') {
      final stuck = board.isCheckmated(turn);
      if (!stuck) {
        verdict = '和(达半回合上限)';
        draws++;
      } else if (turn == ChessColor.red) {
        verdict = '黑胜';
        blackWins++;
      } else {
        verdict = '红胜';
        redWins++;
      }
    }
    totalPlies += ply;
    // 换边 A/B：按 A 方实际执色统计胜负（候选胜率分母仅计分出胜负局）
    if (candidateColor != null) {
      final candIsRed = candidateColor == ChessColor.red;
      final candWon =
          (candIsRed && verdict == '红胜') || (!candIsRed && verdict == '黑胜');
      final candLost =
          (candIsRed && verdict == '黑胜') || (!candIsRed && verdict == '红胜');
      if (candIsRed) {
        candRedGames++;
      } else {
        candBlackGames++;
      }
      if (candWon) {
        candWins++;
        if (candIsRed) {
          candRedWins++;
        } else {
          candBlackWins++;
        }
      } else if (candLost) {
        candLosses++;
      }
    }
    stdout.writeln(
      '对局 ${g + 1}: $verdict（${ply + 1} 半步, '
      '累计 ${watch.elapsedMilliseconds}ms）',
    );
  }

  final decided = redWins + blackWins;
  stdout.writeln(
    '—— [${opts.tag}] 红先 ${opts.games} 局 depth=${opts.depth} '
    'seed=${opts.seed} ——',
  );
  stdout.writeln(
    '红胜 $redWins / 黑胜 $blackWins / 和 $draws'
    '${decided > 0 ? '  先手胜率 ${(redWins / decided * 100).toStringAsFixed(1)}%' : ''}',
  );
  if (opts.swapColors && opts.asymmetricEval) {
    final candDecided = candWins + candLosses;
    stdout.writeln('—— 换边 A/B（A=--eval-red/--weights-red 配置，红黑双开）——');
    stdout.writeln(
      'A 胜 $candWins / 基线胜 $candLosses / 和 $draws'
      '${candDecided > 0 ? '  A 胜率 ${(candWins / candDecided * 100).toStringAsFixed(1)}%' : ''}'
      '（门槛 53%）',
    );
    stdout.writeln(
      'A 执红 $candRedWins/$candRedGames 胜，'
      'A 执黑 $candBlackWins/$candBlackGames 胜',
    );
  }
  stdout.writeln(
    '平均对局长度 ${(totalPlies / opts.games).toStringAsFixed(1)} 半步, '
    '总搜索耗时 ${(watch.elapsedMilliseconds / 1000).toStringAsFixed(1)}s, '
    '平均每半步 ${(watch.elapsedMilliseconds / max(1, totalPlies)).toStringAsFixed(1)}ms',
  );
}

/// 红方正数、黑方负数的剩余子力分（将/帅不计）
int _materialScore(ChessBoard board) {
  int score = 0;
  for (int r = 0; r < 10; r++) {
    for (int c = 0; c < 9; c++) {
      final p = board.pieces[r][c];
      if (p == null || p.type == ChessType.king) continue;
      final v = ChessAI.pieceBaseValues[p.type] ?? 0;
      score += p.color == ChessColor.red ? v : -v;
    }
  }
  return score;
}
