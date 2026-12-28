// 局域网对战大厅页面
// 流程：创建房间（Host）/ 加入房间（Guest）→ 连接建立后进入**房间等待态**
// → 双方各自点「准备」→ 都就绪后 Host 发 gameStart → 两边同时跳转开局。
// 对局结束返回本页时连接保持（长连接），重置就绪状态可再战。

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/banqi_board.dart';
import '../core/chess_board.dart';
import '../core/chess_model.dart';
import '../services/app_version_service.dart';
import '../services/lan_server_service.dart';
import '../services/settings_service.dart';
import 'banqi_game_page.dart';
import 'game_page.dart';

/// 局域网对战大厅
class LobbyPage extends StatefulWidget {
  const LobbyPage({super.key});

  @override
  State<LobbyPage> createState() => _LobbyPageState();
}

class _LobbyPageState extends State<LobbyPage> {
  final _server = LanServerService.instance;
  final _client = LanClientService.instance;

  // 加入房间输入
  final _ipController = TextEditingController(text: '192.168.1.');
  final _portController = TextEditingController(text: '52100');

  // 状态
  String _statusText = '';
  bool _hostMode = false; // true=我创建的房间, false=我加入的房间
  String _roomMode = 'standard'; // 对局模式：standard/dark/banqi（Host 权威，roomConfig 同步）
  bool _hostTakesRed = true; // 房主执子色（false=房主执黑，换先后手）
  bool _navigatedToGame = false; // 已携连接跳转对局页，dispose 时不得拆连接
  bool _inRoom = false; // 对手已在房间内（连接建立，等待双方就绪）
  bool _myReady = false; // 本机已点准备
  bool _oppReady = false; // 对手已准备
  List<int>? _pendingLayout; // 随机布局开局快照（暗棋 360 / 翻棋 128）：Host 本地生成，
  // 随 gameStart 下发；Guest 侧存对方下发的值，跳转时透传给对应对局页
  // 棋钟配置（Host 以本机设置为权威，roomConfig/gameStart 下发；Guest 同步后据此开局）：
  bool _roomMatchOn = false; // 启用对战时长
  bool _roomStepOn = false; // 启用单步时限
  int _roomMatchMinutes = 10; // 单边总时长（分钟）
  int _roomStepSeconds = 30; // 单步时限（秒）

  /// 棋钟配置摘要（供房间面板展示）
  String get _clockSummary {
    if (!_roomMatchOn && !_roomStepOn) return '无计时';
    final parts = <String>[];
    if (_roomMatchOn) parts.add('$_roomMatchMinutes 分钟');
    if (_roomStepOn) parts.add('每步 $_roomStepSeconds 秒');
    return parts.join(' + ');
  }

  /// 本机执子色：由房间归属与配置推导（Host 取所选色，Guest 取对侧）；
  /// 开局瞬间另以 gameStart 载荷为最终权威
  ChessColor get _myColor =>
      _hostMode == _hostTakesRed ? ChessColor.red : ChessColor.black;

  /// 房间面板身份标注：翻棋按先翻/后翻（Host 恒先翻），其余按执子色
  String get _myRoleTag => _roomMode == 'banqi'
      ? (_hostMode ? '先翻' : '后翻')
      : '执${_myColor == ChessColor.red ? '红' : '黑'}';

  @override
  void initState() {
    super.initState();
    _server.addListener(_onServerChanged);
    _client.addListener(_onClientChanged);
    // Host 端回调
    _server.onConnected = _onHostConnected;
    _server.onDisconnected = _onHostDisconnected;
    _server.onMessage = _onRoomMessage;
    // Guest 端回调
    _client.onHandshake = _onGuestHandshake;
    _client.onDisconnected = _onClientDisconnected;
    _client.onMessage = _onRoomMessage;
    // 从对局页返回（长连接复用）：按当前连接状态恢复房间界面。
    // 本页 State 已重建、配置态回默认值，故 Host 需重推自身配置作权威；
    // 发 roomRejoin 让已在房间的对方回推其就绪态（防先后返回的时序竞态）
    if (_server.isConnected) {
      _hostMode = true;
      _inRoom = true;
      _statusText = '已回到房间，可再次准备';
      _pushRoomConfig();
      _server.sendRoomRejoin();
    } else if (_client.isConnected) {
      _hostMode = false;
      _inRoom = true;
      _statusText = '已回到房间，可再次准备';
      _client.sendRoomRejoin();
    }
  }

