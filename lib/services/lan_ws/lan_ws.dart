// 局域网 WebSocket 平台抽象层
// 通过条件导入，原生平台使用 dart:io，Web 平台使用 dart:html
export 'lan_ws_io.dart' if (dart.library.html) 'lan_ws_html.dart';
