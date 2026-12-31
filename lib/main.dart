import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'color_recipes.dart';

/// 预览画面为原生侧物理旋转后的竖屏帧（1080x1920）
const double kPreviewW = 1080.0;
const double kPreviewH = 1920.0;

/// 变焦上限（与原生侧一致）
const double kZoomCap = 2.5;

/// 构图到位时的强调色
const Color kReadyColor = Color(0xFF7CFFB2);

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
  SystemChrome.setSystemUIOverlayStyle(SystemUiOverlayStyle.light);
  runApp(const PhotonApp());
}

class PhotonApp extends StatelessWidget {
  const PhotonApp({super.key});
  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'PhotonCamera',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark(useMaterial3: true),
      home: const CameraPage(),
    );
  }
}

enum ShootMode { photo, burst, motion, phantom }

class CameraPage extends StatefulWidget {
  const CameraPage({super.key});
  @override
  State<CameraPage> createState() => _CameraPageState();
}

class _CameraPageState extends State<CameraPage> with WidgetsBindingObserver {
  static const MethodChannel _native = MethodChannel('photon_camera/native');

  int? _textureId;
  bool _ready = false;
  String? _error;
  String _toastText = '';
  bool _busy = false;

  ShootMode _mode = ShootMode.photo;
  ColorRecipe _recipe = kRecipes[1]; // 默认：徕卡生动
  String _lutName = '关闭';
  String? _customLutName;
  double _lutStrength = 0.85;
  double _zoom = 1.0;
  double _maxZoom = kZoomCap;
  bool _isFront = false;
  bool _showGrid = false;
  bool _showTuning = false;