  @override
  void dispose() {
    _server.removeListener(_onServerChanged);
    _client.removeListener(_onClientChanged);
    if (!_navigatedToGame) {
      // 未进入对局：正常清理房间与连接
      _server.onConnected = null;
      _server.onDisconnected = null;
      _server.onMessage = null;
      _client.onHandshake = null;
      _client.onDisconnected = null;
      _client.onMessage = null;
      _server.stop();
      _client.disconnect();
    }
    // 已跳转对局页：连接与回调交由 game_page 接管，不能在此拆毁
    _ipController.dispose();
    _portController.dispose();
    super.dispose();
  }

  void _onServerChanged() => setState(() {});
  void _onClientChanged() => setState(() {});

  // ─── 创建房间（Host） ───

  Future<void> _createRoom() async {
    try {
      await AppVersion.load(); // 握手需携带包版本，先确保已取到
      final port = await _server.start();
      setState(() {
        _hostMode = true;
        _statusText = '房间已创建\n等待对手连接 ws://${_server.localIPs.firstOrNull}:$port/ws';
      });
    } catch (e) {
      _showError('启动失败：$e');
    }
  }

  /// Host：对手连入 → 进入房间等待态，并把当前配置推给对方作权威
  void _onHostConnected() {
    _pushRoomConfig();
    setState(() {
      _inRoom = true;
      _myReady = false;
      _oppReady = false;
      _statusText = '对手已进入房间，等待双方准备';
    });
  }

  void _onHostDisconnected() {
    setState(() {
      _inRoom = false;
      _myReady = false;
      _oppReady = false;
      _statusText = '对手断线，等待重连（60秒超时）...';
    });
  }

  // ─── 加入房间（Guest） ───

  Future<void> _joinRoom() async {
    final ip = _ipController.text.trim();
    final port = int.tryParse(_portController.text.trim());
    if (ip.isEmpty || port == null) {
      _showError('请输入有效的 IP 地址和端口');
      return;
    }
    setState(() => _statusText = '正在连接 $ip:$port ...');
    try {
      await AppVersion.load(); // 回报握手需携带包版本
      await _client.connect(
        ip,
        port,
        appVersion: AppVersion.version,
        buildNumber: AppVersion.build,
      );
    } catch (e) {
      _showError('连接失败：$e');
      setState(() => _statusText = '');
    }
  }

  /// Guest：握手成功 → 进入房间等待态；校验协议版本，过旧/过新都拒绝开局
  void _onGuestHandshake(Map<String, dynamic> payload) {
    final proto = (payload['protocol'] as num?)?.toInt() ?? 0;
    if (proto != LanServerService.kProtocolVersion) {
      _client.disconnect();
      setState(() => _statusText =
          '版本不匹配：本机 ${AppVersion.label}，对方 ${_peerLabel(payload)}\n'
          '（协议 v$proto ≠ v${LanServerService.kProtocolVersion}）请两端都更新到最新版后再联');
      return;
    }
    // 执子色不再从握手取（遗留字段），改由 roomConfig 同步 + gameStart 终裁
    setState(() {
      _hostMode = false;
      _inRoom = true;
      _myReady = false;
      _oppReady = false;
      _statusText = '已进入房间，等待双方准备';
    });
  }

  void _onClientDisconnected() {
    setState(() {
      _inRoom = false;
      _myReady = false;
      _oppReady = false;
      _statusText = '与对手断开连接';
    });
  }

  // ─── 房间阶段消息 ───

  /// 从握手载荷拼对方包版本标签；旧版无此字段时显示"旧版（未知）"
  String _peerLabel(Map<String, dynamic> payload) {
    final v = payload['appVersion'] as String? ?? '';
    if (v.isEmpty) return '旧版（未知）';
    final b = (payload['buildNumber'] as num?)?.toInt() ?? 0;
    return '$v+$b';
  }

