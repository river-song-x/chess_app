// 局域网 P2P 对战服务（dart:io 零依赖方案）
// 基于平台抽象层（lan_ws/），原生端用 dart:io HttpServer + WebSocketTransformer，
// Web 端仅支持客户端连接（dart:html WebSocket）。
// 同 WiFi 下的设备（手机/电脑浏览器）主动连接即可开始对局。

// _server 与 _handleHttpRequest(request) 是条件导入下的跨平台类型：原生端是
// dart:io 的 HttpServer/HttpRequest，Web 端为空桩（无 listen/close/uri/response
// 成员）。静态定型会破坏 Web 编译，故有意保留 dynamic 调用，豁免本文件的
// avoid_dynamic_calls（见 analysis_options 第 9 步加强）。
// ignore_for_file: avoid_dynamic_calls

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'app_version_service.dart';
import 'lan_ws/lan_ws.dart';

// ───────────────────────── 消息协议 ─────────────────────────

/// 局域网对战消息类型
enum LanMsgType {
  handshake, // 连接建立后首包：交换角色（host/guest）、执子颜色、协议版本
  ready, // 房间阶段：准备/取消准备（payload.ready: bool）
  roomRejoin, // 房间阶段：告知对方自己（重）进入房间，对方应回推自身就绪态
  roomConfig, // 房间阶段：Host 广播对局配置（payload.mode / payload.hostColor），Guest 只读同步
  gameStart, // 房间阶段：双方就绪后由 Host 发送，载荷携带最终配置，两边同时跳转开局
  move, // 一步着法（ICCS 格式：4 字符起终点，如 "h2e2"）
  resign, // 认输
  drawOffer, // 求和
  drawAccept, // 接受求和
  drawReject, // 拒绝求和
  undoRequest, // 悔棋请求（联机时需对手确认）
  undoAccept, // 同意悔棋
  undoReject, // 拒绝悔棋
  stateSync, // 全量状态同步（悔棋竞态/断线重连兜底）：开局快照 + 完整着法 + 棋钟 + 行方
  ack, // 通用确认（携带 seq）
  error, // 错误通知（非法着法等）
  chat, // 预留：简短文字聊天
}

/// 一条已解析的局域网对战消息
class LanMessage {
  final LanMsgType type;
  final int seq; // 消息序号，递增防重/防丢
  final Map<String, dynamic> payload; // 消息体（move → iccs, handshake → color 等）
  final DateTime timestamp;

  LanMessage({
    required this.type,
    required this.seq,
    required this.payload,
    DateTime? timestamp,
  }) : timestamp = timestamp ?? DateTime.now();

  /// 序列化为 JSON 字符串（通过 WebSocket 发送）
  String toJson() => jsonEncode({
    'type': type.name,
    'seq': seq,
    'payload': payload,
    'ts': timestamp.millisecondsSinceEpoch,
  });

  /// 从 JSON 字符串解析；格式非法返回 null
  static LanMessage? fromJson(String raw) {
    try {
      final map = jsonDecode(raw) as Map<String, dynamic>;
      final typeName = map['type'] as String;
      final type = LanMsgType.values.firstWhere(
        (t) => t.name == typeName,
        orElse: () => LanMsgType.error,
      );
      return LanMessage(
        type: type,
        seq: (map['seq'] as num?)?.toInt() ?? 0,
        payload: (map['payload'] as Map<String, dynamic>?) ?? {},
        timestamp: DateTime.fromMillisecondsSinceEpoch(
          (map['ts'] as num?)?.toInt() ?? 0,
        ),
      );
    } catch (_) {
      return null;
    }
  }
}

// ───────────────────────── 连接状态 ─────────────────────────

/// 局域网对战连接阶段
enum LanPhase {
  idle, // 未启动
  listening, // 已开服务，等待对手连接
  connected, // 对手已连入，对局进行中
  disconnected, // 对手断线（可等待重连）
  closed, // 房间已关闭
}

// ───────────────────────── 核心服务 ─────────────────────────

