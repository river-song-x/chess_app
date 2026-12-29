// 对局页三块易静默失准的行为回归：棋钟超时判负、沙盘退出复原、
// stateSync 重连校正。均经 game_page.dart 及其 part 分片新增的
// @visibleForTesting 接缝（debugSetClock / debugTickClock / debugEnterSandbox /
// debugExitSandbox / debugApplyStateSync）驱动真实逻辑，不复制判定分支。
import 'package:chess_app/core/chess_board.dart';
import 'package:chess_app/core/chess_model.dart';
import 'package:chess_app/pages/game_page.dart';
import 'package:chess_app/services/lan_server_service.dart';
import 'package:chess_app/widgets/board_metrics.dart';
import 'package:chess_app/widgets/chess_board_widget.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// 扫描棋盘返回指定色首个有合法走的着法 [起行,起列,终行,终列]；无则 null
List<int>? _firstLegal(ChessBoard board, ChessColor color) {
  for (int r = 0; r < 10; r++) {
    for (int c = 0; c < 9; c++) {
      final p = board.pieces[r][c];
      if (p == null || p.color != color) continue;
      final ms = board.getSafeLegalMoves(r, c);
      if (ms.isNotEmpty) return [r, c, ms.first.x, ms.first.y];
    }
  }
  return null;
}

/// 经棋盘真实坐标点选走一步（选中己子 → 点合法落点），沙盘内外通用
Future<void> _tapMove(WidgetTester tester, List<int> mv) async {
  final rect = tester.getRect(find.byType(ChessBoardWidget));
  final m = BoardMetrics.fromSize(rect.size);
  await tester.tapAt(rect.topLeft + m.intersectionCenter(mv[0], mv[1]));
  await tester.pump();
  await tester.tapAt(rect.topLeft + m.intersectionCenter(mv[2], mv[3]));
  await tester.pump();
}

/// 收尾：卸载页面（取消在途 ticker），并推进超过 SnackBar 时长以清掉其
/// 自动消退 Timer，避免测试结束时残留计时器
Future<void> _drain(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(seconds: 6));
  await tester.pumpAndSettle();
}

