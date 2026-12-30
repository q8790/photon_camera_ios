import 'dart:math' as math;
import 'dart:typed_data';

import 'package:image/image.dart' as img;

/// 3D LUT（.cube 同款数据结构，R 变化最快，其次 G、B）
class Lut3D {
  final String name;
  final int size;
  final Float32List table; // length = size^3 * 3, 值域 0..1

  const Lut3D({required this.name, required this.size, required this.table});

  /// 三线性插值，输入输出均为 0..1
  List<double> sample(double r, double g, double b) {
    final max = size - 1.0;
    final rr = (r.clamp(0.0, 1.0) * max);
    final gg = (g.clamp(0.0, 1.0) * max);
    final bb = (b.clamp(0.0, 1.0) * max);
    final r0 = rr.floor(), g0 = gg.floor(), b0 = bb.floor();
    final r1 = math.min(r0 + 1, size - 1);
    final g1 = math.min(g0 + 1, size - 1);
    final b1 = math.min(b0 + 1, size - 1);
    final fr = rr - r0, fg = gg - g0, fb = bb - b0;

    double outR = 0, outG = 0, outB = 0;
    for (int bi = 0; bi < 2; bi++) {
      final wb = bi == 0 ? 1 - fb : fb;
      final bz = bi == 0 ? b0 : b1;
      for (int gi = 0; gi < 2; gi++) {
        final wg = gi == 0 ? 1 - fg : fg;
        final gy = gi == 0 ? g0 : g1;
        for (int ri = 0; ri < 2; ri++) {
          final wr = ri == 0 ? 1 - fr : fr;
          final rx = ri == 0 ? r0 : r1;
          final w = wb * wg * wr;
          final i = ((bz * size + gy) * size + rx) * 3;
          outR += table[i] * w;
          outG += table[i + 1] * w;
          outB += table[i + 2] * w;
        }
      }
    }
    return [outR, outG, outB];
  }

  /// 用最小二乘法把 3D LUT 拟合成 4x5 颜色矩阵，用于实时预览近似
  /// 成片使用精确三线性插值，预览用此矩阵保证流畅不卡顿
  List<double> fitPreviewMatrix() {
    const n = 5;
    final rows = <List<double>>[];
    final outs = <List<double>>[];
    for (int b = 0; b < n; b++) {
      for (int g = 0; g < n; g++) {
        for (int r = 0; r < n; r++) {
          final rr = r / (n - 1), gg = g / (n - 1), bb = b / (n - 1);
          rows.add([rr, gg, bb, 1]);
          outs.add(sample(rr, gg, bb));
        }
      }
    }
    final ata = List.generate(4, (_) => List<double>.filled(4, 0));
    final atb = List.generate(4, (_) => List<double>.filled(3, 0));
    for (int k = 0; k < rows.length; k++) {
      final row = rows[k];
      for (int i = 0; i < 4; i++) {
        for (int j = 0; j < 4; j++) ata[i][j] += row[i] * row[j];
        for (int c = 0; c < 3; c++) atb[i][c] += row[i] * outs[k][c];
      }
    }
    final sol = _solve4(ata, atb);
    return <double>[
      sol[0][0], sol[1][0], sol[2][0], 0, sol[3][0] * 255,
      sol[0][1], sol[1][1], sol[2][1], 0, sol[3][1] * 255,
      sol[0][2], sol[1][2], sol[2][2], 0, sol[3][2] * 255,
      0, 0, 0, 1, 0,
    ];
  }
}

List<List<double>> _solve4(List<List<double>> a, List<List<double>> b) {
  final m = List.generate(4, (i) => [
        ...a[i],
        b[i][0], b[i][1], b[i][2],
      ]);
  for (int col = 0; col < 4; col++) {
    int piv = col;
    for (int row = col + 1; row < 4; row++) {
      if (m[row][col].abs() > m[piv][col].abs()) piv = row;
    }
    final tmp = m[col]; m[col] = m[piv]; m[piv] = tmp;
    final p = m[col][col];
    if (p.abs() < 1e-9) continue;
    for (int j = col; j < 7; j++) m[col][j] /= p;
    for (int row = 0; row < 4; row++) {
      if (row == col) continue;
      final f = m[row][col];
      for (int j = col; j < 7; j++) m[row][j] -= f * m[col][j];
    }
  }
  return [
    [m[0][4], m[0][5], m[0][6]],
    [m[1][4], m[1][5], m[1][6]],
    [m[2][4], m[2][5], m[2][6]],
    [m[3][4], m[3][5], m[3][6]],
  ];
}