/// 局域网 WebSocket 对战服务（单例，同一时刻只维护一个房间）
/// 仅原生平台可开房间（Web 端 [start] 会抛 UnsupportedError）。
/// 用法：
///   1. `await LanServerService.instance.start()` 开房间
///   2. 等待 phase 变为 connected
///   3. 用 `sendMove(iccs)` 等着法接口发送消息
///   4. 通过 [onMessage] 回调接收对手消息
///   5. `stop()` 关闭房间
class LanServerService extends ChangeNotifier {
  LanServerService._();
  static final LanServerService instance = LanServerService._();

  // ─── 配置 ───

  /// 默认监听端口
  static const int kDefaultPort = 52100;

  /// 协议版本，握手时校验（v2：新增 roomConfig 与 gameStart 载荷，与 v1 互不兼容）
  static const int kProtocolVersion = 2;

  /// 断线重连等待时间（秒）
  static const int kReconnectTimeoutSec = 60;

  // ─── 内部状态 ───

  dynamic _server; // PlatformHttpServer on native, unused on Web
  PlatformWebSocket? _socket;
  StreamSubscription? _wsSub;

  LanPhase _phase = LanPhase.idle;
  int _port = kDefaultPort;
  int _sendSeq = 0;

  Timer? _reconnectTimer;

  // ─── 公开属性 ───

  LanPhase get phase => _phase;
  bool get isConnected => _phase == LanPhase.connected;
  int get port => _port;
  List<String> localIPs = [];

  /// 当前平台是否支持开房间（服务端）
  bool get supportsServer => PlatformWebSocket.supportsServer;

  // ─── 回调 ───

  void Function(LanMessage msg)? onMessage;
  void Function()? onConnected;
  void Function()? onDisconnected;

  // ─── 启动 / 停止 ───

  /// 启动局域网服务，在 [port] 端口监听 WebSocket 连接。
  /// Web 端调用将抛出 UnsupportedError。
  Future<int> start({int port = kDefaultPort}) async {
    if (!PlatformWebSocket.supportsServer) {
      throw UnsupportedError('Web 平台不支持开房间，仅可加入房间');
    }
    stop();
    localIPs = await PlatformWebSocket.getLocalIPs();
    _port = port;

    // 端口冲突时自动递增
    for (int attempt = 0; attempt < 5; attempt++) {
      try {
        _server = await platformBindServer('0.0.0.0', _port);
        break;
      } catch (_) {
        _port++;
        if (attempt == 4) rethrow;
      }
    }

    _server.listen(
      _handleHttpRequest,
      onError: (e) => debugPrint('LanServer: HttpServer error: $e'),
    );

    _setPhase(LanPhase.listening);
    return _port;
  }

  /// 关闭服务、断开连接、清理资源
  void stop() {
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _wsSub?.cancel();
    _wsSub = null;
    _socket?.close();
    _socket = null;
    _server?.close(force: true);
    _server = null;
    _sendSeq = 0;
    _setPhase(LanPhase.idle);
  }

  // ─── 发送消息 ───

  void sendReady({bool ready = true}) =>
      _send(LanMsgType.ready, {'ready': ready});
  void sendRoomRejoin() => _send(LanMsgType.roomRejoin, {});

  /// 广播对局配置（仅 Host 调用）：mode: standard/dark/banqi，hostColor: 房主执子色；
  /// 棋钟配置（matchOn/stepOn/matchMinutes/stepSeconds）以 Host 本机设置为权威同步给 Guest
  void sendRoomConfig({
    required String mode,
    required String hostColor,
    required bool matchOn,
    required bool stepOn,
    required int matchMinutes,
    required int stepSeconds,
  }) => _send(LanMsgType.roomConfig, {
    'mode': mode,
    'hostColor': hostColor,
    'matchOn': matchOn,
    'stepOn': stepOn,
    'matchMinutes': matchMinutes,
    'stepSeconds': stepSeconds,
  });

  /// 开局指令：载荷携带最终配置，接收侧以此为执子/模式/棋钟权威（覆盖面板显示态）；
  /// 暗棋模式额外携带 layout（Host 生成的 360 格编码快照，两端同盘起局）
  void sendGameStart({
    String mode = 'standard',
    String hostColor = 'red',
    List<int>? layout,
    bool matchOn = false,
    bool stepOn = false,
    int matchMinutes = 10,
    int stepSeconds = 30,
  }) => _send(LanMsgType.gameStart, {
    'mode': mode,
    'hostColor': hostColor,
    'layout': ?layout,
    'matchOn': matchOn,
    'stepOn': stepOn,
    'matchMinutes': matchMinutes,
    'stepSeconds': stepSeconds,
  });