  void _onRoomMessage(LanMessage msg) {
    if (!mounted) return;
    switch (msg.type) {
      case LanMsgType.handshake:
        // Host 校验 Guest 回报的握手（Guest→Host 方向版本一致性）；
        // 注：旧版 Guest 不发回报，Host 无法感知其版本（升级引导问题），
        // 新对新版双向均可拦截
        if (_hostMode && msg.payload['role'] == 'guest') {
          final proto = (msg.payload['protocol'] as num?)?.toInt() ?? 0;
          if (proto != LanServerService.kProtocolVersion) {
            _server.stop();
            setState(() {
              _inRoom = false;
              _myReady = false;
              _oppReady = false;
              _statusText =
                  '版本不匹配：本机 ${AppVersion.label}，对方 ${_peerLabel(msg.payload)}\n'
                  '（协议 v$proto ≠ v${LanServerService.kProtocolVersion}）房间已关闭，请两端更新后重开';
            });
          }
        }
        break;
      case LanMsgType.ready:
        setState(() {
          _oppReady = msg.payload['ready'] == true;
          _statusText = _allReady
              ? '双方已准备，即将开局...'
              : (_oppReady ? '对手已准备！' : '对手取消了准备');
        });
        // Host 负责裁断：双方都就绪 → 发 gameStart 并开局
        if (_hostMode && _allReady) _startGame();
        break;
      case LanMsgType.roomConfig:
        // 配置权威是 Host：Host 收到回推直接忽略；Guest 同步显示态，
        // 实质变更（模式/执子色/棋钟与本机认知不同）则本机就绪作废并回推
        if (!_hostMode) {
          final mode = msg.payload['mode'] as String? ?? 'standard';
          final hostTakesRed =
              (msg.payload['hostColor'] as String? ?? 'red') == 'red';
          final matchOn = msg.payload['matchOn'] == true;
          final stepOn = msg.payload['stepOn'] == true;
          final matchMinutes =
              (msg.payload['matchMinutes'] as num?)?.toInt() ?? 10;
          final stepSeconds =
              (msg.payload['stepSeconds'] as num?)?.toInt() ?? 30;
          final changed =
              mode != _roomMode ||
              hostTakesRed != _hostTakesRed ||
              matchOn != _roomMatchOn ||
              stepOn != _roomStepOn ||
              matchMinutes != _roomMatchMinutes ||
              stepSeconds != _roomStepSeconds;
          setState(() {
            _roomMode = mode;
            _hostTakesRed = hostTakesRed;
            _roomMatchOn = matchOn;
            _roomStepOn = stepOn;
            _roomMatchMinutes = matchMinutes;
            _roomStepSeconds = stepSeconds;
            if (changed) {
              _myReady = false;
              _oppReady = false;
              _statusText = '房主调整了对局设置，双方需重新准备';
            }
          });
          if (changed) _client.sendReady(ready: false);
        }
        break;
      case LanMsgType.gameStart:
        // Guest 收到 Host 开局指令：载荷为最终权威（防面板显示态滞后）
        if (!_hostMode) {
          final mode = msg.payload['mode'] as String? ?? 'standard';
          final rawLayout = (msg.payload['layout'] as List?)?.cast<int>();
          // 暗棋需 360、翻棋需 128 编码快照；残缺则起局必错盘，拒绝进入
          final needLen = switch (mode) {
            'dark' => 360,
            'banqi' => 128,
            _ => 0,
          };
          if (needLen > 0 &&
              (rawLayout == null || rawLayout.length != needLen)) {
            setState(() => _statusText = '开局布局缺失（对方版本异常），已取消进入');
            return;
          }
          setState(() {
            _roomMode = mode;
            _hostTakesRed =
                (msg.payload['hostColor'] as String? ?? 'red') == 'red';
            _pendingLayout = needLen > 0 ? rawLayout : null;
            // 棋钟以开局瞬间载荷为最终权威（防面板显示态滞后）
            _roomMatchOn = msg.payload['matchOn'] == true;
            _roomStepOn = msg.payload['stepOn'] == true;
            _roomMatchMinutes =
                (msg.payload['matchMinutes'] as num?)?.toInt() ?? 10;
            _roomStepSeconds =
                (msg.payload['stepSeconds'] as num?)?.toInt() ?? 30;
          });
          _goToGame();
        }
        break;
      case LanMsgType.roomRejoin:
        // 对方（重）进入房间：回推自身就绪态，让其面板与本机一致；
        // Host 额外重推配置（对方 State 重建后配置态已回默认值）
        if (_hostMode) {
          _pushRoomConfig();
          _server.sendReady(ready: _myReady);
        } else {
          _client.sendReady(ready: _myReady);
        }
        break;
      default:
        break; // 其余类型在房间阶段忽略
    }
  }

