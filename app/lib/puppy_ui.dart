import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

/// ClipPup 小狗邮差设计语言（2026-12-07 改版，方向 A）。
///
/// 世界观：剪贴内容是信件和包裹，设备是地址和邮箱，小汪是跑腿的
/// 邮差——同步就是它叼着信在设备之间来回跑。插画是专为界面画的
/// 一套姿态（assets/pup/pose-*.webp，透明底、不带阴影，地面阴影
/// 由代码画、随离地高度缩放）和场景图，不再复用旧 icon 素材；
/// 睡觉、犯愁都有专属姿态，不用徽标凑数。一个界面最多一只完整
/// 的小狗（主角），其余地方用爪印/信封/邮票/邮箱等邮差小元素。
/// 同步引擎、API、加密一律不动——这里只有表现层、排版和文案。

// ---------------------------------------------------------------------------
// 品牌色：取自插画本身——奶油皮毛、青绿邮差包、腮红粉、邮票红
// ---------------------------------------------------------------------------

class PuppyColors {
  static const Color cream = Color(0xFFFFF9F0); // 页面底色：奶油色
  static const Color surface = Color(0xFFFFFDF8); // 卡片底色
  static const Color teal = Color(0xFF2E8B7A); // 主色：深青绿
  static const Color tealLight = Color(0xFF7CC4B4); // 插画底色
  static const Color tealSoft = Color(0xFFE3F2EE); // 浅青绿底
  static const Color pink = Color(0xFFEF9AA8); // 腮红粉
  static const Color pinkSoft = Color(0xFFFDECEF); // 浅粉底
  static const Color honey = Color(0xFFE9B44C); // 蜂蜜黄（爪印、狗牌）
  static const Color stampRed = Color(0xFFD96C5F); // 航空信条纹红
  static const Color paper = Color(0xFFFFFBF2); // 信纸
  static const Color paperEdge = Color(0xFFF0E2CC); // 信封描边
  static const Color ink = Color(0xFF43302B); // 正文：暖棕灰，不用纯黑
  static const Color muted = Color(0xFF8A7A72); // 二级文字
  static const Color danger = Color(0xFFC0392B);
}

/// 全局主题：大圆角、充足留白、胶囊形按钮、暖色文字。
/// 目前只有浅色主题（与改版前一致），插画本身也是奶油底。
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
// 时间：统一的友好格式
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
// 小狗姿态：专为界面画的一套透明底插画，每个状态都有专属姿态
// ---------------------------------------------------------------------------

/// 小汪的心情 / 工作状态。
enum PuppyMood {
  /// 都同步好了：坐着摇尾巴。
  happy,

  /// 同步中：叼着信跑腿。
  running,

  /// 待机 / 打盹：蜷成一团睡觉。
  dozing,

  /// 出问题了：歪头犯愁。
  worried,

  /// 还没安家 / 待命：坐在邮差包旁边等活儿。
  idle,
}

String puppyPoseAsset(PuppyMood mood) {
  switch (mood) {
    case PuppyMood.happy:
      return 'assets/pup/pose-happy.webp';
    case PuppyMood.running:
      return 'assets/pup/pose-running.webp';
    case PuppyMood.dozing:
      return 'assets/pup/pose-sleeping.webp';
    case PuppyMood.worried:
      return 'assets/pup/pose-puzzled.webp';
    case PuppyMood.idle:
      return 'assets/pup/pose-idle.webp';
  }
}

/// 地面阴影：贴在地面线上的一团柔和椭圆，和小狗本体分离。
///
/// 姿态图里不带阴影（烘焙进去的阴影会跟着小狗一起跳，看着假）；
/// 阴影由代码画：小狗离地越高（[lift] 越大，单位像素），阴影越小
/// 越淡；落回地面时最大最实。横向位置跟着小狗的投影走（[dx]），
/// 纵向永远钉在地面，不随小狗上下动。
class PuppyGroundShadow extends StatelessWidget {
  const PuppyGroundShadow({
    super.key,
    required this.stageWidth,
    required this.height,
    this.lift = 0,
    this.dx = 0,
    this.baseDx = 0,
    this.widthFactor = 0.52,
    this.squash = 1,
  });