  void sendMove(String iccs) => _send(LanMsgType.move, {'iccs': iccs});
  void sendResign() => _send(LanMsgType.resign, {});
  void sendDrawOffer() => _send(LanMsgType.drawOffer, {});
  void sendDrawAccept() => _send(LanMsgType.drawAccept, {});
  void sendDrawReject() => _send(LanMsgType.drawReject, {});

  /// 悔棋请求：与本地人人对战一致，默认恒退 1 个半着（撤回盘面最后一手）
  void sendUndoRequest({int plyCount = 1}) =>
      _send(LanMsgType.undoRequest, {'plyCount': plyCount});
  void sendUndoAccept() => _send(LanMsgType.undoAccept, {});
  void sendUndoReject() => _send(LanMsgType.undoReject, {});

  /// 全量状态同步（悔棋竞态 / 断线重连兜底）：发送方为盘面权威，接收方据此
  /// 重建棋盘与棋钟。[layout]=开局棋子快照（encodePieceSnapshot 360 元），
  /// [moves]=自开局起每步 [起行,起列,终行,终列] 展平，[redMs]/[blackMs]=
  /// 双方对战剩余毫秒，[stepMs]=单步剩余毫秒，[redTurn]=当前是否红方行棋
  void sendStateSync({
    required List<int> layout,
    required List<int> moves,
    required int redMs,
    required int blackMs,
    required int stepMs,
    required bool redTurn,
  }) => _send(LanMsgType.stateSync, {
    'layout': layout,
    'moves': moves,
    'redMs': redMs,
    'blackMs': blackMs,
    'stepMs': stepMs,
    'redTurn': redTurn,
    'protocol': kProtocolVersion,
  });

  // ─── 内部实现 ───

  void _handleHttpRequest(dynamic request) async {
    // /ping 健康检查（调试用）
    if (request.uri.path == '/ping') {
      request.response
        ..headers.set('Content-Type', 'application/json')
        ..write(jsonEncode({'status': 'ok', 'port': _port}))
        ..close();
      return;
    }

    if (!platformIsWsUpgrade(request)) {
      request.response
        ..statusCode = 404
        ..write('Connect via WebSocket to ws://this-host:$_port/ws')
        ..close();
      return;
    }

    // 已有连接时拒绝新连接
    if (_socket != null && _phase == LanPhase.connected) {
      final ws = await platformUpgradeWs(request);
      ws.send(jsonEncode({
        'type': 'error',
        'seq': 0,
        'payload': {'reason': 'room_full'},
      }));
      await ws.close();
      return;
    }

    try {
      _socket = await platformUpgradeWs(request);
    } catch (e) {
      debugPrint('LanServer: WebSocket upgrade failed: $e');
      return;
    }

    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _setPhase(LanPhase.connected);

    // 握手（color 为遗留字段恒 'red'，真实执子/模式由 roomConfig 与 gameStart 载荷权威下发；
    // appVersion/buildNumber 供对方展示具体包版本）
    _send(LanMsgType.handshake, {
      'role': 'host',
      'protocol': kProtocolVersion,
      'color': 'red',
      'appVersion': AppVersion.version,
      'buildNumber': AppVersion.build,
    });

    onConnected?.call();

    _wsSub = _socket!.messages.listen(
      (data) {
        final msg = LanMessage.fromJson(data);
        if (msg != null) onMessage?.call(msg);
      },
      onDone: _handleDisconnect,
      onError: (e) {
        debugPrint('LanServer: WebSocket error: $e');
        _handleDisconnect();
      },
      cancelOnError: true,
    );
  }

  void _handleDisconnect() {
    if (_phase == LanPhase.closed || _phase == LanPhase.idle) return;
    _wsSub?.cancel();
    _wsSub = null;
    _socket = null;
    _setPhase(LanPhase.disconnected);
    onDisconnected?.call();

    _reconnectTimer = Timer(
      Duration(seconds: kReconnectTimeoutSec),
      () => _setPhase(LanPhase.closed),
    );
  }