  // AI 构图（Doka 风格构图助手）
  bool _aiCompose = false;
  bool _autoZoom = true;
  bool _autoZooming = false;
  double _zoomTarget = 1.0;
  Timer? _zoomAnim;
  Map<String, dynamic>? _comp;
  DateTime _zoomHoldUntil = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastAutoZoomAt = DateTime.fromMillisecondsSinceEpoch(0);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _native.setMethodCallHandler(_onNativeCall);
    _start();
  }

  @override
  void dispose() {
    _zoomAnim?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _native.invokeMethod('stop');
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _start();
    if (state == AppLifecycleState.inactive) {
      _native.invokeMethod('stop');
    }
  }

  Future<void> _onNativeCall(MethodCall call) async {
    if (call.method == 'onLutPicked') {
      final args = Map<String, dynamic>.from(call.arguments as Map);
      final ok = args['ok'] == true;
      final name = args['name']?.toString() ?? '自定义 LUT';
      if (ok && mounted) {
        setState(() {
          _customLutName = name;
          _lutName = name;
        });
        _toast('已载入 LUT：$name');
      } else {
        _toast('LUT 解析失败，请检查 .cube 文件');
      }
    } else if (call.method == 'onComposition') {
      final map = Map<String, dynamic>.from(call.arguments as Map);
      _handleComposition(map);
    }
  }

  Future<void> _start() async {
    try {
      final res = await _native.invokeMethod('start');
      final map = Map<String, dynamic>.from(res as Map);
      if (!mounted) return;
      final rawMax = (map['maxZoom'] as num?)?.toDouble() ?? kZoomCap;
      setState(() {
        _textureId = map['textureId'] as int?;
        _maxZoom = rawMax.clamp(1.0, kZoomCap).toDouble();
        _zoom = _zoom.clamp(1.0, _maxZoom).toDouble();
        _ready = _textureId != null;
        _error = null;
      });
      _pushRecipe();
      _pushLut();
      _native.invokeMethod('setComposition', {'enabled': _aiCompose});
      if (_zoom > 1.0) _native.invokeMethod('setZoom', {'level': _zoom});
    } on PlatformException catch (e) {
      if (mounted) setState(() => _error = '相机启动失败：${e.message}');
    } catch (e) {
      if (mounted) setState(() => _error = '相机启动失败：$e');
    }
  }

  void _toast(String msg) {
    if (!mounted) return;
    setState(() => _toastText = msg);
    Future<void>.delayed(const Duration(seconds: 2), () {
      if (mounted && _toastText == msg) setState(() => _toastText = '');
    });
  }

  void _setRecipe(ColorRecipe r) {
    setState(() => _recipe = r);
    _pushRecipe();
  }

  void _pushRecipe() {
    _native.invokeMethod('setRecipe', _recipe.toNativeParams());
  }

  void _pushLut() {
    if (_lutName == '关闭') {
      _native.invokeMethod('clearLut');
    } else if (_lutName == _customLutName) {
      _native.invokeMethod('setLut', {'name': '', 'strength': _lutStrength});
    } else {
      final nativeName = {
        '电影青橙': 'cinematic',
        '徕卡生动': 'leica',
        '富士胶片': 'fuji',
      }[_lutName] ?? '';
      _native.invokeMethod('setLut', {'name': nativeName, 'strength': _lutStrength});
    }
  }

  // MARK: - 变焦（上限 2.5x）

  void _applyZoom(double v) {
    final z = v.clamp(1.0, _maxZoom).toDouble();
    setState(() => _zoom = z);
    _native.invokeMethod('setZoom', {'level': z});
  }

  /// 用户手动变焦：打断自动缩放动画，并暂停自动接管 4 秒
  void _manualZoomTo(double v) {
    _zoomAnim?.cancel();
    _autoZooming = false;
    _zoomHoldUntil = DateTime.now().add(const Duration(seconds: 4));
    _applyZoom(v);
  }

  /// 自动缩放：分步平滑逼近目标倍率，避免画面一跳一跳
  void _animateZoomTo(double target) {
    _zoomAnim?.cancel();
    _zoomTarget = target.clamp(1.0, _maxZoom).toDouble();
    _autoZooming = true;
    _zoomAnim = Timer.periodic(const Duration(milliseconds: 33), (t) {
      if (!mounted) {
        t.cancel();
        return;
      }
      final diff = _zoomTarget - _zoom;
      if (diff.abs() < 0.015) {
        t.cancel();
        _autoZooming = false;
        _applyZoom(_zoomTarget);
        return;
      }
      final step = diff.sign * diff.abs().clamp(0.02, 0.07);
      _applyZoom(_zoom + step);
    });
  }

  // MARK: - AI 构图

  void _toggleAiCompose() {
    final on = !_aiCompose;
    setState(() {
      _aiCompose = on;
      if (!on) {
        _comp = null;
        _zoomAnim?.cancel();
        _autoZooming = false;
      }
    });
    _native.invokeMethod('setComposition', {'enabled': on});
    if (on) _toast('AI 构图已开启：把主体放进画面，按提示轻移手机');
  }

  void _handleComposition(Map<String, dynamic> m) {
    if (!mounted || !_aiCompose) return;
    setState(() => _comp = m);
    if (m['ok'] != true) return;
    if (!_autoZoom) return;
    final rawSug = (m['suggestZoom'] as num?)?.toDouble() ?? _zoom;
    final sug = rawSug.clamp(1.0, _maxZoom).toDouble();
    final now = DateTime.now();
    if (now.isBefore(_zoomHoldUntil)) return;
    if (now.difference(_lastAutoZoomAt).inMilliseconds < 900) return;
    if ((sug - _zoom).abs() > 0.12) {
      _lastAutoZoomAt = now;
      _animateZoomTo(sug);
    }
  }

  String _dirPhrase(double mx, double my) {
    const th = 0.045;
    final h = mx > th ? '右' : (mx < -th ? '左' : '');
    final v = my > th ? '下' : (my < -th ? '上' : '');
    if (h.isNotEmpty && v.isNotEmpty) return '手机向$h$v微移';
    if (h.isNotEmpty) return '手机向$h平移一点';
    if (v.isNotEmpty) return '手机向$v微移';
    return '';
  }

  String _guideText(Map<String, dynamic>? comp) {
    if (comp == null) return 'AI 正在识别画面主体…';
    if (comp['ok'] != true) return '把镜头对准主体，AI 正在识别构图…';
    if (comp['ready'] == true) return '构图到位，保持稳定，可以按快门了';
    final mx = (comp['moveX'] as num?)?.toDouble() ?? 0;
    final my = (comp['moveY'] as num?)?.toDouble() ?? 0;
    final area = (comp['area'] as num?)?.toDouble() ?? 0;
    final sug = (comp['suggestZoom'] as num?)?.toDouble() ?? _zoom;
    final parts = <String>[];
    final dir = _dirPhrase(mx, my);
    if (dir.isNotEmpty) parts.add(dir);
    if (area < 0.06) {
      if (_zoom >= _maxZoom - 0.03) {
        parts.add('主体偏小，再靠近一点');
      } else if (_autoZoom) {
        parts.add('正在自动放大到 ${sug.toStringAsFixed(1)}x');
      } else {
        parts.add('主体偏小，可放到 ${sug.toStringAsFixed(1)}x');
      }
    } else if (area > 0.40) {
      if (_zoom <= 1.03) {
        parts.add('主体太满，后退半步');
      } else if (_autoZoom) {
        parts.add('正在自动缩小到 ${sug.toStringAsFixed(1)}x');
      } else {
        parts.add('主体偏满，可缩到 ${sug.toStringAsFixed(1)}x');
      }
    }
    if (parts.isEmpty) return '构图不错，再微调一下角度';
    return parts.join(' · ');
  }

  // MARK: - 拍摄

  Future<void> _capture() async {
    if (_busy || !_ready) return;
    setState(() => _busy = true);
    final modeName = {
      ShootMode.photo: 'photo',
      ShootMode.burst: 'burst',
      ShootMode.motion: 'motion',
      ShootMode.phantom: 'phantom',
    }[_mode]!;
    try {
      await _native.invokeMethod('capture', {'mode': modeName});
      _toast({
        ShootMode.photo: '已显影并保存到相册',
        ShootMode.burst: '连拍 5 张已保存',
        ShootMode.motion: '动态照片（照片 + 3 秒视频）已保存',
        ShootMode.phantom: '高分辨率显影已保存',
      }[_mode]!);
    } catch (e) {
      _toast('拍摄失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _switchCamera() async {
    _zoomAnim?.cancel();
    _autoZooming = false;
    final res = await _native.invokeMethod('switchCamera');
    if (!mounted) return;
    final map = res is Map ? Map<String, dynamic>.from(res) : null;
    final rawMax = (map?['maxZoom'] as num?)?.toDouble() ?? kZoomCap;
    setState(() {
      _isFront = map?['front'] == true;
      _maxZoom = rawMax.clamp(1.0, kZoomCap).toDouble();
      _zoom = 1.0;
      _comp = null;
      _zoomHoldUntil = DateTime.now().add(const Duration(seconds: 1));
    });
    _native.invokeMethod('setZoom', {'level': 1.0});
  }

  _PreviewMap _previewMap(Size size) {
    final s = math.max(size.width / kPreviewW, size.height / kPreviewH);
    final dw = kPreviewW * s;
    final dh = kPreviewH * s;
    return _PreviewMap((size.width - dw) / 2, (size.height - dh) / 2, dw, dh);
  }

  void _onPreviewTap(TapDownDetails d) {
    final size = MediaQuery.of(context).size;
    final m = _previewMap(size);
    final u = ((d.localPosition.dx - m.ox) / m.dw).clamp(0.0, 1.0);
    final v = ((d.localPosition.dy - m.oy) / m.dh).clamp(0.0, 1.0);
    // 预览为物理旋转后的竖屏画面；换算成传感器坐标（前摄画面水平镜像）
    final double fx;
    final double fy;
    if (_isFront) {
      // 前摄画面在着色器内做了水平镜像：显示坐标 u 先还原为未镜像的 u' = 1 - u
      fx = v;
      fy = u;
    } else {
      fx = v;
      fy = 1.0 - u;
    }
    _native.invokeMethod('setFocusPoint', {'x': fx, 'y': fy});
    _toast('已对焦 / 点测光');
  }

  // MARK: - Build

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: _error != null
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text(_error!,
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: Colors.white70)),
              ),
            )
          : Stack(children: [
              Positioned.fill(child: _preview()),
              if (_aiCompose && _comp != null)
                Positioned.fill(
                  child: IgnorePointer(
                    child: LayoutBuilder(
                      builder: (context, c) => CustomPaint(
                        size: Size(c.maxWidth, c.maxHeight),
                        painter: _CompositionPainter(
                          comp: _comp!,
                          map: _previewMap(Size(c.maxWidth, c.maxHeight)),
                        ),
                      ),
                    ),
                  ),
                ),
              if (_showGrid && !_aiCompose)
                Positioned.fill(child: IgnorePointer(child: _grid())),
              _topBar(),
              if (_toastText.isNotEmpty) _toastWidget(),
              Align(alignment: Alignment.bottomCenter, child: _bottomBar()),
              if (_showTuning) _tuningPanel(),
            ]),
    );
  }

  Widget _preview() {
    final id = _textureId;
    if (id == null) {
      return const Center(child: CircularProgressIndicator());
    }
    return GestureDetector(
      onTapDown: _onPreviewTap,
      child: ClipRect(
        child: FittedBox(
          fit: BoxFit.cover,
          child: SizedBox(
            width: kPreviewW,
            height: kPreviewH,
            child: Texture(textureId: id),
          ),
        ),
      ),
    );
  }

  Widget _grid() {
    return CustomPaint(painter: _GridPainter());
  }

  Widget _topBar() {
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
            IconButton(
              icon: Icon(_showGrid ? Icons.grid_3x3 : Icons.grid_off, color: Colors.white),
              onPressed: () => setState(() => _showGrid = !_showGrid),
              tooltip: '九宫格',
            ),
            const Text('PhotonCamera · Metal GPU',
                style: TextStyle(color: Colors.white70, fontSize: 12, letterSpacing: 0.5)),
            IconButton(
              icon: const Icon(Icons.upload_file, color: Colors.white),
              onPressed: () => _native.invokeMethod('pickLutFile'),
              tooltip: '导入 .cube LUT',
            ),
          ]),
          const SizedBox(height: 6),
          SizedBox(
            height: 34,
            child: ListView(
              scrollDirection: Axis.horizontal,
              children: [
                for (final name in [...kBuiltinLuts, if (_customLutName != null) _customLutName!])
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    child: ChoiceChip(
                      label: Text(name, style: const TextStyle(fontSize: 12)),
                      selected: _lutName == name,
                      selectedColor: Colors.amber,
                      backgroundColor: Colors.black54,
                      labelStyle: TextStyle(
                          color: _lutName == name ? Colors.black : Colors.white),
                      onSelected: (_) {
                        setState(() => _lutName = name);
                        _pushLut();
                      },
                    ),
                  ),
              ],
            ),
          ),
          if (_lutName != '关闭')
            Row(children: [
              const Text('LUT', style: TextStyle(color: Colors.white70, fontSize: 11)),
              Expanded(
                child: Slider(
                  value: _lutStrength,
                  min: 0,
                  max: 1,
                  onChanged: (v) {
                    setState(() => _lutStrength = v);
                    _pushLut();
                  },
                ),
              ),
              Text('${(_lutStrength * 100).round()}%',
                  style: const TextStyle(color: Colors.white70, fontSize: 11)),
            ]),
          if (_aiCompose) ...[
            const SizedBox(height: 8),
            _guidanceCard(),
          ],
        ]),
      ),
    );
  }

  Widget _guidanceCard() {
    final comp = _comp;
    final ok = comp != null && comp['ok'] == true;
    final ready = ok && comp['ready'] == true;
    final score = ok ? (comp['score'] as num?)?.toInt() ?? 0 : 0;
    final accent = ready ? kReadyColor : Colors.amber;
    final mx = ok ? (comp['moveX'] as num?)?.toDouble() ?? 0 : 0.0;
    final my = ok ? (comp['moveY'] as num?)?.toDouble() ?? 0 : 0.0;
    final showArrow = ok && !ready && (mx * mx + my * my) > 0.0025;
    final arrowAngle = math.atan2(mx, -my);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: Colors.black.withOpacity(0.62),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: ready ? kReadyColor : Colors.white24, width: 1),
      ),
      child: Row(children: [
        Container(
          width: 40,
          height: 40,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            border: Border.all(color: accent, width: 2.5),
          ),
          child: Text(ok ? '$score' : '--',
              style: TextStyle(color: accent, fontSize: 13, fontWeight: FontWeight.w600)),
        ),
        const SizedBox(width: 10),
        if (showArrow) ...[
          Transform.rotate(
            angle: arrowAngle,
            child: Icon(Icons.arrow_upward_rounded, color: Colors.amber, size: 22),
          ),
          const SizedBox(width: 4),
        ],
        Expanded(
          child: Text(_guideText(comp),
              style: const TextStyle(color: Colors.white, fontSize: 12.5, height: 1.25)),
        ),
        const SizedBox(width: 6),
        GestureDetector(
          onTap: () => setState(() => _autoZoom = !_autoZoom),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
            decoration: BoxDecoration(
              color: _autoZoom ? Colors.amber : Colors.white24,
              borderRadius: BorderRadius.circular(10),
            ),
            child: Text(_autoZoom ? '自动缩放·开' : '自动缩放·关',
                style: TextStyle(
                    color: _autoZoom ? Colors.black : Colors.white70, fontSize: 10)),
          ),
        ),
      ]),
    );
  }

  Widget _toastWidget() {
    return Align(
      alignment: const Alignment(0, -0.30),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        decoration: BoxDecoration(
            color: Colors.black.withOpacity(0.75), borderRadius: BorderRadius.circular(18)),
        child: Text(_toastText, style: const TextStyle(color: Colors.white, fontSize: 13)),
      ),
    );
  }

  Widget _zoomPreset(double value) {
    final target = value.clamp(1.0, _maxZoom).toDouble();
    final active = (_zoom - target).abs() < 0.03;
    final label = '${value.toStringAsFixed(1)}x';
    return GestureDetector(
      onTap: () => _manualZoomTo(target),
      child: Container(
        margin: const EdgeInsets.only(left: 5),
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
        decoration: BoxDecoration(
          color: active ? Colors.amber : Colors.white24,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Text(label,
            style: TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w600,
                color: active ? Colors.black : Colors.white)),
      ),
    );
  }

  Widget _bottomButton({
    required IconData icon,
    required String label,
    required bool active,
    required VoidCallback onTap,
  }) {
    final color = active ? Colors.amber : Colors.white;
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: SizedBox(
        width: 52,
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Icon(icon, color: color, size: 24),
          const SizedBox(height: 2),
          Text(label, style: TextStyle(color: color, fontSize: 10)),
        ]),
      ),
    );
  }

  Widget _shutter() {
    final ready = _aiCompose && _comp != null && _comp!['ready'] == true;
    final ringColor = ready ? kReadyColor : Colors.white;
    final fillColor = _busy ? Colors.amber : (ready ? kReadyColor : Colors.white);
    return GestureDetector(
      onTap: _capture,
      child: Container(
        width: 72,
        height: 72,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          border: Border.all(color: ringColor, width: 4),
        ),
        child: Padding(
          padding: const EdgeInsets.all(6),
          child: Container(
            decoration: BoxDecoration(shape: BoxShape.circle, color: fillColor),
          ),
        ),
      ),
    );
  }

  Widget _bottomBar() {
    return Container(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [Colors.transparent, Colors.black87]),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            SegmentedButton<ShootMode>(
              segments: const [
                ButtonSegment(value: ShootMode.photo, label: Text('照片')),
                ButtonSegment(value: ShootMode.burst, label: Text('连拍')),
                ButtonSegment(value: ShootMode.motion, label: Text('动态')),
                ButtonSegment(value: ShootMode.phantom, label: Text('幻影')),
              ],
              selected: {_mode},
              onSelectionChanged: (s) => setState(() => _mode = s.first),
            ),
            const SizedBox(height: 8),
            Text('${_recipe.name} · ${_recipe.desc}',
                style: const TextStyle(color: Colors.white70, fontSize: 12)),
            const SizedBox(height: 6),
            SizedBox(
              height: 40,
              child: ListView.builder(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                itemCount: kRecipes.length,
                itemBuilder: (context, i) {
                  final r = kRecipes[i];
                  final sel = r.id == _recipe.id;
                  return GestureDetector(
                    onTap: () => _setRecipe(r),
                    child: Container(
                      margin: const EdgeInsets.symmetric(horizontal: 4),
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: sel ? Colors.amber : Colors.white24,
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: Text(r.name,
                          style: TextStyle(
                              color: sel ? Colors.black : Colors.white, fontSize: 12)),
                    ),
                  );
                },
              ),
            ),
            const SizedBox(height: 4),
            // 变焦条：1.0x —— 2.5x（上限）
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14),
              child: Row(children: [
                SizedBox(
                  width: 44,
                  child: Text(
                    '${_zoom.toStringAsFixed(1)}x',
                    style: TextStyle(
                      color: _autoZooming ? Colors.amber : Colors.white,
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                Expanded(
                  child: SliderTheme(
                    data: SliderTheme.of(context).copyWith(
                      trackHeight: 2,
                      thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
                      overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
                    ),
                    child: Slider(
                      value: _zoom.clamp(1.0, _maxZoom).toDouble(),
                      min: 1.0,
                      max: _maxZoom,
                      onChanged: _manualZoomTo,
                    ),
                  ),
                ),
                _zoomPreset(1.0),
                _zoomPreset(1.5),
                _zoomPreset(2.0),
                _zoomPreset(2.5),
              ]),
            ),
            const SizedBox(height: 4),
            Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
              _bottomButton(
                icon: Icons.auto_awesome,
                label: 'AI构图',
                active: _aiCompose,
                onTap: _toggleAiCompose,
              ),
              _bottomButton(
                icon: Icons.tune,
                label: '调色',
                active: _showTuning,
                onTap: () => setState(() => _showTuning = true),
              ),
              _shutter(),
              _bottomButton(
                icon: Icons.cameraswitch,
                label: '翻转',
                active: false,
                onTap: _switchCamera,
              ),
              const SizedBox(width: 52),
            ]),
          ]),
        ),
      ),
    );
  }

  Widget _tuningPanel() {
    final items = <String, double>{
      '曝光 EV': _recipe.exposure,
      '对比度': _recipe.contrast,
      '高光': _recipe.highlights,
      '阴影': _recipe.shadows,
      '饱和度': _recipe.saturation,
      '色温': _recipe.temperature,
      '色调': _recipe.tint,
      '暗角': _recipe.vignette,
      '颗粒': _recipe.grain,
      '褪色': _recipe.fade,
      '留银冲洗': _recipe.bleachBypass,
      'HDF 柔光': _recipe.bloom,
      '锐化': _recipe.sharpen,
    };
    return Container(
      color: Colors.black.withOpacity(0.94),
      child: SafeArea(
        child: Column(children: [
          Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
            const Padding(
              padding: EdgeInsets.all(14),
              child: Text('Color Recipes · 实时 GPU 显影',
                  style: TextStyle(color: Colors.white, fontSize: 15)),
            ),
            TextButton(
              onPressed: () => _setRecipe(kRecipes[0]),
              child: const Text('重置'),
            ),
            IconButton(
              icon: const Icon(Icons.close, color: Colors.white),
              onPressed: () => setState(() => _showTuning = false),
            ),
          ]),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              children: items.entries.map((e) {
                final key = e.key;
                final min = key == '曝光 EV' ? -3.0 : (key == '暗角' ||
                    key == '颗粒' || key == '褪色' || key == '留银冲洗' ||
                    key == 'HDF 柔光' || key == '锐化' ? 0.0 : -1.0);
                final max = key == '曝光 EV' ? 3.0 : 1.0;
                return Row(children: [
                  SizedBox(width: 82, child: Text(key,
                      style: const TextStyle(color: Colors.white70, fontSize: 12))),
                  Expanded(
                    child: Slider(
                      value: e.value.clamp(min, max),
                      min: min,
                      max: max,
                      onChanged: (v) {
                        _setRecipe(_recipe.copyWith(
                          exposure: key == '曝光 EV' ? v : _recipe.exposure,
                          contrast: key == '对比度' ? v : _recipe.contrast,
                          highlights: key == '高光' ? v : _recipe.highlights,
                          shadows: key == '阴影' ? v : _recipe.shadows,
                          saturation: key == '饱和度' ? v : _recipe.saturation,
                          temperature: key == '色温' ? v : _recipe.temperature,
                          tint: key == '色调' ? v : _recipe.tint,
                          vignette: key == '暗角' ? v : _recipe.vignette,
                          grain: key == '颗粒' ? v : _recipe.grain,
                          fade: key == '褪色' ? v : _recipe.fade,
                          bleachBypass: key == '留银冲洗' ? v : _recipe.bleachBypass,
                          bloom: key == 'HDF 柔光' ? v : _recipe.bloom,
                          sharpen: key == '锐化' ? v : _recipe.sharpen,
                        ));
                      },
                    ),
                  ),
                  SizedBox(width: 40, child: Text(e.value.toStringAsFixed(2),
                      textAlign: TextAlign.right,
                      style: const TextStyle(color: Colors.white60, fontSize: 11))),
                ]);
              }).toList(),
            ),
          ),
        ]),
      ),
    );
  }
}

