import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'color_recipes.dart';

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
  double _maxZoom = 2.0;
  bool _showGrid = false;
  bool _showTuning = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _native.setMethodCallHandler(_onNativeCall);
    _start();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _native.invokeMethod('stop');
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && !_ready) _start();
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
    }
  }

  Future<void> _start() async {
    try {
      final res = await _native.invokeMethod('start');
      final map = Map<String, dynamic>.from(res as Map);
      if (!mounted) return;
      setState(() {
        _textureId = map['textureId'] as int?;
        _maxZoom = (map['maxZoom'] as num?)?.toDouble() ?? 2.0;
        _ready = _textureId != null;
        _error = null;
      });
      _pushRecipe();
      _pushLut();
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

  void _onPreviewTap(TapDownDetails d) {
    final size = MediaQuery.of(context).size;
    final ux = (d.localPosition.dx / size.width).clamp(0.0, 1.0);
    final uy = (d.localPosition.dy / size.height).clamp(0.0, 1.0);
    // 预览旋转 90°，映射到传感器坐标
    _native.invokeMethod('setFocusPoint', {'x': 1.0 - uy, 'y': ux});
    _toast('已对焦 / 点测光');
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: _error != null
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text(_error!, textAlign: TextAlign.center,
                    style: const TextStyle(color: Colors.white70)),
              ),
            )
          : Stack(children: [
              Positioned.fill(child: _preview()),
              if (_showGrid) Positioned.fill(child: IgnorePointer(child: _grid())),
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
      child: FittedBox(
        fit: BoxFit.cover,
        child: RotatedBox(
          quarterTurns: 1,
          child: SizedBox(
            width: 1920,
            height: 1080,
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
        ]),
      ),
    );
  }

  Widget _toastWidget() {
    return Positioned(
      top: 150,
      left: 0,
      right: 0,
      child: Center(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          decoration: BoxDecoration(
              color: Colors.black.withOpacity(0.75), borderRadius: BorderRadius.circular(18)),
          child: Text(_toastText, style: const TextStyle(color: Colors.white, fontSize: 13)),
        ),
      ),
    );
  }

  Widget _bottomBar() {
    return Container(
      padding: const EdgeInsets.only(bottom: 14),
      decoration: const BoxDecoration(
        gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter,
            colors: [Colors.transparent, Colors.black87]),
      ),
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
        const SizedBox(height: 10),
        Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
          SizedBox(
            width: 78,
            child: Column(children: [
              Text('${_zoom.toStringAsFixed(1)}x',
                  style: const TextStyle(color: Colors.white, fontSize: 12)),
              Slider(
                value: _zoom,
                min: 1.0,
                max: _maxZoom,
                onChanged: (v) {
                  setState(() => _zoom = v);
                  _native.invokeMethod('setZoom', {'level': v});
                },
              ),
            ]),
          ),
          IconButton(
            icon: const Icon(Icons.tune, color: Colors.white),
            onPressed: () => setState(() => _showTuning = true),
            tooltip: '13 项调色参数',
          ),
          GestureDetector(
            onTap: _capture,
            child: Container(
              width: 72,
              height: 72,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(color: Colors.white, width: 4),
              ),
              child: Padding(
                padding: const EdgeInsets.all(6),
                child: Container(
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: _busy ? Colors.amber : Colors.white,
                  ),
                ),
              ),
            ),
          ),
          IconButton(
            icon: const Icon(Icons.cameraswitch, color: Colors.white),
            onPressed: () async {
              await _native.invokeMethod('switchCamera');
            },
            tooltip: '前后切换',
          ),
          const SizedBox(width: 50),
        ]),
      ]),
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

class _GridPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = Colors.white.withOpacity(0.35)..strokeWidth = 0.8;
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