  void _send(LanMsgType type, Map<String, dynamic> payload) {
    if (_socket == null) return;
    _sendSeq++;
    final msg = LanMessage(type: type, seq: _sendSeq, payload: payload);
    try {
      _socket!.send(msg.toJson());
    } catch (e) {
      debugPrint('LanServer: send failed: $e');
      _handleDisconnect();
    }
  }

  void _setPhase(LanPhase p) {
    _phase = p;
    notifyListeners();
  }
}

// ───────────────────────── 客户端（Joiner） ─────────────────────────

/// 局域网客户端服务：作为 Guest 主动连接 Host 的 WebSocket 服务。
/// 可在原生平台和 Web 平台运行。
class LanClientService extends ChangeNotifier {
  LanClientService._();
  static final LanClientService instance = LanClientService._();

  PlatformWebSocket? _socket;
  StreamSubscription? _wsSub;
  LanPhase _phase = LanPhase.idle;
  int _sendSeq = 0;

  // 断线自动重连：记住最近连接目标，在 Host 的宽限窗口内退避重试
  Timer? _reconnectTimer;
  int _reconnectAttempts = 0;
  String? _lastHost;
  int _lastPort = 0;
  String _lastAppVersion = '';
  int _lastBuild = 0;
  bool _manualClose = false;

  LanPhase get phase => _phase;
  bool get isConnected => _phase == LanPhase.connected;

  void Function(LanMessage msg)? onMessage;
  void Function(Map<String, dynamic> handshake)? onHandshake;
  void Function()? onDisconnected;
  void Function()? onConnected; // 重连成功后回调（对局页据此等待 Host 全量同步）

  /// 连接到 Host：[host] 为 IP 地址，[port] 为端口；连接成功后回报一条
  /// guest 握手（携带本机协议与包版本），供 Host 侧双向校验版本一致性
  Future<void> connect(
    String host,
    int port, {
    String appVersion = '',
    int buildNumber = 0,
  }) async {
    disconnect();
    // 记住目标与版本，供断线自动重连复用（disconnect 已置 _manualClose，此处复位）
    _lastHost = host;
    _lastPort = port;
    _lastAppVersion = appVersion;
    _lastBuild = buildNumber;
    _manualClose = false;
    _reconnectAttempts = 0;
    _setPhase(LanPhase.listening);
    try {
      final url = 'ws://$host:$port/ws';
      _socket = await PlatformWebSocket.connect(url);
      _setPhase(LanPhase.connected);
      _bindSocket(_socket!);
    } catch (e) {
      _setPhase(LanPhase.idle);
      rethrow;
    }
  }

  void disconnect() {
    _manualClose = true;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _reconnectAttempts = 0;
    _wsSub?.cancel();
    _wsSub = null;
    _socket?.close();
    _socket = null;
    _sendSeq = 0;
    _setPhase(LanPhase.idle);
  }

  void _handleDisconnect() {
    _wsSub?.cancel();
    _wsSub = null;
    _socket = null;
    _setPhase(LanPhase.disconnected);
    onDisconnected?.call();
    // 非主动关闭且曾连接过：进入退避重连（Host 端 60 秒宽限内可复连）
    if (!_manualClose && _lastHost != null) {
      _scheduleReconnect();
    }
  }

  /// 绑定 socket 消息流并回报 guest 握手（首连与每次重连共用）
  void _bindSocket(PlatformWebSocket ws) {
    _wsSub = ws.messages.listen(
      (data) {
        final msg = LanMessage.fromJson(data);
        if (msg == null) return;
        if (msg.type == LanMsgType.handshake) {
          onHandshake?.call(msg.payload);
        } else {
          onMessage?.call(msg);
        }
      },
      onDone: _handleDisconnect,
      onError: (e) {
        debugPrint('LanClient: error: $e');
        _handleDisconnect();
      },
      cancelOnError: true,
    );
    // 回报 guest 握手：Host 据此校验版本并在重连时触发全量同步
    _send(LanMsgType.handshake, {
      'role': 'guest',
      'protocol': LanServerService.kProtocolVersion,
      'appVersion': _lastAppVersion,
      'buildNumber': _lastBuild,
    });
  }