  /// 舞台宽度 / 小狗显示高度，用来定阴影的基础尺寸。
  final double stageWidth;
  final double height;

  /// 小狗离地高度（像素，>=0）。跳得越高阴影越小越淡。
  final double lift;

  /// 小狗的横向位移，阴影跟随其地面投影。
  final double dx;

  /// 姿态本身的重心偏移（例如待命姿态旁边有邮差包）。
  final double baseDx;

  /// 阴影基础宽度占舞台宽度的比例（坐姿窄、跑姿/睡姿宽）。
  final double widthFactor;

  /// 小狗的纵向缩放：蹲下挤压（<1）时阴影略变大，拉伸时略变小。
  final double squash;

  @override
  Widget build(BuildContext context) {
    // 归一化离地高度：跳到约 0.16 倍身高时阴影收到最小。
    final liftNorm = (lift / (height * 0.16)).clamp(0.0, 1.0);
    final scale = (1 - 0.38 * liftNorm) * (1 + (1 - squash) * 0.5);
    final alpha = 0.28 - 0.13 * liftNorm;
    final width = stageWidth * widthFactor * scale;
    final shadowHeight = height * 0.125 * scale;
    return Transform.translate(
      offset: Offset(dx + baseDx, 0),
      child: CustomPaint(
        key: const ValueKey('puppy-ground-shadow'),
        size: Size(width, shadowHeight),
        painter: _PuppyGroundShadowPainter(alpha: alpha),
      ),
    );
  }
}

/// 真正的椭圆径向渐变。不能直接把 RadialGradient 放进宽扁的
/// BoxDecoration：它的半径按短边计算，最后只剩中心一小圈，
/// 看起来像个小灰点。这里把画布缩放到单位圆再画，渐变会
/// 沿椭圆的长短轴分别衰减。
class _PuppyGroundShadowPainter extends CustomPainter {
  const _PuppyGroundShadowPainter({required this.alpha});

  final double alpha;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..shader = RadialGradient(
        colors: [
          PuppyColors.ink.withValues(alpha: alpha),
          PuppyColors.ink.withValues(alpha: alpha * 0.72),
          PuppyColors.ink.withValues(alpha: 0),
        ],
        stops: const [0, 0.6, 1],
      ).createShader(const Rect.fromLTRB(-1, -1, 1, 1));
    canvas
      ..save()
      ..translate(size.width / 2, size.height / 2)
      ..scale(size.width / 2, size.height / 2)
      ..drawCircle(Offset.zero, 1, paint)
      ..restore();
  }

  @override
  bool shouldRepaint(_PuppyGroundShadowPainter oldDelegate) =>
      alpha != oldDelegate.alpha;
}

/// 各姿态阴影的基础宽度（占舞台比例）：坐姿窄，跑/睡姿宽。
double _shadowWidthFactor(PuppyMood mood) {
  switch (mood) {
    case PuppyMood.running:
      return 0.76;
    case PuppyMood.dozing:
      return 0.72;
    case PuppyMood.idle:
      return 0.62;
    case PuppyMood.happy:
      return 0.52;
    case PuppyMood.worried:
      return 0.47;
  }
}

/// 各姿态阴影中心相对舞台中心的偏移（占舞台比例）。
double _shadowCenterOffsetFactor(PuppyMood mood) {
  switch (mood) {
    case PuppyMood.idle:
      // 邮差包在右侧，整体重心略向小狗本体回收。
      return -0.015;
    case PuppyMood.happy:
    case PuppyMood.running:
    case PuppyMood.dozing:
    case PuppyMood.worried:
      return 0;
  }
}

