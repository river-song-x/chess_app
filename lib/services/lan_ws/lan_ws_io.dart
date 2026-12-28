// 原生平台（dart:io）WebSocket 实现
// 提供客户端连接能力，Web 端不可用（编译时由条件导入排除）

import 'dart:async';
import 'dart:io';

/// 平台 WebSocket 连接包装（统一接口，屏蔽 dart:io / dart:html 差异）
class PlatformWebSocket {
  final WebSocket _ws;
  PlatformWebSocket(this._ws);

  Stream<String> get messages => _ws.map((e) => e as String);

  void send(String data) => _ws.add(data);

  Future<void> close([int code = 1000, String reason = '']) =>
      _ws.close(code, reason);

  /// 连接到指定 WebSocket URL（原生 dart:io）
  static Future<PlatformWebSocket> connect(String url,
      {Duration timeout = const Duration(seconds: 5)}) async {
    final ws = await WebSocket.connect(url).timeout(timeout);
    return PlatformWebSocket(ws);
  }

  /// 当前平台是否支持服务端监听
  static bool get supportsServer => true;

  /// 获取本机局域网 IPv4 列表
  static Future<List<String>> getLocalIPs() async {
    final result = <String>[];
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLinkLocal: false,
      );
      for (final iface in interfaces) {
        for (final addr in iface.addresses) {
          if (addr.address != '127.0.0.1') {
            result.add(addr.address);
          }
        }
      }
    } catch (_) {}
    return result;
  }
}

/// 服务端相关类型别名（仅原生平台可用）
typedef PlatformHttpServer = HttpServer;
typedef PlatformHttpRequest = HttpRequest;

/// 启动 HTTP 服务器（原生平台）
Future<PlatformHttpServer> platformBindServer(String address, int port) async {
  return HttpServer.bind(InternetAddress(address), port, shared: false);
}

/// 判断请求是否为 WebSocket 升级
bool platformIsWsUpgrade(PlatformHttpRequest request) =>
    WebSocketTransformer.isUpgradeRequest(request);

/// 将 HTTP 请求升级为 WebSocket
Future<PlatformWebSocket> platformUpgradeWs(PlatformHttpRequest request) async {
  final ws = await WebSocketTransformer.upgrade(request);
  return PlatformWebSocket(ws);
}
