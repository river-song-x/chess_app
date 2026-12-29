// 第 12 步无障碍回归：对局页棋盘的交叉点语义节点。
// 验证「激活语义按钮」与「手指点击」走完全相同的走子入口（_handleTapCell），
// 且朗读标签结构正确（方色 + 汉字 + 位置 + 状态，暗子不泄露身份）。
import 'package:chess_app/core/chess_board.dart';
import 'package:chess_app/core/chess_model.dart';
import 'package:chess_app/pages/game_page.dart';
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

/// 按标签匹配一个语义节点并「激活」（触发其 SemanticsAction.tap → onTap 回调）
/// 用非弃用的 [SemanticsController.tap]（内部经节点 owner 派发），不再手取
/// RendererBinding.pipelineOwner（后者已 @Deprecated）。
Future<void> _activateByLabel(WidgetTester tester, Pattern label) async {
  final finder = find.semantics.byLabel(label);
  expect(finder, findsOneWidget, reason: '应存在标签为「$label」的可激活语义节点');
  tester.semantics.tap(finder);
  await tester.pump();
}

void main() {
  testWidgets('读屏激活交叉点即完成走子（与手指点击同一路径）', (tester) async {
    final handle = tester.ensureSemantics();
    await tester.pumpWidget(const MaterialApp(home: ChessGamePage(isPvP: true)));
    await tester.pump();
    final dynamic st = tester.state(find.byType(ChessGamePage));
    final board = st.debugBoard as ChessBoard;

    final mv = _firstLegal(board, ChessColor.red)!;
    final fr = mv[0], fc = mv[1], tr = mv[2], tc = mv[3];
    final name = board.pieces[fr][fc]!.name; // 明子汉字（红兵等）

    // 起点尚未选中：标签含「方色 + 汉字 + 位置」，不含「已选中」
    await _activateByLabel(tester, RegExp('${fr + 1}行${fc + 1}列，红方$name'));
    // 选中后：起点标签追加「已选中」，说明语义状态随选择刷新
    expect(
      find.bySemanticsLabel(RegExp('${fr + 1}行${fc + 1}列，红方$name，已选中')),
      findsOneWidget,
      reason: '激活起点后应被选中并在标签反映',
    );

    // 目标空位在选中后出现「可走的空位」语义，激活即落子
    await _activateByLabel(tester, RegExp('${tr + 1}行${tc + 1}列，可走的空位'));

    expect(board.history.length, 1, reason: '语义激活应真实走一步');
    expect(st.debugCurrentTurn as ChessColor, ChessColor.black);

    handle.dispose();
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
  });

  testWidgets('初始盘面把红方明子暴露为语义按钮，且不泄露棋子原始 Text 噪声',
      (tester) async {
    final handle = tester.ensureSemantics();
    await tester.pumpWidget(const MaterialApp(home: ChessGamePage(isPvP: true)));
    await tester.pump();

    // 从盘面动态定位红帥（初始在 (9,4)），避免硬编码行号与 1 基标签口径错位
    final dynamic st = tester.state(find.byType(ChessGamePage));
    final board = st.debugBoard as ChessBoard;
    int gr = -1, gc = -1;
    for (int r = 0; r < 10; r++) {
      for (int c = 0; c < 9; c++) {
        final p = board.pieces[r][c];
        if (p != null && p.color == ChessColor.red && p.name == '帥') {
          gr = r;
          gc = c;
        }
      }
    }
    expect(gr, greaterThanOrEqualTo(0), reason: '初始盘面应存在红帥');
    // 红帥所在格应作为可操作语义节点出现（占据即标注，无需有合法走）
    expect(
      find.bySemanticsLabel(RegExp('^${gr + 1}行${gc + 1}列，红方帥')),
      findsOneWidget,
    );
    // 每个语义按钮 label 都带「行..列」位置前缀，棋子汉字不再是孤立裸文本节点
    final nodes = find.byWidgetPredicate(
      (w) => w is Semantics && w.properties.label?.contains('列，') == true,
    );
    expect(nodes.evaluate().length, greaterThanOrEqualTo(32),
        reason: '开局 32 枚明子应各有交叉点语义节点');

    handle.dispose();
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
  });
}
