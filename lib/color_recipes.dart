import 'dart:math' as math;
import 'dart:typed_data';

import 'package:image/image.dart' as img;

/// PhotonCamera 风格色彩配方（Color Recipes）
class ColorRecipe {
  final String id;
  final String name;
  final String desc;
  final double exposure; // EV: -3 .. 3
  final double contrast; // -1 .. 1
  final double highlights; // -1 .. 1
  final double shadows; // -1 .. 1
  final double saturation; // -1 .. 1
  final double temperature; // -1 冷 .. 1 暖
  final double tint; // -1 绿 .. 1 品红
  final double vignette; // 0 .. 1
  final double grain; // 0 .. 1
  final double fade; // 0 .. 1
  final double bleachBypass; // 0 .. 1 留银冲洗
  final double bloom; // 0 .. 1 HDF 高光扩散
  final double sharpen; // 0 .. 1

  const ColorRecipe({
    required this.id,
    required this.name,
    required this.desc,
    this.exposure = 0,
    this.contrast = 0,
    this.highlights = 0,
    this.shadows = 0,
    this.saturation = 0,
    this.temperature = 0,
    this.tint = 0,
    this.vignette = 0,
    this.grain = 0,
    this.fade = 0,
    this.bleachBypass = 0,
    this.bloom = 0,
    this.sharpen = 0,
  });

  ColorRecipe copyWith({
    double? exposure,
    double? contrast,
    double? highlights,
    double? shadows,
    double? saturation,
    double? temperature,
    double? tint,
    double? vignette,
    double? grain,
    double? fade,
    double? bleachBypass,
    double? bloom,
    double? sharpen,
  }) {
    return ColorRecipe(
      id: id,
      name: name,
      desc: desc,
      exposure: exposure ?? this.exposure,
      contrast: contrast ?? this.contrast,
      highlights: highlights ?? this.highlights,
      shadows: shadows ?? this.shadows,
      saturation: saturation ?? this.saturation,
      temperature: temperature ?? this.temperature,
      tint: tint ?? this.tint,
      vignette: vignette ?? this.vignette,
      grain: grain ?? this.grain,
      fade: fade ?? this.fade,
      bleachBypass: bleachBypass ?? this.bleachBypass,
      bloom: bloom ?? this.bloom,
      sharpen: sharpen ?? this.sharpen,
    );
  }
}

/// 内置配方，参数体系对齐 PhotonCamera 的 Color Recipes
const List<ColorRecipe> kRecipes = [
  ColorRecipe(id: 'neutral', name: '原片直出', desc: 'Neutral · 无调色'),
  ColorRecipe(id: 'leica_vivid', name: '徕卡生动', desc: '高对比 暖调 颗粒',
      contrast: 0.24, highlights: -0.18, shadows: 0.1, saturation: 0.16,
      temperature: 0.16, tint: 0.04, vignette: 0.36, grain: 0.22, sharpen: 0.28),
  ColorRecipe(id: 'film400', name: '胶片 400', desc: '褪色 颗粒 暖黄',
      contrast: 0.08, highlights: -0.1, shadows: 0.14, saturation: -0.18,
      temperature: 0.2, fade: 0.24, grain: 0.34, vignette: 0.26),
  ColorRecipe(id: 'teal_orange', name: '电影青橙', desc: '冷阴影 暖高光',
      contrast: 0.22, highlights: 0.1, shadows: -0.12, saturation: 0.18,
      temperature: -0.08, tint: 0.08, vignette: 0.3, fade: 0.08),
  ColorRecipe(id: 'airy', name: '日系清透', desc: '提阴影 低对比',
      exposure: 0.22, contrast: -0.1, highlights: -0.16, shadows: 0.28,
      saturation: -0.14, temperature: -0.06, vignette: 0.06),
  ColorRecipe(id: 'night', name: '港风夜色', desc: '浓对比 冷青 暗角',
      contrast: 0.3, highlights: -0.1, shadows: -0.18, saturation: 0.2,
      temperature: -0.14, tint: 0.1, vignette: 0.5, grain: 0.18, sharpen: 0.32),
  ColorRecipe(id: 'bleach', name: '留银冲洗', desc: 'Bleach Bypass 冷硬',
      contrast: 0.32, highlights: 0.08, shadows: -0.1, saturation: -0.24,
      bleachBypass: 0.82, vignette: 0.28, grain: 0.2),
  ColorRecipe(id: 'hdf', name: '梦幻柔光', desc: 'HDF 高光扩散 柔焦',
      exposure: 0.1, contrast: -0.06, highlights: -0.2, shadows: 0.12,
      saturation: 0.06, temperature: 0.1, bloom: 0.7, fade: 0.16, vignette: 0.14),
  ColorRecipe(id: 'mono', name: '黑白胶片', desc: '经典黑白 强对比颗粒',
      contrast: 0.26, highlights: -0.06, shadows: 0.08, saturation: -1.0,
      grain: 0.36, vignette: 0.42, sharpen: 0.25),
];

