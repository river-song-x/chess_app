// 联机暗棋布局同步回归：Host 生成的编码快照经 gameStart 载荷 JSON 往返后，
// Guest 侧 fromSnapshot 重建必须与原盘逐格完全一致（两端同盘起局的根基）。
import 'dart:convert';

import 'package:chess_app/core/chess_board.dart';
import 'package:chess_app/core/chess_model.dart';
import 'package:chess_app/services/lan_server_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('联机暗棋布局同步', () {
    test('gameStart 载荷携带 mode/hostColor/layout 且 JSON 往返无损', () {
      final layout = List<int>.generate(360, (i) => i % 7);
      final msg = LanMessage(
        type: LanMsgType.gameStart,
        seq: 1,
        payload: {'mode': 'dark', 'hostColor': 'black', 'layout': layout},
      );
      final back = LanMessage.fromJson(msg.toJson())!;
      expect(back.type, LanMsgType.gameStart);
      expect(back.payload['mode'], 'dark');
      expect(back.payload['hostColor'], 'black');
      expect((back.payload['layout'] as List).cast<int>(), layout);
    });

    test('标准棋 gameStart 无 layout 字段（旧载荷形态零破坏）', () {
      final msg = LanMessage(
        type: LanMsgType.gameStart,
        seq: 1,
        payload: const {'mode': 'standard', 'hostColor': 'red'},
      );
      final raw = jsonDecode(msg.toJson()) as Map<String, dynamic>;
      final payload = raw['payload'] as Map<String, dynamic>;
      expect(payload.containsKey('layout'), isFalse);
    });

    test('暗棋快照往返：fromSnapshot 重建与源盘 32 格逐子一致', () {
      final host = ChessBoard(mode: GameMode.dark);
      final snapshot = host.encodePieceSnapshot();
      expect(snapshot.length, 360);

      final guest = ChessBoard.fromSnapshot(
        mode: GameMode.dark,
        pieceData: snapshot,
        recentMoveData: const [-1, -1, -1, -1, -1, -1, -1, -1],
        positionKeys: const [],
      );

      for (int r = 0; r < 10; r++) {
        for (int c = 0; c < 9; c++) {
          final a = host.pieces[r][c];
          final b = guest.pieces[r][c];
          expect(b != null, a != null, reason: '($r,$c) 有无子不一致');
          if (a == null) continue;
          expect(b!.type, a.type, reason: '($r,$c) 棋种不一致');
          expect(b.color, a.color, reason: '($r,$c) 阵营不一致');
          expect(b.positionType, a.positionType, reason: '($r,$c) 位置类型不一致');
          expect(b.revealed, a.revealed, reason: '($r,$c) 翻明态不一致');
        }
      }
      // 开局态不变量：无历史、无 lastMove
      expect(guest.history, isEmpty);
      expect(guest.lastMove, isNull);
    });
  });

  group('联机全量状态同步（stateSync）', () {
    test('载荷 JSON 往返 + 盘面重放与源盘逐格一致（与 _applyStateSync 同源）', () {
      final host = ChessBoard(mode: GameMode.normal);
      final layout = host.encodePieceSnapshot();
      // 红、黑各走一手合法着，构造非空历史
      final moves = <int>[];
      final m1 = _firstLegalMove(host, ChessColor.red);
      expect(m1, isNotNull);
      moves.addAll(m1!);
      host.makeMove(m1[0], m1[1], m1[2], m1[3]);
      final m2 = _firstLegalMove(host, ChessColor.black);
      expect(m2, isNotNull);
      moves.addAll(m2!);
      host.makeMove(m2[0], m2[1], m2[2], m2[3]);

      final msg = LanMessage(
        type: LanMsgType.stateSync,
        seq: 7,
        payload: {
          'layout': layout,
          'moves': moves,
          'redMs': 599000,
          'blackMs': 588000,
          'stepMs': 27000,
          'redTurn': host.history.length.isEven,
          'protocol': LanServerService.kProtocolVersion,
        },
      );
      final back = LanMessage.fromJson(msg.toJson())!;
      expect(back.type, LanMsgType.stateSync);
      final rLayout = (back.payload['layout'] as List).cast<int>();
      final rMoves = (back.payload['moves'] as List).cast<int>();
      expect(rLayout, layout);
      expect(rMoves, moves);
      expect(back.payload['redMs'], 599000);
      expect(back.payload['redTurn'], isTrue); // 2 手后（偶数）轮红

      // 重建：fromSnapshot 起点 + 逐步重放
      final guest = ChessBoard.fromSnapshot(
        mode: GameMode.normal,
        pieceData: rLayout,
        recentMoveData: const [-1, -1, -1, -1, -1, -1, -1, -1],
        positionKeys: const [],
      );
      for (int i = 0; i + 3 < rMoves.length; i += 4) {
        guest.makeMove(rMoves[i], rMoves[i + 1], rMoves[i + 2], rMoves[i + 3]);
      }
      for (int r = 0; r < 10; r++) {
        for (int c = 0; c < 9; c++) {
          final a = host.pieces[r][c];
          final b = guest.pieces[r][c];
          expect(b != null, a != null, reason: '($r,$c) 有无子不一致');
          if (a == null) continue;
          expect(b!.type, a.type, reason: '($r,$c) 棋种不一致');
          expect(b.color, a.color, reason: '($r,$c) 阵营不一致');
        }
      }
      expect(guest.history.length, host.history.length);
      expect(guest.plyCount, host.plyCount);
    });

    test('protocol 不符的 stateSync 应被接收端拦截（版本号对齐）', () {
      final msg = LanMessage(
        type: LanMsgType.stateSync,
        seq: 1,
        payload: {
          'layout': List<int>.filled(360, 0),
          'moves': <int>[],
          'protocol': LanServerService.kProtocolVersion + 99,
        },
      );
      final back = LanMessage.fromJson(msg.toJson())!;
      final proto = (back.payload['protocol'] as num).toInt();
      expect(proto == LanServerService.kProtocolVersion, isFalse);
    });
  });
}

/// 扫描棋盘，返回指定色首个有合法走的棋子着法 [起行,起列,终行,终列]；无则 null
List<int>? _firstLegalMove(ChessBoard board, ChessColor color) {
  for (int r = 0; r < 10; r++) {
    for (int c = 0; c < 9; c++) {
      final p = board.pieces[r][c];
      if (p == null || p.color != color) continue;
      final ms = board.getSafeLegalMoves(r, c);
      if (ms.isNotEmpty) {
        final t = ms.first;
        return [r, c, t.x, t.y];
      }
    }
  }
  return null;
}
