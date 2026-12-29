// Web 平台（package:web）WebSocket 实现
// 浏览器只能做客户端连接，不能监听端口
//
// 第 10 步：由已弃用的 dart:html 迁移到 package:web + dart:js_interop。
// 底层调用的仍是浏览器原生 WebSocket（同一 DOM 对象、同一 RFC 6455 协议），
// 对安卓服务端的连接行为与迁移前完全一致；差异仅在 Dart 侧写法：
// dart:html 的 onMessage/onOpen 是 Dart Stream，package:web 暴露的是 DOM
// 事件属性（onmessage 等，需把闭包 .toJS 成 JSFunction 再赋值）。

import 'dart:async';
import 'dart:js_interop';

import 'package:web/web.dart' as web;

/// 平台 WebSocket 连接包装（Web 实现）
class PlatformWebSocket {
  final web.WebSocket _ws;
  final StreamController<String> _controller = StreamController<String>();

  PlatformWebSocket._(this._ws) {
    _ws.onmessage = ((web.MessageEvent event) {
      final data = event.data.dartify();
      if (data is String) _controller.add(data);
    }).toJS;
    _ws.onclose = ((web.Event _) {
      if (!_controller.isClosed) _controller.close();
    }).toJS;
    _ws.onerror = ((web.Event _) {
      if (!_controller.isClosed) _controller.close();
    }).toJS;
  }

  Stream<String> get messages => _controller.stream;

  void send(String data) => _ws.send(data.toJS);

  Future<void> close([int code = 1000, String reason = '']) async {
    _ws.close(code, reason);
    await _controller.close();
  }

  /// 连接到指定 WebSocket URL（Web package:web）
  static Future<PlatformWebSocket> connect(String url,
      {Duration timeout = const Duration(seconds: 5)}) async {
    final ws = web.WebSocket(url);
    final completer = Completer<PlatformWebSocket>();
    final timer = Timer(timeout, () {
      if (!completer.isCompleted) {
        completer.completeError(
            TimeoutException('WebSocket 连接超时: $url', timeout));
      }
    });
    // 连接阶段挂一次性 open/error；open 成功后由构造函数接管
    // message/close/error（覆盖此处的一次性 error 处理器，此时 completer 已完成）。
    ws.onopen = ((web.Event _) {
      timer.cancel();
      if (!completer.isCompleted) {
        completer.complete(PlatformWebSocket._(ws));
      }
    }).toJS;
    ws.onerror = ((web.Event _) {
      timer.cancel();
      if (!completer.isCompleted) {
        completer.completeError(
            Exception('WebSocket 连接失败: $url'));
      }
    }).toJS;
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