/// 预览画面（1080x1920，BoxFit.cover 居中裁剪）在屏幕上的实际映射
class _PreviewMap {
  final double ox;
  final double oy;
  final double dw;
  final double dh;
  const _PreviewMap(this.ox, this.oy, this.dw, this.dh);
  Offset toScreen(double u, double v) => Offset(ox + u * dw, oy + v * dh);
}

/// AI 构图叠加层：三分线 + 主体框 + 三分目标点 + 主体到目标的引导箭头
class _CompositionPainter extends CustomPainter {
  final Map<String, dynamic> comp;
  final _PreviewMap map;

  _CompositionPainter({required this.comp, required this.map});

  double _f(String key, [double fallback = 0.5]) =>
      (comp[key] as num?)?.toDouble() ?? fallback;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.clipRect(Offset.zero & size);

    // 三分线（AI 模式内置构图网格）
    final gridPaint = Paint()
      ..color = Colors.white.withOpacity(0.16)
      ..strokeWidth = 0.8;
    for (int i = 1; i < 3; i++) {
      final xs = map.ox + map.dw * i / 3;
      final ys = map.oy + map.dh * i / 3;
      canvas.drawLine(Offset(xs, 0), Offset(xs, size.height), gridPaint);
      canvas.drawLine(Offset(0, ys), Offset(size.width, ys), gridPaint);
    }