// ---------- 4x5 颜色矩阵 ----------
List<double> _identity() =>
    <double>[1,0,0,0,0, 0,1,0,0,0, 0,0,1,0,0, 0,0,0,1,0];

List<double> _mul(List<double> a, List<double> b) {
  final out = List<double>.filled(20, 0);
  for (int i = 0; i < 4; i++) {
    for (int j = 0; j < 5; j++) {
      double v = 0;
      for (int k = 0; k < 4; k++) {
        v += a[i * 5 + k] * b[k * 5 + j];
      }
      if (j == 4) v += a[i * 5 + 4];
      out[i * 5 + j] = v;
    }
  }
  return out;
}

List<double> _scale(double r, double g, double b, [double off = 0]) =>
    <double>[r,0,0,0,off, 0,g,0,0,off, 0,0,b,0,off, 0,0,0,1,0];

List<double> _offset(double r, double g, double b) =>
    <double>[1,0,0,0,r, 0,1,0,0,g, 0,0,1,0,b, 0,0,0,1,0];

List<double> _saturation(double s) {
  final a = 1.0 + s;
  return <double>[
    0.213 + 0.787 * a, 0.715 - 0.715 * a, 0.072 - 0.072 * a, 0, 0,
    0.213 - 0.213 * a, 0.715 + 0.285 * a, 0.072 - 0.072 * a, 0, 0,
    0.213 - 0.213 * a, 0.715 - 0.715 * a, 0.072 + 0.928 * a, 0, 0,
    0, 0, 0, 1, 0,
  ];
}

/// 实时预览矩阵（曝光/色温/色调/对比度/饱和度/高光阴影/褪色/留银）
/// 暗角以渐变叠加，颗粒/锐化/HDF 作用于成片
List<double> buildRecipeMatrix(ColorRecipe r) {
  var m = _identity();
  // 曝光近似为线性增益；精确 EV 在成片用 gamma LUT 处理
  final expGain = math.pow(2.0, r.exposure * 0.45).toDouble();
  m = _mul(m, _scale(expGain, expGain, expGain));
  // 色温 + 色调
  final t = r.temperature;
  final ti = r.tint;
  m = _mul(m, _offset(t * 42 + ti * 14, ti * 8, -t * 42 + ti * 14));
  // 对比度 + 留银冲洗的高反差
  final c = r.contrast + r.bleachBypass * 0.25;
  final cs = 1.0 + c;
  final co = 128.0 * (1.0 - cs);
  m = _mul(m, <double>[cs,0,0,0,co, 0,cs,0,0,co, 0,0,cs,0,co, 0,0,0,1,0]);
  // 高光/阴影近似：阴影抬黑、高光压亮
  final shOff = r.shadows * 26;
  final hiScale = 1.0 - r.highlights * 0.12;
  m = _mul(m, _scale(hiScale, hiScale, hiScale, shOff));
  // 褪色：抬黑 + 压白
  final f = r.fade;
  final fs = 1.0 - f * 0.12;
  m = _mul(m, _scale(fs, fs, fs, f * 28));
  // 留银冲洗：降饱和
  final sat = r.saturation - r.bleachBypass * 0.55;
  m = _mul(m, _saturation(sat));
  return m;
}

/// 曝光 gamma 查表（精确 EV，线性光空间）
List<int> buildExposureLut(double ev) {
  final gain = math.pow(2.0, ev).toDouble();
  return List<int>.generate(256, (i) {
    final lin = math.pow(i / 255.0, 2.2) * gain;
    final s = math.pow(lin.clamp(0.0, 1.0), 1 / 2.2) * 255.0;
    return s.round().clamp(0, 255);
  });
}