  /// 断线后退避重连：1→5 秒递增间隔，最多 8 次；成功则重新绑定并回调
  /// onConnected（对局页据此等待 Host 的全量状态同步校正盘面）
  void _scheduleReconnect() {
    _reconnectTimer?.cancel();
    _reconnectAttempts++;
    if (_reconnectAttempts > 8) return;
    final delaySec = _reconnectAttempts > 5 ? 5 : _reconnectAttempts;
    _reconnectTimer = Timer(Duration(seconds: delaySec), () async {
      if (_manualClose || _lastHost == null) return;
      try {
        final ws = await PlatformWebSocket.connect(
          'ws://$_lastHost:$_lastPort/ws',
        );
        _socket = ws;
        _setPhase(LanPhase.connected);
        _reconnectAttempts = 0;
        _bindSocket(ws);
        onConnected?.call();
      } catch (_) {
        _socket = null;
        _scheduleReconnect();
      }
    });
  }

  void sendReady({bool ready = true}) =>
      _send(LanMsgType.ready, {'ready': ready});
  void sendRoomRejoin() => _send(LanMsgType.roomRejoin, {});

  /// 客户端侧对称接口（正常流程仅 Host 发配置；保留以对称，不裁断房间归属）
  void sendRoomConfig({
    required String mode,
    required String hostColor,
    required bool matchOn,
    required bool stepOn,
    required int matchMinutes,
    required int stepSeconds,
  }) => _send(LanMsgType.roomConfig, {
    'mode': mode,
    'hostColor': hostColor,
    'matchOn': matchOn,
    'stepOn': stepOn,
    'matchMinutes': matchMinutes,
    'stepSeconds': stepSeconds,
  });
  void sendGameStart({
    String mode = 'standard',
    String hostColor = 'red',
    bool matchOn = false,
    bool stepOn = false,
    int matchMinutes = 10,
    int stepSeconds = 30,
  }) => _send(LanMsgType.gameStart, {
    'mode': mode,
    'hostColor': hostColor,
    'matchOn': matchOn,
    'stepOn': stepOn,
    'matchMinutes': matchMinutes,
    'stepSeconds': stepSeconds,
  });
  void sendMove(String iccs) => _send(LanMsgType.move, {'iccs': iccs});
  void sendResign() => _send(LanMsgType.resign, {});
  void sendDrawOffer() => _send(LanMsgType.drawOffer, {});
  void sendDrawAccept() => _send(LanMsgType.drawAccept, {});
  void sendDrawReject() => _send(LanMsgType.drawReject, {});

  /// 悔棋请求：默认恒退 1 个半着（同 Host 侧语义）
  void sendUndoRequest({int plyCount = 1}) =>
      _send(LanMsgType.undoRequest, {'plyCount': plyCount});
  void sendUndoAccept() => _send(LanMsgType.undoAccept, {});
  void sendUndoReject() => _send(LanMsgType.undoReject, {});

  /// 全量状态同步（对称接口；正常仅 Host 权威广播，保留以对称）
  void sendStateSync({
    required List<int> layout,
    required List<int> moves,
    required int redMs,
    required int blackMs,
    required int stepMs,
    required bool redTurn,
  }) => _send(LanMsgType.stateSync, {
    'layout': layout,
    'moves': moves,
    'redMs': redMs,
    'blackMs': blackMs,
    'stepMs': stepMs,
    'redTurn': redTurn,
    'protocol': LanServerService.kProtocolVersion,
  });

  void _send(LanMsgType type, Map<String, dynamic> payload) {
    if (_socket == null) return;
    _sendSeq++;
    final msg = LanMessage(type: type, seq: _sendSeq, payload: payload);
    try {
      _socket!.send(msg.toJson());
    } catch (e) {
      debugPrint('LanClient: send failed: $e');
      _handleDisconnect();
    }
  }

  void _setPhase(LanPhase p) {
    _phase = p;
    notifyListeners();
  }
}