/// 火漆印章徽标：青绿圆章 + 白爪印。代替装饰性小狗图做品牌标记
/// （一个界面只留一只完整的小狗，其余地方用邮差小元素）。
class WaxSealBadge extends StatelessWidget {
  const WaxSealBadge({super.key, this.size = 36});

  final double size;

  @override
  Widget build(BuildContext context) {
    return Transform.rotate(
      angle: -0.08,
      child: Container(
        width: size,
        height: size,
        decoration: const BoxDecoration(
          color: PuppyColors.teal,
          shape: BoxShape.circle,
          boxShadow: [
            BoxShadow(
              color: Color(0x1F2E8B7A),
              blurRadius: 4,
              offset: Offset(0, 2),
            ),
          ],
        ),
        child: Icon(Icons.pets, size: size * 0.58, color: Colors.white),
      ),
    );
  }
}

/// 静态小狗插画（透明底，无烘焙阴影）。[height] 是显示高度，宽度
/// 按姿态比例；给了 [width] 时在框内 contain 并靠下对齐（睡觉
/// 姿态很宽，靠这个收进舞台里不溢出）。[shadow] 为 true 时在脚下
/// 垫一团代码画的地面阴影。
class PuppyImage extends StatelessWidget {
  const PuppyImage({
    super.key,
    required this.mood,
    this.height = 120,
    this.width,
    this.shadow = false,
  });

  final PuppyMood mood;
  final double height;
  final double? width;
  final bool shadow;

  @override
  Widget build(BuildContext context) {
    final image = Image.asset(
      puppyPoseAsset(mood),
      height: height,
      width: width,
      fit: BoxFit.contain,
      alignment: Alignment.bottomCenter,
      errorBuilder: (_, _, _) =>
          SizedBox(height: height, width: width ?? height),
    );
    if (!shadow) return image;
    final stageW = width ?? height * 1.45;
    return SizedBox(
      width: stageW,
      height: height,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Positioned(
            left: 0,
            right: 0,
            bottom: -height * 0.035,
            child: Center(
              child: PuppyGroundShadow(
                stageWidth: stageW,
                height: height,
                baseDx: stageW * _shadowCenterOffsetFactor(mood),
                widthFactor: _shadowWidthFactor(mood),
              ),
            ),
          ),
          Align(alignment: Alignment.bottomCenter, child: image),
        ],
      ),
    );
  }
}

/// 会动的小汪：纯代码动画（变换 + 透明度），不用视频/GIF。
///
/// - happy：轻轻上下浮动，每个周期末尾开心地蹦一下（挤压拉伸）。
/// - idle：更慢的浮动 + 微微左右晃，像在等活儿。
/// - running：快速小跑（上下颠 + 前倾晃动 + 左右穿梭），
///   身后留下一串渐隐的爪印。
/// - dozing：呼吸般的缓慢缩放，头顶飘出 Zzz。
/// - worried：间歇性摇头（两阵），其余时间蔫蔫地垂着。
///
/// [celebrate] 每自增一次，小汪就开心蹦一次（新信送到、复制成功时用）。
/// 系统开启“减少动态效果”时静止显示。
class AnimatedPuppy extends StatefulWidget {
  const AnimatedPuppy({
    super.key,
    required this.mood,
    this.height = 132,
    this.celebrate = 0,
  });

  final PuppyMood mood;
  final double height;
  final int celebrate;

  @override
  State<AnimatedPuppy> createState() => _AnimatedPuppyState();
}

