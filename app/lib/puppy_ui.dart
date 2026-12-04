import 'package:material_ui/material_ui.dart';

/// ClipPup 小狗管家设计语言（UI 改版，方向 1）。
///
/// 品牌色取自小狗插画本身：奶油色皮毛、青绿底色、粉色腮红。
/// 同步引擎、API、加密一律不动——这里只有表现层、排版和文案。

// ---------------------------------------------------------------------------
// 品牌色
// ---------------------------------------------------------------------------

class PuppyColors {
  static const Color cream = Color(0xFFFFF9F0); // 页面底色：奶油色
  static const Color surface = Color(0xFFFFFDF8); // 卡片底色
  static const Color teal = Color(0xFF2E8B7A); // 主色：深青绿
  static const Color tealLight = Color(0xFF7CC4B4); // 插画底色
  static const Color tealSoft = Color(0xFFE3F2EE); // 浅青绿底
  static const Color pink = Color(0xFFEF9AA8); // 腮红粉
  static const Color pinkSoft = Color(0xFFFDECEF); // 浅粉底
  static const Color honey = Color(0xFFE9B44C); // 蜂蜜黄（爪印用）
  static const Color ink = Color(0xFF43302B); // 正文：暖棕灰，不用纯黑
  static const Color muted = Color(0xFF8A7A72); // 二级文字
  static const Color danger = Color(0xFFC0392B);
}

/// 全局主题：大圆角、充足留白、胶囊形按钮、暖色文字。
ThemeData puppyTheme() {
  final base = ThemeData(
    useMaterial3: true,
    brightness: Brightness.light,
    colorScheme: ColorScheme.fromSeed(
      seedColor: PuppyColors.teal,
      brightness: Brightness.light,
      surface: PuppyColors.surface,
    ),
    scaffoldBackgroundColor: PuppyColors.cream,
  );
  return base.copyWith(
    textTheme: base.textTheme.apply(
      bodyColor: PuppyColors.ink,
      displayColor: PuppyColors.ink,
    ),
    appBarTheme: const AppBarTheme(
      backgroundColor: PuppyColors.cream,
      foregroundColor: PuppyColors.ink,
      elevation: 0,
      scrolledUnderElevation: 0,
      centerTitle: false,
    ),
    cardTheme: const CardThemeData(
      color: PuppyColors.surface,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.all(Radius.circular(24)),
        side: BorderSide(color: Color(0xFFF0E6D8)),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: PuppyColors.teal,
        foregroundColor: Colors.white,
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
        shape: const StadiumBorder(),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: PuppyColors.teal,
        side: const BorderSide(color: PuppyColors.teal),
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
        shape: const StadiumBorder(),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(foregroundColor: PuppyColors.teal),
    ),
    inputDecorationTheme: const InputDecorationTheme(
      border: OutlineInputBorder(
        borderRadius: BorderRadius.all(Radius.circular(16)),
      ),
      filled: true,
      fillColor: Colors.white,
    ),
    dialogTheme: const DialogThemeData(
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.all(Radius.circular(24)),
      ),
    ),
    snackBarTheme: const SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.all(Radius.circular(16)),
      ),
    ),
  );
}

// ---------------------------------------------------------------------------
// 时间：统一的友好格式（改版前首页直接显示带微秒的 DateTime 和 ISO 原串）
// ---------------------------------------------------------------------------

String _two(int n) => n.toString().padLeft(2, '0');

bool _sameDay(DateTime a, DateTime b) =>
    a.year == b.year && a.month == b.month && a.day == b.day;

/// 服务器时间戳（ISO 字符串）→ “今天 20:01” / “昨天 20:01” /
/// “12-04 20:01” / “2025-12-04 20:01”。解析失败时原样返回。
String formatClipTs(String ts) {
  if (ts.isEmpty) return '';
  final parsed = DateTime.tryParse(ts);
  if (parsed == null) return ts;
  final local = parsed.toLocal();
  final now = DateTime.now();
  final hm = '${_two(local.hour)}:${_two(local.minute)}';
  if (_sameDay(local, now)) return '今天 $hm';
  if (_sameDay(local, now.subtract(const Duration(days: 1)))) {
    return '昨天 $hm';
  }
  if (local.year == now.year) {
    return '${_two(local.month)}-${_two(local.day)} $hm';
  }
  return '${local.year}-${_two(local.month)}-${_two(local.day)} $hm';
}

/// 上次同步 → “刚才同步” / “3 分钟前同步” / “今天 20:01 同步”。
String formatLastSync(DateTime? at) {
  if (at == null) return '';
  final local = at.toLocal();
  final now = DateTime.now();
  final diff = now.difference(local);
  if (diff.inSeconds < 60) return '刚才同步';
  if (diff.inMinutes < 60) return '${diff.inMinutes} 分钟前同步';
  return '${formatClipTs(local.toIso8601String())}同步';
}

/// 历史按天分组的标题：今天 / 昨天 / 12月4日 / 2025年12月4日。
String dayGroupTitle(DateTime day) {
  final now = DateTime.now();
  if (_sameDay(day, now)) return '今天';
  if (_sameDay(day, now.subtract(const Duration(days: 1)))) return '昨天';
  if (day.year == now.year) return '${day.month}月${day.day}日';
  return '${day.year}年${day.month}月${day.day}日';
}

// ---------------------------------------------------------------------------
// 设备名：友好名字，旧的平台代号在显示时翻译
// ---------------------------------------------------------------------------

