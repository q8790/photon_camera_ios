import 'package:camera/camera.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:gal/gal.dart';

import 'color_recipes.dart';
import 'lut3d.dart';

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
  List<CameraDescription> _cameras = [];
  CameraController? _controller;
  int _cameraIndex = 0;
  bool _ready = false;
  String? _error;

  ShootMode _mode = ShootMode.photo;
  ColorRecipe _recipe = kRecipes[1]; // 默认：徕卡生动
  Lut3D? _lut;
  double _lutStrength = 0.85;
  double _zoom = 1.0;
  double _maxZoom = 2.0;
  bool _showGrid = false;
  bool _processing = false;
  String _status = '';

  final List<Lut3D> _builtinLuts = [
    buildBuiltinLut('cinematic'),
    buildBuiltinLut('leica'),
    buildBuiltinLut('fuji'),
  ];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _initCamera();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _controller?.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final ctrl = _controller;
    if (ctrl == null || !ctrl.value.isInitialized) return;
    if (state == AppLifecycleState.inactive) {
      ctrl.dispose();
      setState(() => _ready = false);
    } else if (state == AppLifecycleState.resumed) {
      _initCamera();
    }
  }

  Future<void> _initCamera({int? index}) async {
    try {
      if (_cameras.isEmpty) _cameras = await availableCameras();
      if (_cameras.isEmpty) {
        setState(() => _error = '未找到可用摄像头');
        return;
      }
      int target = index ?? _cameraIndex;
      if (target >= _cameras.length) target = 0;
      _controller?.dispose();
      final preset = _mode == ShootMode.phantom
          ? ResolutionPreset.ultraHigh
          : ResolutionPreset.high;
      final ctrl = CameraController(
        _cameras[target],
        preset,
        enableAudio: false,
        imageFormatGroup: ImageFormatGroup.bgra8888,
      );
      await ctrl.initialize();
      double maxZoom = 1.0;
      try { maxZoom = await ctrl.getMaxZoomLevel(); } catch (_) {}
      setState(() {
        _controller = ctrl;
        _cameraIndex = target;
        _maxZoom = maxZoom;
        _zoom = 1.0;
        _ready = true;
        _error = null;
      });
    } on CameraException catch (e) {
      setState(() => _error = '相机初始化失败：${e.description}\n请在设置中授权相机权限');
    } catch (e) {
      setState(() => _error = '相机初始化失败：$e');
    }
  }

  void _switchCamera() {
    if (_cameras.length < 2) return;
    _initCamera(index: _cameraIndex == 0 ? 1 : 0);
  }

  Future<void> _setZoom(double z) async {
    final v = z.clamp(1.0, _maxZoom);
    try {
      await _controller?.setZoomLevel(v);
      setState(() => _zoom = v);
    } catch (_) {}
  }

  void _onTapPreview(TapDownDetails details) {
    final ctrl = _controller;
    if (ctrl == null || !ctrl.value.isInitialized) return;
    final p = details.localPosition;
    final norm = Offset(
      (p.dx / MediaQuery.of(context).size.width).clamp(0.0, 1.0),
      (p.dy / MediaQuery.of(context).size.height).clamp(0.0, 1.0),
    );
    // 注意：预览尺寸为横置，坐标做旋转映射
    ctrl.setFocusPoint(Offset(norm.dy, 1 - norm.dx));
    ctrl.setExposurePoint(Offset(norm.dy, 1 - norm.dx));
    _flashFocusRing(p);
  }

  Offset? _focusRing;
  void _flashFocusRing(Offset p) {
    setState(() => _focusRing = p);
    Future.delayed(const Duration(milliseconds: 700), () {
      if (mounted) setState(() => _focusRing = null);
    });
  }

  List<double> get _previewMatrix {
    final a = buildRecipeMatrix(_recipe);
    if (_lut == null || _lutStrength <= 0) return a;
    final b = _lut!.fitPreviewMatrix();
    final s = _lutStrength.clamp(0.0, 1.0);
    return List<double>.generate(20, (i) => a[i] * (1 - s) + b[i] * s);
  }

  String get _effectName => _lut != null ? _lut!.name : _recipe.name;

  // ---------- 拍摄与显影 ----------
  Future<Uint8List> _develop(Uint8List raw) async {
    var out = await compute(_renderArgs, _RenderArgs(raw, _recipe));
    if (_lut != null && _lutStrength > 0) {
      out = await compute(_lutArgs, _LutArgs(out, _lut!, _lutStrength));
    }
    return out;
  }

  Future<void> _shoot() async {
    final ctrl = _controller;
    if (ctrl == null || !ctrl.value.isInitialized || _processing) return;
    setState(() { _processing = true; _status = '显影中…'; });
    try {
      switch (_mode) {
        case ShootMode.photo:
        case ShootMode.phantom:
          final file = await ctrl.takePicture();
          final out = await _develop(await file.readAsBytes());
          await Gal.putImageBytes(out, album: 'PhotonCamera');
          _toast('已保存 · $_effectName');
          break;
        case ShootMode.burst:
          for (int i = 0; i < 5; i++) {
            setState(() => _status = '连拍 ${i + 1}/5');
            final file = await ctrl.takePicture();
            final out = await _develop(await file.readAsBytes());
            await Gal.putImageBytes(out, album: 'PhotonCamera');
          }
          _toast('连拍 5 张已保存');
          break;
        case ShootMode.motion:
          final file = await ctrl.takePicture();
          final out = await _develop(await file.readAsBytes());
          await Gal.putImageBytes(out, album: 'PhotonCamera');
          setState(() => _status = '录制动态片段…');
          await ctrl.startVideoRecording();
          await Future<void>.delayed(const Duration(seconds: 3));
          final video = await ctrl.stopVideoRecording();
          await Gal.putVideo(video.path);
          _toast('动态照片已保存（照片 + 3 秒视频）');
          break;
      }
    } catch (e) {
      _toast('拍摄失败：$e');
    } finally {
      if (mounted) setState(() { _processing = false; _status = ''; });
    }
  }

  void _toast(String msg) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(msg),
        backgroundColor: Colors.black87,
      ));
    }
  }

  // ---------- UI ----------
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: _error != null
          ? Center(child: Padding(
              padding: const EdgeInsets.all(24),
              child: Text(_error!, textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.white70)),
            ))
          : Stack(children: [
              Positioned.fill(
                child: GestureDetector(
                  onTapDown: _onTapPreview,
                  child: (_ready && _controller != null)
                      ? ColorFiltered(
                          colorFilter: ColorFilter.matrix(_previewMatrix),
                          child: CameraPreview(_controller!),
                        )
                      : const Center(child: CircularProgressIndicator()),
                ),
              ),
              if (_recipe.vignette > 0)
                Positioned.fill(
                  child: IgnorePointer(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: RadialGradient(
                          colors: [Colors.transparent,
                            Colors.black.withOpacity(_recipe.vignette * 0.75)],
                          stops: const [0.55, 1.0],
                        ),
                      ),
                    ),
                  ),
                ),
              if (_showGrid) const _GridOverlay(),
              if (_focusRing != null)
                Positioned(
                  left: _focusRing!.dx - 26,
                  top: _focusRing!.dy - 26,
                  child: IgnorePointer(
                    child: Container(
                      width: 52, height: 52,
                      decoration: BoxDecoration(
                        border: Border.all(color: Colors.amber, width: 1.5),
                        borderRadius: BorderRadius.circular(8),
                      ),
                    ),
                  ),
                ),
              _topBar(),
              Align(alignment: Alignment.bottomCenter, child: _bottomBar()),
              if (_processing)
                Positioned.fill(
                  child: Container(
                    color: Colors.black54,
                    child: Center(child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const CircularProgressIndicator(),
                        const SizedBox(height: 12),
                        Text(_status, style: const TextStyle(color: Colors.white70)),
                      ],
                    )),
                  ),
                ),
            ]),
    );
  }

  Widget _topBar() {
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(children: [
          Row(children: [
            IconButton(
              icon: const Icon(Icons.grid_on),
              color: _showGrid ? Colors.amber : Colors.white,
              onPressed: () => setState(() => _showGrid = !_showGrid),
            ),
            const Spacer(),
            Text('PhotonCamera · $_effectName',
                style: const TextStyle(fontSize: 13, color: Colors.white, shadows: [Shadow(blurRadius: 4)])),
            const Spacer(),
            IconButton(
              icon: const Icon(Icons.cameraswitch),
              onPressed: _switchCamera,
            ),
          ]),
          const SizedBox(height: 6),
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
        ]),
      ),
    );
  }

  Widget _bottomBar() {
    return Container(
      padding: const EdgeInsets.only(bottom: 16),
      decoration: const BoxDecoration(
        gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter,
            colors: [Colors.transparent, Colors.black54]),
      ),
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        Row(mainAxisAlignment: MainAxisAlignment.center, children: [
          for (final z in [1.0, 2.0, _maxZoom])
            if (z <= _maxZoom + 0.01)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 5),
                child: ChoiceChip(
                  label: Text('${z.toStringAsFixed(1)}x'),
                  selected: (_zoom - z).abs() < 0.05,
                  onSelected: (_) => _setZoom(z),
                ),
              ),
        ]),
        const SizedBox(height: 10),
        Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
          _roundButton(Icons.color_lens, 'LUT', _openLutSheet),
          GestureDetector(
            onTap: _shoot,
            child: Container(
              width: 74, height: 74,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(color: Colors.white, width: 4),
              ),
              child: Padding(
                padding: const EdgeInsets.all(6),
                child: Container(
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: _mode == ShootMode.burst ? Colors.amber : Colors.white,
                  ),
                ),
              ),
            ),
          ),
          _roundButton(Icons.tune, '调色', _openRecipeSheet),
        ]),
      ]),
    );
  }

  Widget _roundButton(IconData icon, String label, VoidCallback onTap) {
    return GestureDetector(
      onTap: onTap,
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        Container(
          width: 48, height: 48,
          decoration: BoxDecoration(
            color: Colors.white24,
            shape: BoxShape.circle,
            border: Border.all(color: Colors.white38),
          ),
          child: Icon(icon, color: Colors.white),
        ),
        const SizedBox(height: 4),
        Text(label, style: const TextStyle(fontSize: 11, color: Colors.white70)),
      ]),
    );
  }

  void _openLutSheet() {
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.black.withOpacity(0.92),
      builder: (context) => StatefulBuilder(
        builder: (context, setSheet) => Padding(
          padding: const EdgeInsets.all(16),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            const Text('LUT / 色彩配方', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
            const SizedBox(height: 12),
            SizedBox(
              height: 180,
              child: ListView(
                children: [
                  ListTile(
                    title: const Text('原片（关闭 LUT）'),
                    leading: Icon(Icons.radio_button_checked,
                        color: _lut == null ? Colors.amber : Colors.white54),
                    onTap: () { setState(() => _lut = null); Navigator.pop(context); },
                  ),
                  ..._builtinLuts.map((l) => ListTile(
                    title: Text(l.name),
                    leading: Icon(Icons.radio_button_checked,
                        color: _lut?.name == l.name ? Colors.amber : Colors.white54),
                    onTap: () { setState(() => _lut = l); Navigator.pop(context); },
                  )),
                  const Divider(),
                  ...kRecipes.map((r) => ListTile(
                    title: Text(r.name),
                    subtitle: Text(r.desc, style: const TextStyle(fontSize: 11)),
                    onTap: () {
                      setState(() { _lut = null; _recipe = r; });
                      Navigator.pop(context);
                    },
                  )),
                ],
              ),
            ),
            if (_lut != null) ...[
              Text('LUT 强度 ${(_lutStrength * 100).round()}%'),
              Slider(
                value: _lutStrength,
                min: 0, max: 1,
                onChanged: (v) => setSheet(() => setState(() => _lutStrength = v)),
              ),
            ],
          ]),
        ),
      ),
    );
  }

  void _openRecipeSheet() {
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.black.withOpacity(0.94),
      isScrollControlled: true,
      builder: (context) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.62,
        maxChildSize: 0.85,
        builder: (context, scroll) => Column(children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
            child: Row(children: [
              const Text('色彩配方 · Color Recipes',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
              const Spacer(),
              TextButton(
                onPressed: () => setState(() => _recipe = kRecipes[0]),
                child: const Text('重置'),
              ),
            ]),
          ),
          Expanded(
            child: ListView(
              controller: scroll,
              children: [
                _slider('曝光 EV', _recipe.exposure, -3, 3,
                    (v) => setState(() => _recipe = _recipe.copyWith(exposure: v))),
                _slider('对比度', _recipe.contrast, -1, 1,
                    (v) => setState(() => _recipe = _recipe.copyWith(contrast: v))),
                _slider('高光', _recipe.highlights, -1, 1,
                    (v) => setState(() => _recipe = _recipe.copyWith(highlights: v))),
                _slider('阴影', _recipe.shadows, -1, 1,
                    (v) => setState(() => _recipe = _recipe.copyWith(shadows: v))),
                _slider('饱和度', _recipe.saturation, -1, 1,
                    (v) => setState(() => _recipe = _recipe.copyWith(saturation: v))),
                _slider('色温', _recipe.temperature, -1, 1,
                    (v) => setState(() => _recipe = _recipe.copyWith(temperature: v))),
                _slider('色调', _recipe.tint, -1, 1,
                    (v) => setState(() => _recipe = _recipe.copyWith(tint: v))),
                const Divider(),
                _slider('暗角', _recipe.vignette, 0, 1,
                    (v) => setState(() => _recipe = _recipe.copyWith(vignette: v))),
                _slider('颗粒', _recipe.grain, 0, 1,
                    (v) => setState(() => _recipe = _recipe.copyWith(grain: v))),
                _slider('褪色', _recipe.fade, 0, 1,
                    (v) => setState(() => _recipe = _recipe.copyWith(fade: v))),
                _slider('留银冲洗', _recipe.bleachBypass, 0, 1,
                    (v) => setState(() => _recipe = _recipe.copyWith(bleachBypass: v))),
                _slider('HDF 柔光', _recipe.bloom, 0, 1,
                    (v) => setState(() => _recipe = _recipe.copyWith(bloom: v))),
                _slider('锐化', _recipe.sharpen, 0, 1,
                    (v) => setState(() => _recipe = _recipe.copyWith(sharpen: v))),
                const SizedBox(height: 12),
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 16),
                  child: Text('参考开源项目 bjzhou/PhotonCamera（Apache-2.0）',
                      style: TextStyle(fontSize: 11, color: Colors.white38)),
                ),
              ],
            ),
          ),
        ]),
      ),
    );
  }

  Widget _slider(String label, double value, double min, double max, ValueChanged<double> onChanged) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
      child: Row(children: [
        SizedBox(width: 74, child: Text(label, style: const TextStyle(fontSize: 12))),
        Expanded(child: Slider(value: value, min: min, max: max, onChanged: onChanged)),
        SizedBox(width: 46, child: Text(value.toStringAsFixed(2),
            textAlign: TextAlign.right, style: const TextStyle(fontSize: 11, color: Colors.white70))),
      ]),
    );
  }
}

class _GridOverlay extends StatelessWidget {
  const _GridOverlay();
  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: CustomPaint(painter: _GridPainter()),
    );
  }
}

class _GridPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final p = Paint()..color = Colors.white54..strokeWidth = 0.7;
    for (int i = 1; i < 3; i++) {
      canvas.drawLine(Offset(size.width * i / 3, 0),
          Offset(size.width * i / 3, size.height), p);
      canvas.drawLine(Offset(0, size.height * i / 3),
          Offset(size.width, size.height * i / 3), p);
    }
  }
  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

// ---------- Isolate 显影 ----------
class _RenderArgs {
  final Uint8List bytes;
  final ColorRecipe recipe;
  const _RenderArgs(this.bytes, this.recipe);
}

Uint8List _renderArgs(_RenderArgs args) => renderPhoto(args.bytes, args.recipe);

class _LutArgs {
  final Uint8List bytes;
  final Lut3D lut;
  final double strength;
  const _LutArgs(this.bytes, this.lut, this.strength);
}

Uint8List _lutArgs(_LutArgs args) =>
    applyLut(args.bytes, args.lut, args.strength);