    if (comp['ok'] != true) {
      canvas.restore();
      return;
    }

    final u = _f('cx');
    final v = _f('cy');
    final tx = _f('tx', 0.5);
    final ty = _f('ty', 0.5);
    final bx = _f('bx', 0.3);
    final by = _f('by', 0.3);
    final bw = _f('bw', 0.4);
    final bh = _f('bh', 0.4);
    final ready = comp['ready'] == true;
    final accent = ready ? kReadyColor : Colors.amber;

    // 主体识别框
    final rect = Rect.fromPoints(
      map.toScreen(bx, by),
      map.toScreen(bx + bw, by + bh),
    ).inflate(2);
    final boxPaint = Paint()
      ..color = accent.withOpacity(0.9)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.6;
    canvas.drawRRect(
      RRect.fromRectAndRadius(rect, const Radius.circular(10)),
      boxPaint,
    );

    // 主体加权中心
    final subjectPt = map.toScreen(u, v);
    canvas.drawCircle(subjectPt, 3.5, Paint()..color = accent);

    // 目标构图点（三分点或中心）
    final targetPt = map.toScreen(tx, ty);
    canvas.drawCircle(
      targetPt,
      22,
      Paint()
        ..color = accent.withOpacity(0.35)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.2,
    );
    canvas.drawCircle(
      targetPt,
      15,
      Paint()
        ..color = accent
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.8,
    );
    canvas.drawCircle(targetPt, 2.5, Paint()..color = accent);