  bool get _allReady => _myReady && _oppReady;

  /// Host 向 Guest 广播当前对局配置（连接建立/对方重进房间/配置变更时）；
  /// 棋钟配置现取 Host 本机设置（设置页改过、回房间重推即生效）
  void _pushRoomConfig() {
    if (_hostMode && _server.isConnected) {
      _syncHostClockToRoom();
      _server.sendRoomConfig(
        mode: _roomMode,
        hostColor: _hostTakesRed ? 'red' : 'black',
        matchOn: _roomMatchOn,
        stepOn: _roomStepOn,
        matchMinutes: _roomMatchMinutes,
        stepSeconds: _roomStepSeconds,
      );
    }
  }

  /// 采集 Host 本机棋钟设置到房间态字段（下发与本地跳转共用一份，保证 Host 自身也一致）
  void _syncHostClockToRoom() {
    final s = AppSettings.instance;
    _roomMatchOn = s.matchClockEnabled;
    _roomStepOn = s.stepClockEnabled;
    _roomMatchMinutes = s.matchMinutes;
    _roomStepSeconds = s.stepSeconds;
  }

  /// Host 修改配置：变更即广播，且双方就绪态作废（就绪后改配置防不一致开局）
  void _updateRoomConfig({String? mode, bool? hostTakesRed}) {
    if (!_hostMode) return;
    final wasReady = _myReady;
    setState(() {
      if (mode != null) _roomMode = mode;
      if (hostTakesRed != null) _hostTakesRed = hostTakesRed;
      _myReady = false;
      _oppReady = false;
    });
    _pushRoomConfig();
    if (wasReady) _server.sendReady(ready: false); // 回推取消，使对方面板准确
  }

  void _toggleReady() {
    setState(() => _myReady = !_myReady);
    if (_hostMode) {
      _server.sendReady(ready: _myReady);
      // 我已准备且对手早已准备 → 立即开局
      if (_myReady && _oppReady) _startGame();
    } else {
      _client.sendReady(ready: _myReady);
    }
  }

  void _startGame() {
    // 暗棋/翻棋：Host 本地生成随机布局编码快照，随 gameStart 下发，自己
    // 跳转时也传同一份——两端从同一盘起局，不靠种子各自重随
    List<int>? layout;
    if (_roomMode == 'dark') {
      layout = ChessBoard(mode: GameMode.dark).encodePieceSnapshot();
    } else if (_roomMode == 'banqi') {
      layout = BanqiBoard().encodeSnapshot();
    }
    _pendingLayout = layout;
    _syncHostClockToRoom();
    _server.sendGameStart(
      mode: _roomMode,
      hostColor: _hostTakesRed ? 'red' : 'black',
      layout: layout,
      matchOn: _roomMatchOn,
      stepOn: _roomStepOn,
      matchMinutes: _roomMatchMinutes,
      stepSeconds: _roomStepSeconds,
    );
    _goToGame();
  }

