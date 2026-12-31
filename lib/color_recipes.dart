/// PhotonCamera 风格色彩配方（Color Recipes）
/// 纯数据模型：参数直接传递给 iOS 原生 Metal shader，实时预览与成片共用同一套 GPU 管线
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

  Map<String, double> toNativeParams() => {
        'exposure': exposure,
        'contrast': contrast,
        'highlights': highlights,
        'shadows': shadows,
        'saturation': saturation,
        'temperature': temperature,
        'tint': tint,
        'vignette': vignette,
        'grain': grain,
        'fade': fade,
        'bleachBypass': bleachBypass,
        'bloom': bloom,
        'sharpen': sharpen,
      };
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

/// 3D LUT 选项（原生 Metal 纹理生成，导入 .cube 后追加自定义项）
const List<String> kBuiltinLuts = ['关闭', '电影青橙', '徕卡生动', '富士胶片'];
