import 'package:flutter/material.dart';

import '../../theme/rpx.dart';

/// Auth Hero 区。头顶是启动图里坐着的两个人。
class AuthHero extends StatelessWidget {
  const AuthHero({
    super.key,
    required this.brandName,
    required this.title,
    this.subtitle = '',
  });

  final String brandName;
  final String title;
  final String subtitle;

  @override
  Widget build(BuildContext context) {
    final topPad = MediaQuery.paddingOf(context).top;
    return SizedBox(
      width: double.infinity,
      height: topPad + rpx(context, 640),
      child: Stack(
        fit: StackFit.expand,
        children: [
          const DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [Color(0xFF2A2488), Color(0xFF7A62E8)],
              ),
            ),
          ),
          Image.asset(
            'assets/image/login_couple.jpg',
            fit: BoxFit.cover,
            alignment: Alignment.bottomCenter,
          ),
          const DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [Color(0x66201880), Color(0x00201880)],
                stops: [0, 0.46],
              ),
            ),
          ),
          Padding(
            padding: EdgeInsets.fromLTRB(
              rpx(context, 56),
              topPad + rpx(context, 88),
              rpx(context, 56),
              rpx(context, 36),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  brandName,
                  style: TextStyle(
                    fontSize: rpx(context, 64),
                    fontWeight: FontWeight.w700,
                    color: Colors.white,
                    letterSpacing: rpx(context, 10),
                    height: 1.2,
                    shadows: const [
                      Shadow(
                        color: Color(0x662B2F9C),
                        blurRadius: 12,
                        offset: Offset(0, 2),
                      ),
                    ],
                  ),
                ),
                SizedBox(height: rpx(context, 12)),
                Text(
                  title,
                  style: TextStyle(
                    fontSize: rpx(context, 34),
                    fontWeight: FontWeight.w500,
                    color: Colors.white.withValues(alpha: 0.96),
                    letterSpacing: rpx(context, 2),
                  ),
                ),
                if (subtitle.isNotEmpty) ...[
                  SizedBox(height: rpx(context, 8)),
                  Text(
                    subtitle,
                    style: TextStyle(
                      fontSize: rpx(context, 26),
                      color: const Color.fromRGBO(224, 235, 255, 0.92),
                      letterSpacing: rpx(context, 1),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}