class _AnimatedPuppyState extends State<AnimatedPuppy>
    with TickerProviderStateMixin {
  /// 环境动画的统一时钟：6 秒一圈，各状态从 t 派生自己的动作。
  late final AnimationController _ambient = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 6),
  )..repeat();

  /// 庆祝蹦跳：celebrate 变化时播放一次。
  late final AnimationController _hop = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 720),
  );

  @override
  void didUpdateWidget(AnimatedPuppy old) {
    super.didUpdateWidget(old);
    if (widget.celebrate != old.celebrate) {
      _hop.forward(from: 0);
    }
  }

  @override
  void dispose() {
    _ambient.dispose();
    _hop.dispose();
    super.dispose();
  }

  /// 0..1 的小蹦：先蹲（挤压）再跳起（拉伸）再落回。
  /// 返回 (dy, scaleX, scaleY)。
  (double, double, double) _bounce(double p, double amp) {
    if (p <= 0 || p >= 1) return (0, 1, 1);
    final dy = -amp * math.sin(p * math.pi);
    final squash = math.sin(p * math.pi * 2) * 0.06;
    return (dy, 1 - squash, 1 + squash);
  }

  @override
  Widget build(BuildContext context) {
    final h = widget.height;
    // 固定舞台宽度（最宽的睡觉姿态也放得下），状态切换不跳版。
    final stageW = h * 1.45;
    if (MediaQuery.disableAnimationsOf(context)) {
      return SizedBox(
        width: stageW,
        height: h,
        child: PuppyImage(
          mood: widget.mood,
          height: h,
          width: stageW,
          shadow: true,
        ),
      );
    }
    return SizedBox(
      width: stageW,
      height: h,
      child: AnimatedBuilder(
        animation: Listenable.merge([_ambient, _hop]),
        builder: (context, _) {
          final t = _ambient.value; // 0..1，6 秒一圈
          final mood = widget.mood;
          var dx = 0.0, dy = 0.0, rot = 0.0, sx = 1.0, sy = 1.0;

          switch (mood) {
            case PuppyMood.happy:
              dy = -h * 0.02 * (0.5 + 0.5 * math.sin(t * math.pi * 4));
              // 每圈最后 1/6 蹦一下。
              if (t > 5 / 6) {
                final (bdy, bsx, bsy) = _bounce((t - 5 / 6) * 6, h * 0.09);
                dy += bdy;
                sx *= bsx;
                sy *= bsy;
              }
            case PuppyMood.idle:
              dy = -h * 0.015 * (0.5 + 0.5 * math.sin(t * math.pi * 2));
              rot = 0.02 * math.sin(t * math.pi * 2);
            case PuppyMood.running:
              // 小跑：每圈颠 12 下，左右穿梭，前倾晃动。
              dy = -h * 0.045 * (0.5 + 0.5 * math.sin(t * math.pi * 24));
              dx = h * 0.11 * math.sin(t * math.pi * 2);
              rot = 0.045 * math.sin(t * math.pi * 24 + 0.6);
            case PuppyMood.dozing:
              // 呼吸：每圈两次缓慢起伏。
              final breath = 0.5 + 0.5 * math.sin(t * math.pi * 4);
              sx = 1 + 0.012 * breath;
              sy = 1 + 0.02 * breath;
            case PuppyMood.worried:
              // 两阵摇头，其余时间安静垂着。
              double shake(double start) {
                final p = (t - start) / 0.16;
                if (p < 0 || p > 1) return 0;
                return 0.07 * math.sin(p * math.pi * 6) * (1 - p);
              }

              rot = shake(0.05) + shake(0.55);
              dy = h * 0.01 * (0.5 + 0.5 * math.sin(t * math.pi * 2));
          }

          // 庆祝蹦跳叠加在环境动作之上。
          if (_hop.isAnimating || _hop.value > 0) {
            final (hdy, hsx, hsy) = _bounce(_hop.value, h * 0.14);
            dy += hdy;
            sx *= hsx;
            sy *= hsy;
            rot += 0.05 * math.sin(_hop.value * math.pi * 2);
          }

          return Stack(
            clipBehavior: Clip.none,
            children: [
              if (mood == PuppyMood.running) _pawTrail(t, h),
              // 地面阴影：钉在地面线上，只随离地高度缩放/变淡，
              // 不跟着小狗一起跳（dy 为负是离地）。
              Positioned(
                left: 0,
                right: 0,
                bottom: -h * 0.035,
                child: Center(
                  child: PuppyGroundShadow(
                    stageWidth: stageW,
                    height: h,
                    lift: dy < 0 ? -dy : 0,
                    dx: dx,
                    baseDx: stageW * _shadowCenterOffsetFactor(mood),
                    widthFactor: _shadowWidthFactor(mood),
                    squash: sy,
                  ),
                ),
              ),
              Align(
                alignment: Alignment.bottomCenter,
                child: Transform.translate(
                  offset: Offset(dx, dy),
                  child: Transform.rotate(
                    angle: rot,
                    alignment: Alignment.bottomCenter,
                    child: Transform(
                      alignment: Alignment.bottomCenter,
                      transform: Matrix4.diagonal3Values(sx, sy, 1),
                      child: AnimatedSwitcher(
                        duration: const Duration(milliseconds: 350),
                        child: PuppyImage(
                          key: ValueKey(mood),
                          mood: mood,
                          height: h,
                          width: stageW,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              if (mood == PuppyMood.dozing) _zzz(t, h),
            ],
          );
        },
      ),
    );
  }

  /// 跑腿时身后的爪印：从左到右依次亮起再渐隐，循环往复。
  Widget _pawTrail(double t, double h) {
    return Positioned(
      left: 0,
      right: 0,
      bottom: h * 0.02,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
        children: [
          for (var i = 0; i < 5; i++)
            Transform.rotate(
              angle: i.isEven ? -0.3 : 0.3,
              child: Icon(
                Icons.pets,
                size: h * 0.13,
                color: PuppyColors.honey.withValues(
                  alpha: () {
                    // 每只爪印在一个周期里亮一次：相位错开。
                    final phase = (t * 2 - i / 5) % 1.0;
                    return (phase < 0.35
                            ? math.sin(phase / 0.35 * math.pi)
                            : 0.0) *
                        0.55;
                  }(),
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// 睡觉时头顶飘出的 Zzz：三个 z 依次升起、变大、渐隐。
  Widget _zzz(double t, double h) {
    return Positioned(
      right: h * 0.08,
      top: 0,
      child: SizedBox(
        width: h * 0.5,
        height: h * 0.55,
        child: Stack(
          clipBehavior: Clip.none,
          children: [
            for (var i = 0; i < 3; i++)
              Builder(
                builder: (context) {
                  final phase = (t * 2 + i / 3) % 1.0;
                  return Positioned(
                    left: phase * h * 0.22,
                    bottom: phase * h * 0.42,
                    child: Opacity(
                      opacity: math.sin(phase * math.pi) * 0.85,
                      child: Text(
                        'z',
                        style: TextStyle(
                          fontSize: h * (0.13 + 0.1 * phase),
                          fontWeight: FontWeight.bold,
                          color: PuppyColors.teal,
                        ),
                      ),
                    ),
                  );
                },
              ),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 信件：历史和当前内容都是小汪送的信
// ---------------------------------------------------------------------------

/// 邮票徽标：白边齿孔感 + 青绿/粉底 + 图标和字。
/// 文字信贴青绿邮票（信封图标），图片信贴粉邮票（照片图标）。
class StampBadge extends StatelessWidget {
  const StampBadge({super.key, required this.isImage, this.size = 44});

  final bool isImage;
  final double size;

  @override
  Widget build(BuildContext context) {
    final color = isImage ? PuppyColors.pink : PuppyColors.teal;
    return Transform.rotate(
      angle: 0.06,
      child: Container(
        width: size,
        height: size * 1.18,
        padding: EdgeInsets.all(size * 0.09),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(4),
          border: Border.all(color: PuppyColors.paperEdge),
          boxShadow: const [
            BoxShadow(
              color: Color(0x14000000),
              blurRadius: 4,
              offset: Offset(0, 2),
            ),
          ],
        ),
        child: Container(
          decoration: BoxDecoration(
            color: color.withValues(alpha: 0.16),
            borderRadius: BorderRadius.circular(2),
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                isImage ? Icons.photo_outlined : Icons.mail_outline,
                size: size * 0.42,
                color: color,
              ),
              Text(
                isImage ? '图片' : '文字',
                style: TextStyle(
                  fontSize: size * 0.22,
                  height: 1.1,
                  color: color,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 航空信条纹：卡片顶部一条红/青绿斜纹，像航空信封的边。
class AirmailStripe extends StatelessWidget {
  const AirmailStripe({super.key, this.height = 7});

  final double height;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: height,
      width: double.infinity,
      child: CustomPaint(painter: _AirmailPainter()),
    );
  }
}

class _AirmailPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    const stripeW = 16.0;
    final colors = [PuppyColors.stampRed, Colors.white, PuppyColors.teal];
    var i = 0;
    for (var x = -size.height; x < size.width; x += stripeW, i++) {
      final paint = Paint()..color = colors[i % colors.length];
      final path = Path()
        ..moveTo(x, size.height)
        ..lineTo(x + size.height, 0)
        ..lineTo(x + size.height + stripeW, 0)
        ..lineTo(x + stripeW, size.height)
        ..close();
      canvas.drawPath(path, paint);
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

/// 一封信的卡片：信纸底 + 航空信条纹顶边 + 右上角邮票。
/// [stamp] 为 null 时不贴邮票（比如二维码那封“邀请信”）。
class LetterCard extends StatelessWidget {
  const LetterCard({
    super.key,
    required this.child,
    this.stamp,
    this.onTap,
    this.padding = const EdgeInsets.fromLTRB(16, 14, 16, 16),
  });

  final Widget child;

  /// 邮票徽标（通常是 StampBadge），叠在右上角。
  final Widget? stamp;
  final VoidCallback? onTap;
  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) {
    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const AirmailStripe(),
        Padding(padding: padding, child: child),
      ],
    );
    return Card(
      color: PuppyColors.paper,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(20),
        side: const BorderSide(color: PuppyColors.paperEdge),
      ),
      child: Stack(
        children: [
          if (onTap != null)
            InkWell(onTap: onTap, child: body)
          else
            body,
          if (stamp != null)
            Positioned(top: 14, right: 12, child: IgnorePointer(child: stamp)),
        ],
      ),
    );
  }
}

/// 场景图横幅：圆角裁剪的插画（欢迎、空信箱、送信到新家）。
class SceneBanner extends StatelessWidget {
  const SceneBanner({
    super.key,
    required this.asset,
    this.aspectRatio = 16 / 9,
  });

  final String asset;
  final double aspectRatio;

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(20),
      child: AspectRatio(
        aspectRatio: aspectRatio,
        child: Image.asset(
          asset,
          fit: BoxFit.cover,
          errorBuilder: (_, _, _) =>
              const ColoredBox(color: PuppyColors.tealSoft),
        ),
      ),
    );
  }
}

/// 新信落入动画：从上方轻轻掉下来并回弹，像被投进信箱。
/// 用 key 区分新旧条目——只有新出现的条目会播。
class LetterDropIn extends StatelessWidget {
  const LetterDropIn({super.key, required this.child, this.animate = true});

  final Widget child;
  final bool animate;

  @override
  Widget build(BuildContext context) {
    if (!animate || MediaQuery.disableAnimationsOf(context)) return child;
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: const Duration(milliseconds: 650),
      curve: Curves.easeOutBack,
      builder: (context, p, child) {
        return Opacity(
          opacity: p.clamp(0, 1),
          child: Transform.translate(
            offset: Offset(0, -26 * (1 - p)),
            child: Transform.rotate(angle: -0.02 * (1 - p), child: child),
          ),
        );
      },
      child: child,
    );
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