/// 解析标准 .cube 3D LUT 文本
Lut3D parseCube(String text) {
  int size = 0;
  double dMin = 0, dMax = 1;
  String title = '自定义 LUT';
  final values = <double>[];
  for (final raw in text.split('\n')) {
    final line = raw.trim();
    if (line.isEmpty || line.startsWith('#')) continue;
    final parts = line.split(RegExp(r'\s+'));
    if (parts[0].toUpperCase() == 'TITLE') {
      title = parts.sublist(1).join(' ');
      continue;
    }
    if (parts[0].toUpperCase() == 'LUT_3D_SIZE' && parts.length > 1) {
      size = int.tryParse(parts[1]) ?? 0;
      continue;
    }
    if (parts[0].toUpperCase() == 'DOMAIN_MIN' && parts.length > 3) {
      dMin = double.tryParse(parts[1]) ?? 0;
      continue;
    }
    if (parts[0].toUpperCase() == 'DOMAIN_MAX' && parts.length > 3) {
      dMax = double.tryParse(parts[1]) ?? 1;
      continue;
    }
    if (parts.length >= 3) {
      final r = double.tryParse(parts[0]);
      final g = double.tryParse(parts[1]);
      final b = double.tryParse(parts[2]);
      if (r != null && g != null && b != null) {
        values.addAll([r, g, b]);
      }
    }
  }
  if (size < 2 || values.length < size * size * size * 3) {
    throw const FormatException('无效的 .cube 文件：缺少 LUT_3D_SIZE 或数据点不足');
  }
  final span = (dMax - dMin).abs() < 1e-6 ? 1.0 : (dMax - dMin);
  final table = Float32List(size * size * size * 3);
  for (int i = 0; i < table.length; i++) {
    table[i] = ((values[i] - dMin) / span).clamp(0.0, 1.0);
  }
  return Lut3D(name: title, size: size, table: table);
}

/// 程序化生成内置 3D LUT（对应 PhotonCamera 的经典 LUT 色彩签名）
Lut3D buildBuiltinLut(String kind) {
  const size = 17;
  final table = Float32List(size * size * size * 3);
  for (int b = 0; b < size; b++) {
    for (int g = 0; g < size; g++) {
      for (int r = 0; r < size; r++) {
        double rr = r / (size - 1), gg = g / (size - 1), bb = b / (size - 1);
        final l = 0.299 * rr + 0.587 * gg + 0.114 * bb;
        final sh = (1 - l) * (1 - l);
        final hi = l * l;
        switch (kind) {
          case 'cinematic': // 青橙电影：阴影青、高光橙
            rr = rr * (1 - 0.14 * sh + 0.16 * hi) + 0.03 * hi;
            gg = gg * (1 + 0.05 * sh + 0.02 * hi);
            bb = bb * (1 + 0.20 * sh - 0.18 * hi) - 0.02 * hi;
            break;
          case 'leica': // 徕卡生动：暖中调 + 深对比
            rr = math.pow(rr, 0.94) * 1.04 + 0.02 * hi;
            gg = math.pow(gg, 0.98) * 1.01;
            bb = math.pow(bb, 1.10) * 0.95 - 0.01 * sh;
            break;
          case 'fuji': // 富士胶片：柔绿 + 暖高光 + 提阴影
            rr = rr * 0.98 + 0.035 * hi + 0.02 * sh;
            gg = gg * 1.03 + 0.015 * sh;
            bb = bb * 0.96 + 0.015 * sh;
            break;
          default:
            break;
        }
        final i = ((b * size + g) * size + r) * 3;
        table[i] = rr.clamp(0, 1);
        table[i + 1] = gg.clamp(0, 1);
        table[i + 2] = bb.clamp(0, 1);
      }
    }
  }
  final names = {
    'cinematic': 'LUT · 电影青橙',
    'leica': 'LUT · 徕卡生动',
    'fuji': 'LUT · 富士胶片',
  };
  return Lut3D(name: names[kind] ?? 'LUT', size: size, table: table);
}

/// 对成片应用精确 3D LUT（三线性插值）
Uint8List applyLut(Uint8List bytes, Lut3D lut, double strength) {
  final image = img.decodeImage(bytes);
  if (image == null) throw Exception('照片解码失败');
  final s = strength.clamp(0.0, 1.0);
  for (final p in image) {
    final out = lut.sample(p.r / 255.0, p.g / 255.0, p.b / 255.0);
    p.r = ((p.r / 255.0) * (1 - s) + out[0] * s).clamp(0, 1) * 255;
    p.g = ((p.g / 255.0) * (1 - s) + out[1] * s).clamp(0, 1) * 255;
    p.b = ((p.b / 255.0) * (1 - s) + out[2] * s).clamp(0, 1) * 255;
  }
  return Uint8List.fromList(img.encodeJpg(image, quality: 95));
}