  void _goToGame() {
    if (_navigatedToGame) return; // 防重复触发
    _navigatedToGame = true;
    if (_roomMode == 'banqi') {
      // 翻棋：颜色由首翻自动定，不传执子色；布局取 Host 下发的 128 快照
      Navigator.of(context).pushReplacement(
        MaterialPageRoute(
          builder: (_) => BanqiGamePage(
            isOnline: true,
            onlineLayout: _pendingLayout,
          ),
        ),
      );
      return;
    }
    Navigator.of(context).pushReplacement(
      MaterialPageRoute(
        builder: (_) => ChessGamePage(
          isPvP: true,
          isOnline: true,
          humanColor: _myColor,
          gameMode: _roomMode == 'dark' ? GameMode.dark : GameMode.normal,
          onlineLayout: _roomMode == 'dark' ? _pendingLayout : null,
          onlineMatchOn: _roomMatchOn,
          onlineStepOn: _roomStepOn,
          onlineMatchMinutes: _roomMatchMinutes,
          onlineStepSeconds: _roomStepSeconds,
        ),
      ),
    );
  }

  // ─── 离开/重置 ───

  void _cancelAndReset() {
    _server.stop();
    _client.disconnect();
    setState(() {
      _statusText = '';
      _hostMode = false;
      _inRoom = false;
      _myReady = false;
      _oppReady = false;
      _roomMode = 'standard';
      _hostTakesRed = true;
      _pendingLayout = null;
      _roomMatchOn = false;
      _roomStepOn = false;
      _roomMatchMinutes = 10;
      _roomStepSeconds = 30;
    });
  }

  // ─── 工具 ───