/// 平台代号 → 人能看懂的名字。用户自己起过名字的不受影响。
String friendlyDeviceName(String raw) {
  switch (raw.trim().toLowerCase()) {
    case 'mac':
      return 'Mac';
    case 'windows':
      return 'Windows 电脑';
    case 'android':
      return '安卓手机';
    case 'iphone':
      return 'iPhone';
    case '':
      return '这台设备';
    default:
      return raw;
  }
}

/// 历史里的来源：是本机就说“本机”，否则用友好名字。
String displayDeviceName(String raw, String localName) {
  if (raw.isNotEmpty && raw == localName) return '本机';
  return friendlyDeviceName(raw);
}

// ---------------------------------------------------------------------------
// 小狗状态插画
// ---------------------------------------------------------------------------

/// 小狗的心情。睡觉和困惑没有专属姿态（见 PuppyImage 的说明），
/// 用同一张脸 + 状态徽标表达，不阻塞改版。
enum PuppyMood {
  /// 都同步好了：抱着写字夹的小狗。
  happy,

  /// 同步中：坐纸飞机跑腿的小狗。
  running,

  /// 待机 / 打盹：大头照 + 月亮徽标。
  dozing,

  /// 出问题了：大头照 + 感叹号徽标。
  worried,

  /// 空状态 / 未安家：像素小狗。
  pixel,
}

String _puppyAsset(PuppyMood mood) {
  switch (mood) {
    case PuppyMood.happy:
      return 'assets/pup/puppy-happy.webp';
    case PuppyMood.running:
      return 'assets/pup/puppy-running.webp';
    case PuppyMood.dozing:
    case PuppyMood.worried:
      return 'assets/pup/puppy-face.webp';
    case PuppyMood.pixel:
      return 'assets/pup/puppy-pixel.webp';
  }
}

/// 小狗插画。dozing / worried 没有专属姿态图，用同一张大头照 +
/// 右下角的状态徽标（月亮 / 感叹号）表达；缺的姿态见 README 记录，
/// 不阻塞本次改版。
class PuppyImage extends StatelessWidget {
  const PuppyImage({
    super.key,
    required this.mood,
    this.size = 120,
    this.borderRadius = 24,
  });

  final PuppyMood mood;
  final double size;
  final double borderRadius;

  @override
  Widget build(BuildContext context) {
    final image = ClipRRect(
      borderRadius: BorderRadius.circular(borderRadius),
      child: Image.asset(
        _puppyAsset(mood),
        width: size,
        height: size,
        fit: BoxFit.cover,
      ),
    );
    if (mood == PuppyMood.dozing || mood == PuppyMood.worried) {
      return Stack(
        children: [
          image,
          Positioned(
            right: 6,
            bottom: 6,
            child: Container(
              padding: const EdgeInsets.all(6),
              decoration: BoxDecoration(
                color: mood == PuppyMood.worried
                    ? PuppyColors.honey
                    : PuppyColors.teal,
                shape: BoxShape.circle,
                border: Border.all(color: Colors.white, width: 2),
              ),
              child: Icon(
                mood == PuppyMood.worried
                    ? Icons.priority_high
                    : Icons.bedtime,
                size: 18,
                color: Colors.white,
              ),
            ),
          ),
        ],
      );
    }
    return image;
  }
}

// ---------------------------------------------------------------------------
// 暗号图案：密钥的可视化哈希（代替十六进制指纹）
// ---------------------------------------------------------------------------

/// 从 kid 派生 4 个爪印的颜色。同一把密钥在所有设备上显示同一组
/// 图案，换了密钥图案就变——用户靠它核对，不靠十六进制。
List<int> pawPrintsForKid(String kid) {
  if (kid.isEmpty) return [0, 1, 2, 3];
  final picks = <int>[];
  for (var i = 0; i < 4; i++) {
    final hex = i * 2 + 1 < kid.length ? kid.substring(i * 2, i * 2 + 2) : '0';
    final value = int.tryParse(hex, radix: 16) ?? 0;
    picks.add(value % 4);
  }
  return picks;
}

const List<Color> _pawColors = [
  PuppyColors.teal,
  PuppyColors.pink,
  PuppyColors.honey,
  Color(0xFF6FA8DC),
];

/// 一行 4 个爪印 + 说明。kid 为空时显示默认图案。
class PawHashRow extends StatelessWidget {
  const PawHashRow({super.key, required this.kid, this.size = 28});

  final String kid;
  final double size;

  @override
  Widget build(BuildContext context) {
    final picks = pawPrintsForKid(kid);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final pick in picks)
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: Icon(Icons.pets, size: size, color: _pawColors[pick]),
          ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// 单次确认弹窗：破坏性操作一次说清后果就够了，不再双重确认
// ---------------------------------------------------------------------------

/// 一次确认。调用方在 content 里把后果写清楚；确认按钮用
/// [confirmLabel] 的文字，危险操作传 isDestructive。
Future<bool> confirmOnce(
  BuildContext context, {
  required String title,
  required String content,
  String confirmLabel = '确定',
  bool isDestructive = false,
}) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(title),
      content: Text(content),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('取消'),
        ),
        FilledButton(
          style: isDestructive
              ? FilledButton.styleFrom(backgroundColor: PuppyColors.danger)
              : null,
          onPressed: () => Navigator.of(context).pop(true),
          child: Text(confirmLabel),
        ),
      ],
    ),
  );
  return ok == true;
}
