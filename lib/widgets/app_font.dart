// 离线字体家族名（与 pubspec.yaml fonts 段注册名一致）：
// Web/CanvasKit 无 gstatic 网络字体回退时，断网也能正常渲染中文/拉丁。
// 全局生效于 main.dart 主题 fontFamily（Text 组件自动继承）；
// CustomPainter 里的 TextPainter 不走主题继承，须显式引用本常量。

/// 全局中文字体（DroidSansFallback，随包离线分发）
const String kAppFontFamily = 'DroidSansFallback';