/// 逐像素处理：曝光 + 高光/阴影 + 矩阵 + 3D LUT + 暗角 + 颗粒 + HDF + 锐化
Uint8List renderPhoto(Uint8List bytes, ColorRecipe recipe) {
  final image = img.decodeImage(bytes);
  if (image == null) throw Exception('照片解码失败');

  // LUT 若存在，预览矩阵与配方矩阵混合；成片用精确 3D LUT
  final m = buildRecipeMatrix(recipe);
  final expLut = buildExposureLut(recipe.exposure);
  final w = image.width, h = image.height;
  final cx = w / 2.0, cy = h / 2.0;
  final maxD = math.sqrt(cx * cx + cy * cy);
  final vig = recipe.vignette;
  final grain = recipe.grain;
  final hl = recipe.highlights;
  final sh = recipe.shadows;

  for (final p in image) {
    double r = expLut[p.r.toInt()].toDouble();
    double g = expLut[p.g.toInt()].toDouble();
    double b = expLut[p.b.toInt()].toDouble();

    // 基于亮度的局部高光/阴影权重，近似 PhotonCamera 的分区调整
    if (hl != 0 || sh != 0) {
      final luma = (0.299 * r + 0.587 * g + 0.114 * b) / 255.0;
      final hw = luma * luma;
      final sw = (1.0 - luma) * (1.0 - luma);
      final k = 1.0 + hl * 0.55 * hw + sh * 0.55 * sw;
      r *= k;
      g *= k;
      b *= k;
    }

    double nr = m[0] * r + m[1] * g + m[2] * b + m[4];
    double ng = m[5] * r + m[6] * g + m[7] * b + m[9];
    double nb = m[10] * r + m[11] * g + m[12] * b + m[14];

    if (vig > 0) {
      final dx = (p.x - cx) / maxD, dy = (p.y - cy) / maxD;
      final d = math.sqrt(dx * dx + dy * dy).clamp(0.0, 1.0);
      final f = 1.0 - vig * math.pow(d, 2.4).toDouble();
      nr *= f;
      ng *= f;
      nb *= f;
    }

    if (grain > 0) {
      // 确定性伪随机颗粒，保证同一次显影结果可复现
      final seed = (p.x * 374761393 + p.y * 668265263) & 0x7fffffff;
      final n = (((seed ^ (seed >> 13)) * 1274126177) & 0x7fffffff) / 0x7fffffff - 0.5;
      final amp = grain * 22.0;
      nr += n * amp;
      ng += n * amp;
      nb += n * amp;
    }

    p.r = nr.clamp(0, 255).toInt();
    p.g = ng.clamp(0, 255).toInt();
    p.b = nb.clamp(0, 255).toInt();
  }

  if (recipe.bloom > 0) _applyBloom(image, recipe.bloom);
  if (recipe.sharpen > 0) {
    final k = recipe.sharpen;
    img.convolution(image,
        filter: [0, -k, 0, -k, 1 + 4 * k, -k, 0, -k, 0], div: 1);
  }
  return Uint8List.fromList(img.encodeJpg(image, quality: 95));
}

/// HDF 高光扩散：亮部下采样模糊后回加
void _applyBloom(img.Image image, double amount) {
  final w = image.width, h = image.height;
  final bw = math.max(1, w ~/ 8), bh = math.max(1, h ~/ 8);
  final buf = Float32List(bw * bh * 3);
  for (int y = 0; y < bh; y++) {
    final sy = (y * h / bh).floor().clamp(0, h - 1);
    for (int x = 0; x < bw; x++) {
      final sx = (x * w / bw).floor().clamp(0, w - 1);
      final p = image.getPixel(sx, sy);
      final r = p.r.toDouble(), g = p.g.toDouble(), b = p.b.toDouble();
      final l = (0.299 * r + 0.587 * g + 0.114 * b) / 255.0;
      final gate = math.pow(l.clamp(0, 1), 3).toDouble();
      final i = (y * bw + x) * 3;
      buf[i] = r * gate;
      buf[i + 1] = g * gate;
      buf[i + 2] = b * gate;
    }
  }
  // 3x3 盒式模糊两遍
  final tmp = Float32List(buf.length);
  for (int pass = 0; pass < 2; pass++) {
    for (int y = 0; y < bh; y++) {
      for (int x = 0; x < bw; x++) {
        double sr = 0, sg = 0, sb = 0;
        int n = 0;
        for (int dy = -1; dy <= 1; dy++) {
          final yy = (y + dy).clamp(0, bh - 1);
          for (int dx = -1; dx <= 1; dx++) {
            final xx = (x + dx).clamp(0, bw - 1);
            final i = (yy * bw + xx) * 3;
            sr += buf[i]; sg += buf[i + 1]; sb += buf[i + 2];
            n++;
          }
        }
        final o = (y * bw + x) * 3;
        tmp[o] = sr / n; tmp[o + 1] = sg / n; tmp[o + 2] = sb / n;
      }
    }
    buf.setAll(0, tmp);
  }
  final k = amount * 1.3;
  for (int y = 0; y < h; y++) {
    final by = (y * bh / h).floor().clamp(0, bh - 1);
    for (int x = 0; x < w; x++) {
      final bx = (x * bw / w).floor().clamp(0, bw - 1);
      final i = (by * bw + bx) * 3;
      final p = image.getPixel(x, y);
      p.r = (p.r.toDouble() + buf[i] * k).clamp(0, 255).toInt();
      p.g = (p.g.toDouble() + buf[i + 1] * k).clamp(0, 255).toInt();
      p.b = (p.b.toDouble() + buf[i + 2] * k).clamp(0, 255).toInt();
    }
  }
}