    // 主体 → 目标点：引导箭头（提示把框移到圈里）
    final dist = (targetPt - subjectPt).distance;
    if (!ready && dist > 26) {
      final dir = targetPt - subjectPt;
      final perp = Offset(-dir.dy, dir.dx) / dist;
      final mid = Offset.lerp(subjectPt, targetPt, 0.5)! + perp * (dist * 0.18);
      final path = Path()
        ..moveTo(subjectPt.dx, subjectPt.dy)
        ..quadraticBezierTo(mid.dx, mid.dy, targetPt.dx, targetPt.dy);
      canvas.drawPath(
        path,
        Paint()
          ..color = Colors.cyanAccent.withOpacity(0.85)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.0
          ..strokeCap = StrokeCap.round,
      );
      final tangent = targetPt - mid;
      final ang = math.atan2(tangent.dy, tangent.dx);
      const headLen = 12.0;
      final p1 = targetPt - Offset(math.cos(ang - 0.5), math.sin(ang - 0.5)) * headLen;
      final p2 = targetPt - Offset(math.cos(ang + 0.5), math.sin(ang + 0.5)) * headLen;
      final head = Path()
        ..moveTo(targetPt.dx, targetPt.dy)
        ..lineTo(p1.dx, p1.dy)
        ..lineTo(p2.dx, p2.dy)
        ..close();
      canvas.drawPath(head, Paint()..color = Colors.cyanAccent.withOpacity(0.95));
    }

    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _CompositionPainter oldDelegate) => true;
}

class _GridPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = Colors.white.withOpacity(0.35)
      ..strokeWidth = 0.8;
    for (int i = 1; i < 3; i++) {
      canvas.drawLine(Offset(size.width * i / 3, 0),
          Offset(size.width * i / 3, size.height), paint);
      canvas.drawLine(Offset(0, size.height * i / 3),
          Offset(size.width, size.height * i / 3), paint);
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