  void _showError(String msg) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), backgroundColor: Colors.red.shade700),
    );
  }

  void _copyToClipboard(String text) {
    Clipboard.setData(ClipboardData(text: text));
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('已复制到剪贴板'), duration: Duration(seconds: 1)),
    );
  }

  // ─── UI ───

  @override
  Widget build(BuildContext context) {
    final phase = _hostMode ? _server.phase : _client.phase;
    final inRoomView = _inRoom && phase == LanPhase.connected;

    return Scaffold(
      backgroundColor: const Color(0xFFF5E6C8),
      appBar: AppBar(
        title: const Text('局域网对战'),
        backgroundColor: Colors.brown.shade700,
        foregroundColor: Colors.white,
      ),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (inRoomView)
                // ─ 房间等待面板（连接已建立，双方就绪中） ─
                _SectionCard(
                  icon: Icons.group,
                  title: _hostMode
                      ? '我的房间（Host · $_myRoleTag）'
                      : '对手房间（Guest · $_myRoleTag）',
                  child: _buildRoomPanel(),
                )
              else ...[
                // ─ 创建房间区 ─
                _SectionCard(
                  icon: Icons.meeting_room,
                  title: '创建房间（Host）',
                  child: kIsWeb
                      ? const Padding(
                          padding: EdgeInsets.symmetric(vertical: 8),
                          child: Text(
                            'Web 端仅可作为客户端加入房间，\n'
                            '请在 Android 端开房后，在此输入地址连接。',
                            style: TextStyle(color: Colors.brown, fontSize: 13),
                          ),
                        )
                      : phase == LanPhase.idle && !_hostMode
                          ? ElevatedButton.icon(
                              icon: const Icon(Icons.play_arrow),
                              label: const Text('开 房'),
                              onPressed: _createRoom,
                              style: _btnStyle(Colors.brown.shade700),
                            )
                          : _buildHostStatus(),
                ),
                const SizedBox(height: 20),

                // ─ 加入房间区 ─
                _SectionCard(
                  icon: Icons.login,
                  title: '加入房间（Guest）',
                  child: phase == LanPhase.idle && !_hostMode
                      ? _buildJoinForm()
                      : _buildClientStatus(),
                ),
              ],

              // ─ 状态提示 ─
              if (_statusText.isNotEmpty) ...[
                const SizedBox(height: 24),
                Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: Colors.blueGrey.shade50,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: Colors.blueGrey.shade200),
                  ),
                  child: Text(
                    _statusText,
                    style: TextStyle(fontSize: 15, color: Colors.blueGrey.shade800),
                    textAlign: TextAlign.center,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  /// 房间等待面板：对局配置 + 双方就绪状态 + 准备按钮 + 离开房间
  Widget _buildRoomPanel() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 4),
        _buildRoomConfig(),
        const SizedBox(height: 14),
        _buildPlayerRow(
          '我',
          _myColor,
          _myReady,
          isMe: true,
          role: _roomMode == 'banqi' ? (_hostMode ? '先翻方' : '后翻方') : null,
        ),
        const SizedBox(height: 10),
        _buildPlayerRow(
          '对手',
          _myColor == ChessColor.red ? ChessColor.black : ChessColor.red,
          _oppReady,
          isMe: false,
          role: _roomMode == 'banqi' ? (_hostMode ? '后翻方' : '先翻方') : null,
        ),
        const SizedBox(height: 18),
        FilledButton.icon(
          icon: Icon(_myReady ? Icons.check_circle : Icons.hourglass_empty),
          label: Text(_myReady ? '取消准备' : '准 备'),
          onPressed: _toggleReady,
          style: FilledButton.styleFrom(
            backgroundColor: _myReady ? Colors.grey.shade500 : Colors.green.shade700,
            padding: const EdgeInsets.symmetric(vertical: 14),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
            ),
          ),
        ),
        const SizedBox(height: 8),
        Text(
          _myReady ? '已准备，等待对手...' : '双方都准备后自动开始对局',
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 13, color: Colors.grey.shade600),
        ),
        const SizedBox(height: 4),
        Align(
          alignment: Alignment.centerRight,
          child: TextButton.icon(
            icon: const Icon(Icons.exit_to_app, size: 16),
            label: const Text('离开房间'),
            onPressed: _cancelAndReset,
            style: TextButton.styleFrom(foregroundColor: Colors.red.shade700),
          ),
        ),
      ],
    );
  }

  /// 对局配置区：Host 可改（模式/执子色，变更即重置双方就绪），Guest 只读
  Widget _buildRoomConfig() {
    final modeLabel = switch (_roomMode) {
      'dark' => '暗棋',
      'banqi' => '翻棋',
      _ => '标准象棋',
    };
    if (!_hostMode) {
      final desc = _roomMode == 'banqi'
          ? '对局设置（由房主指定）：$modeLabel · 首翻定色（房主先翻）'
          : '对局设置（由房主指定）：$modeLabel · 房主执${_hostTakesRed ? '红（先手）' : '黑（后手）'} · 棋钟：$_clockSummary';
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        decoration: BoxDecoration(
          color: Colors.blueGrey.shade50,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Text(
          desc,
          style: TextStyle(fontSize: 14, color: Colors.blueGrey.shade800),
        ),
      );
    }
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: Colors.brown.shade50,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('对局设置', style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w600,
            color: Colors.brown.shade800,
          )),
          const SizedBox(height: 8),
          // 模式选择：标准/暗棋/翻棋均已开放
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              _configChip('标准象棋', _roomMode == 'standard', true,
                  () => _updateRoomConfig(mode: 'standard')),
              _configChip('暗棋', _roomMode == 'dark', true,
                  () => _updateRoomConfig(mode: 'dark')),
              _configChip('翻棋', _roomMode == 'banqi', true,
                  () => _updateRoomConfig(mode: 'banqi')),
            ],
          ),
          const SizedBox(height: 10),
          // 换先后手：房主执红/执黑（翻棋首翻自动定色，此项不适用，隐藏）
          if (_roomMode != 'banqi')
            Row(
              children: [
                Text('执子：', style: TextStyle(
                  fontSize: 13,
                  color: Colors.brown.shade800,
                )),
                _configChip('我执红（先手）', _hostTakesRed, true,
                    () => _updateRoomConfig(hostTakesRed: true)),
                const SizedBox(width: 8),
                _configChip('我执黑（后手）', !_hostTakesRed, true,
                    () => _updateRoomConfig(hostTakesRed: false)),
              ],
            )
          else
            Text(
              '执子：翻棋由首翻定色（房主先翻）',
              style: TextStyle(fontSize: 13, color: Colors.brown.shade800),
            ),
          const SizedBox(height: 10),
          // 棋钟：取 Host 本机设置作权威下发（翻棋不计钟，隐藏）
          if (_roomMode != 'banqi') ...[
            Text(
              '棋钟（取你本机设置）：$_clockSummary',
              style: TextStyle(fontSize: 13, color: Colors.brown.shade800),
            ),
            const SizedBox(height: 6),
          ],
          Text(
            '修改设置后双方需重新准备',
            style: TextStyle(fontSize: 12, color: Colors.grey.shade600),
          ),
        ],
      ),
    );
  }
  
  /// 配置选项胶囊按钮：selected 高亮；enabled=false 置灰仅展示
  Widget _configChip(String label, bool selected, bool enabled,
      VoidCallback? onTap) {
    return InkWell(
      onTap: enabled ? onTap : null,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: selected
              ? Colors.brown.shade600
              : (enabled ? Colors.white : Colors.grey.shade200),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
            color: selected ? Colors.brown.shade600 : Colors.grey.shade400,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 13,
            color: selected
                ? Colors.white
                : (enabled ? Colors.brown.shade800 : Colors.grey.shade500),
          ),
        ),
      ),
    );
  }
  
  Widget _buildPlayerRow(String who, ChessColor color, bool ready,
      {required bool isMe, String? role}) {
    final isBanqi = role != null;
    final colorName = role ?? (color == ChessColor.red ? '红方' : '黑方');
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: Colors.brown.shade50,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        children: [
          CircleAvatar(
            radius: 14,
            backgroundColor: isBanqi
                ? Colors.purple.shade400
                : (color == ChessColor.red ? Colors.red.shade700 : Colors.black87),
            child: Text(
              isBanqi ? '⇅' : (color == ChessColor.red ? '帥' : '將'),
              style: const TextStyle(color: Colors.white, fontSize: 13),
            ),
          ),
          const SizedBox(width: 10),
          Text('$who（$colorName）', style: const TextStyle(fontSize: 15)),
          const Spacer(),
          Icon(
            ready ? Icons.check_circle : Icons.radio_button_unchecked,
            color: ready ? Colors.green.shade700 : Colors.grey.shade400,
            size: 22,
          ),
          const SizedBox(width: 6),
          Text(
            ready ? '已准备' : '未准备',
            style: TextStyle(
              fontSize: 14,
              color: ready ? Colors.green.shade700 : Colors.grey.shade600,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildHostStatus() {
    final port = _server.port;
    final ip = _server.localIPs.firstOrNull ?? '?';
    final wsUrl = 'ws://$ip:$port/ws';

    return switch (_server.phase) {
      LanPhase.listening => Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                const SizedBox(width: 10),
                const Text('等待对手连接中...'),
              ],
            ),
            const SizedBox(height: 12),
            // 连接地址展示 & 复制
            SelectableText(
              wsUrl,
              style: const TextStyle(fontFamily: 'monospace', fontSize: 16),
            ),
            const SizedBox(height: 4),
            Text(
              '本机所有 IP：${_server.localIPs.join(', ')}',
              style: TextStyle(fontSize: 12, color: Colors.grey.shade600),
            ),
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                icon: const Icon(Icons.copy, size: 16),
                label: const Text('复制地址'),
                onPressed: () => _copyToClipboard(wsUrl),
              ),
            ),
            const SizedBox(height: 4),
            TextButton.icon(
              icon: const Icon(Icons.close, size: 16),
              label: const Text('取消房间'),
              onPressed: _cancelAndReset,
              style: TextButton.styleFrom(foregroundColor: Colors.red.shade700),
            ),
          ],
        ),
      LanPhase.disconnected => Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('⚠ 对手断线，等待重连...'),
            const SizedBox(height: 8),
            TextButton(
              onPressed: _cancelAndReset,
              child: const Text('关闭房间'),
            ),
          ],
        ),
      _ => ElevatedButton.icon(
          icon: const Icon(Icons.play_arrow),
          label: const Text('开 房'),
          onPressed: _createRoom,
          style: _btnStyle(Colors.brown.shade700),
        ),
    };
  }

  Widget _buildJoinForm() {
    return Column(
      children: [
        Row(
          children: [
            Expanded(
              flex: 3,
              child: TextField(
                controller: _ipController,
                decoration: const InputDecoration(
                  labelText: 'Host IP',
                  hintText: '192.168.1.100',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
                keyboardType: TextInputType.url,
                inputFormatters: [
                  FilteringTextInputFormatter.allow(RegExp(r'[0-9.]')),
                ],
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              flex: 1,
              child: TextField(
                controller: _portController,
                decoration: const InputDecoration(
                  labelText: '端口',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
                keyboardType: TextInputType.number,
                inputFormatters: [
                  FilteringTextInputFormatter.digitsOnly,
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              flex: 3,
              child: ElevatedButton.icon(
                icon: const Icon(Icons.link),
                label: const Text('连 接'),
                onPressed: _joinRoom,
                style: _btnStyle(Colors.indigo.shade700),
              ),
            ),
            const SizedBox(width: 10),
            // 粘贴填充：读剪贴板自动识别 Host 复制的房间地址
            Expanded(
              flex: 2,
              child: OutlinedButton.icon(
                icon: const Icon(Icons.content_paste, size: 18),
                label: const Text('粘贴地址'),
                onPressed: _pasteJoinInfo,
                style: OutlinedButton.styleFrom(
                  foregroundColor: Colors.indigo.shade700,
                  padding: const EdgeInsets.symmetric(vertical: 14),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }

  /// 读剪贴板并解析 Host 地址自动填入 IP/端口输入框。
  /// 兼容格式：`ws://ip:port/ws`、`ip:port`、纯 `ip`（端口保留当前值）；
  /// Web 端受浏览器权限限制，读取失败时降级提示手动粘贴
  Future<void> _pasteJoinInfo() async {
    String raw = '';
    try {
      raw = (await Clipboard.getData(Clipboard.kTextPlain))?.text?.trim() ?? '';
    } catch (_) {
      if (!mounted) return;
      _showError('无法读取剪贴板，请手动输入 IP 与端口');
      return;
    }
    if (!mounted) return; // 异步间隙后页面可能已销毁
    if (raw.isEmpty) {
      _showError('剪贴板为空');
      return;
    }
    // 剥去协议前缀与路径后缀，只留 host[:port]
    final cleaned = raw
        .replaceFirst(RegExp(r'^\s*wss?://'), '')
        .split(RegExp(r'[\s/]'))
        .first;
    final m = RegExp(r'^([\w.\-]+)(?::(\d{1,5}))?$').firstMatch(cleaned);
    if (m == null) {
      _showError('无法识别剪贴板中的地址：$raw');
      return;
    }
    setState(() {
      _ipController.text = m.group(1)!;
      if (m.group(2) != null) _portController.text = m.group(2)!;
    });
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('已粘贴填入地址'), duration: Duration(seconds: 1)),
    );
  }

  Widget _buildClientStatus() {
    return switch (_client.phase) {
      LanPhase.listening => Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: const [
            SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            SizedBox(width: 10),
            Text('连接中...'),
          ],
        ),
      LanPhase.disconnected => Column(
          children: [
            const Text('与对手断开'),
            TextButton(
              onPressed: _cancelAndReset,
              child: const Text('返回'),
            ),
          ],
        ),
      _ => _buildJoinForm(),
    };
  }

  ButtonStyle _btnStyle(Color bg) {
    return ElevatedButton.styleFrom(
      backgroundColor: bg,
      foregroundColor: Colors.white,
      padding: const EdgeInsets.symmetric(vertical: 14),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
    );
  }
}

/// 带标题图标的圆角卡片容器
class _SectionCard extends StatelessWidget {
  final IconData icon;
  final String title;
  final Widget child;

  const _SectionCard({
    required this.icon,
    required this.title,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(14),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.06),
            blurRadius: 8,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, color: Colors.brown.shade700, size: 22),
              const SizedBox(width: 8),
              Text(
                title,
                style: TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w600,
                  color: Colors.brown.shade800,
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          child,
        ],
      ),
    );
  }
}
