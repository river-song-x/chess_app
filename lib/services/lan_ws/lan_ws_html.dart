// Web 平台（dart:html）WebSocket 实现
// 浏览器只能做客户端连接，不能监听端口

import 'dart:async';
// ignore: deprecated_member_use, avoid_web_libraries_in_flutter
import 'dart:html' as html;

/// 平台 WebSocket 连接包装（Web 实现）
class PlatformWebSocket {
  final html.WebSocket _ws;
  final StreamController<String> _controller = StreamController<String>();

  PlatformWebSocket._(this._ws) {
    _ws.onMessage.listen((event) {
      final data = event.data;
      if (data is String) _controller.add(data);
    });
    _ws.onClose.listen((_) {
      if (!_controller.isClosed) _controller.close();
    });
    _ws.onError.listen((_) {
      if (!_controller.isClosed) _controller.close();
    });
  }

  Stream<String> get messages => _controller.stream;

  void send(String data) => _ws.send(data);

  Future<void> close([int code = 1000, String reason = '']) async {
    _ws.close(code, reason);
    await _controller.close();
  }

  /// 连接到指定 WebSocket URL（Web dart:html）
  static Future<PlatformWebSocket> connect(String url,
      {Duration timeout = const Duration(seconds: 5)}) async {
    final ws = html.WebSocket(url);
    final completer = Completer<PlatformWebSocket>();
    final timer = Timer(timeout, () {
      if (!completer.isCompleted) {
        completer.completeError(
            TimeoutException('WebSocket 连接超时: $url', timeout));
      }
    });
    unawaited(ws.onOpen.first.then((_) {
      timer.cancel();
      if (!completer.isCompleted) {
        completer.complete(PlatformWebSocket._(ws));
      }
    }));
    unawaited(ws.onError.first.then((_) {
      timer.cancel();
      if (!completer.isCompleted) {
        completer.completeError(
            Exception('WebSocket 连接失败: $url'));
      }
    }));
    return completer.future;
  }

  /// Web 端不支持服务端监听
  static bool get supportsServer => false;

  /// Web 端无法获取本机 IP
  static Future<List<String>> getLocalIPs() async => [];
}

// ─── 以下服务端接口在 Web 端不可用，调用即抛异常 ───

class PlatformHttpServer {
  PlatformHttpServer._();
}

class PlatformHttpRequest {
  PlatformHttpRequest._();
}

Future<PlatformHttpServer> platformBindServer(String address, int port) async {
  throw UnsupportedError('Web 平台不支持启动本地服务器，仅可作为客户端连接');
}

bool platformIsWsUpgrade(PlatformHttpRequest request) => false;

Future<PlatformWebSocket> platformUpgradeWs(PlatformHttpRequest request) async {
  throw UnsupportedError('Web 平台不支持 WebSocket 服务端升级');
}