void main() {
  group('棋钟倒计时超时判负', () {
    testWidgets('对战时长池耗尽：当前行棋方超时 → 对手获胜、置终局', (tester) async {
      await tester.pumpWidget(const MaterialApp(home: ChessGamePage(isPvP: true)));
      await tester.pump();
      final dynamic st = tester.state(find.byType(ChessGamePage));

      // 轮红；红方总时长仅剩 3s，伪造上次 tick 距今 5s → 本次扣时后红耗尽
      st.debugSetClock(matchOn: true, redMs: 3000, blackMs: 3000000, tickBackMs: 5000);
      st.debugTickClock();
      await tester.pump();

      expect(find.textContaining('超时判负'), findsOneWidget);
      expect(find.text('黑方胜利！'), findsOneWidget);
      expect(st.debugIsGameOver as bool, isTrue);
      // 判负后红方读数归零、扣时高亮抹除（停钟末态 payer=null）
      expect(st.debugClockDisplay.redMs as int, 0);
      await _drain(tester);
    });

    testWidgets('单步时限耗尽：轮到谁没走完谁负（另一方时长不受牵连）', (tester) async {
      await tester.pumpWidget(const MaterialApp(home: ChessGamePage(isPvP: true)));
      await tester.pump();
      final dynamic st = tester.state(find.byType(ChessGamePage));

      // 仅开单步钟：红方单步剩 2s、墙钟增量 3s → 红单步超时判负
      st.debugSetClock(stepOn: true, stepMs: 2000, blackMs: 3000000, tickBackMs: 3000);
      st.debugTickClock();
      await tester.pump();

      expect(find.textContaining('超时判负'), findsOneWidget);
      expect(st.debugIsGameOver as bool, isTrue);
      await _drain(tester);
    });
  });

  group('沙盘退出复原实战态', () {
    testWidgets('沙盘内双方手走后退出：盘面与行方逐步 undo 回到进入点', (tester) async {
      await tester.pumpWidget(const MaterialApp(home: ChessGamePage(isPvP: true)));
      await tester.pump();
      final dynamic st = tester.state(find.byType(ChessGamePage));
      final board = st.debugBoard as ChessBoard;

      // 先走一步实战：红走 → 轮到黑，history=1，作为沙盘进入基点
      await _tapMove(tester, _firstLegal(board, ChessColor.red)!);
      expect(board.history.length, 1);
      expect(st.debugCurrentTurn as ChessColor, ChessColor.black);
      final committed = board.encodePieceSnapshot();

      // 进入沙盘：记录基点 ply=1、实战行棋方=黑
      st.debugEnterSandbox();
      await tester.pump();
      expect(st.debugInSandbox as bool, isTrue);

      // 沙盘内双方手走两步：黑 → 红，盘面被推演改动、行方随之变动
      await _tapMove(tester, _firstLegal(board, ChessColor.black)!);
      await _tapMove(tester, _firstLegal(board, ChessColor.red)!);
      expect(board.history.length, 3);
      expect(st.debugCurrentTurn as ChessColor, ChessColor.black);

      // 退出沙盘：undo 回进入点，盘面与行方（黑）自动复原
      st.debugExitSandbox();
      await tester.pumpAndSettle();

      expect(st.debugInSandbox as bool, isFalse);
      expect(board.history.length, 1, reason: '推演着法应被全部回退');
      expect(board.encodePieceSnapshot(), committed, reason: '盘面须逐格回到进入点');
      expect(st.debugCurrentTurn as ChessColor, ChessColor.black, reason: '行方交还进入时的实战方');
      await _drain(tester);
    });

    testWidgets('沙盘中棋钟触 10 秒线：自动退出回实战定夺（不混入沙盘着法）', (tester) async {
      await tester.pumpWidget(const MaterialApp(home: ChessGamePage(isPvP: true)));
      await tester.pump();
      final dynamic st = tester.state(find.byType(ChessGamePage));
      final board = st.debugBoard as ChessBoard;

      // 无钟时进入沙盘（绕过进入的 10 秒门禁），基点 ply=0、实战行棋方=红
      st.debugEnterSandbox();
      await tester.pump();
      expect(st.debugInSandbox as bool, isTrue);
      // 清空进入提示（含队列），避免其占用 messenger 使退盘提示排到队尾而始终不显
      tester
          .state<ScaffoldMessengerState>(find.byType(ScaffoldMessenger).first)
          .clearSnackBars();
      await tester.pumpAndSettle();

      // 进入后开钟并令扣时方（红）总时长剩 9s，墙钟增量 0.5s → 未耗尽但已入 10 秒线
      st.debugSetClock(matchOn: true, redMs: 9000, blackMs: 3000000, tickBackMs: 500);
      st.debugTickClock();
      // 渲染退盘提示（不 settle，否则会把 3s 时长的 SnackBar 直接跑完关掉）
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));

      expect(st.debugInSandbox as bool, isFalse, reason: '触线应自动退出沙盘');
      expect(find.textContaining('已自动退出沙盘'), findsOneWidget);
      expect(board.history.length, 0, reason: '退出即回退到进入基点');
      expect(st.debugIsGameOver as bool, isFalse, reason: '仅触线退沙盘，未超时判负');
      await _drain(tester);
    });
  });

  group('stateSync 重连校正', () {
    testWidgets('Host 权威全量同步：重建盘面/行方/棋钟并复位断线态', (tester) async {
      // 构造权威侧：初始快照 + 三步合法着（红-黑-红，落定后轮黑）
      final host = ChessBoard(mode: GameMode.normal);
      final layout = host.encodePieceSnapshot();
      final moves = <int>[];
      for (final color in [ChessColor.red, ChessColor.black, ChessColor.red]) {
        final mv = _firstLegal(host, color)!;
        moves.addAll(mv);
        host.makeMove(mv[0], mv[1], mv[2], mv[3]);
      }
      final settled = host.encodePieceSnapshot();
      final payload = <String, dynamic>{
        'protocol': LanServerService.kProtocolVersion,
        'layout': layout,
        'moves': moves,
        'redMs': 300000,
        'blackMs': 299000,
        'stepMs': 25000,
        'redTurn': false, // 3 手后轮黑
      };

      await tester.pumpWidget(
        const MaterialApp(
          home: ChessGamePage(
            isPvP: true,
            isOnline: true,
            onlineMatchOn: true,
            onlineStepOn: true,
          ),
        ),
      );
      await tester.pump();
      final dynamic st = tester.state(find.byType(ChessGamePage));

      // 模拟断线（Guest 侧回调）：置断线态，验证 stateSync 到达后被复位
      LanClientService.instance.onDisconnected?.call();
      await tester.pump();
      expect(st.debugDisconnected as bool, isTrue);

      st.debugApplyStateSync(payload);
      await tester.pump();

      final board = st.debugBoard as ChessBoard;
      expect(board.history.length, 3, reason: '按着法序列重放全程');
      expect(board.encodePieceSnapshot(), settled, reason: '重建盘面与权威侧逐格一致');
      expect(st.debugCurrentTurn as ChessColor, ChessColor.black);
      expect(st.debugDisconnected as bool, isFalse, reason: '收到全量同步即解除断线态');
      expect(st.debugClockDisplay.redMs as int, 300000);
      expect(st.debugClockDisplay.blackMs as int, 299000);
      expect(st.debugClockDisplay.stepMs as int, 25000);
      expect(find.textContaining('已与对手同步局面'), findsOneWidget);
      await _drain(tester);
    });

    testWidgets('协议版本不符的 stateSync 被拒绝：保持本机盘面不动', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: ChessGamePage(isPvP: true, isOnline: true),
        ),
      );
      await tester.pump();
      final dynamic st = tester.state(find.byType(ChessGamePage));
      final board = st.debugBoard as ChessBoard;
      final before = board.encodePieceSnapshot();
      final turnBefore = st.debugCurrentTurn as ChessColor;

      // protocol 与当前版本不符：即便 layout/moves 合法也应整体忽略
      st.debugApplyStateSync(<String, dynamic>{
        'protocol': LanServerService.kProtocolVersion + 99,
        'layout': List<int>.filled(360, 0),
        'moves': <int>[],
        'redTurn': true,
      });
      await tester.pump();

      expect(board.encodePieceSnapshot(), before, reason: '非法版本不得改写本机盘面');
      expect(st.debugCurrentTurn as ChessColor, turnBefore);
      expect(find.textContaining('已与对手同步局面'), findsNothing);
      await _drain(tester);
    });
  });
}
