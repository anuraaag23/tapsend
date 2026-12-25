import 'package:flutter/material.dart';

enum AppFormFactor {
  compactPhone,
  phone,
  tablet,
  desktop,
}

class ResponsiveLayout {
  ResponsiveLayout._();

  static AppFormFactor formFactorOf(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    return formFactorForSize(size);
  }

  static AppFormFactor formFactorForSize(Size size) {
    if (size.width >= 1080) return AppFormFactor.desktop;
    if (size.width >= 640) return AppFormFactor.tablet;
    if (size.width < 375) return AppFormFactor.compactPhone;
    return AppFormFactor.phone;
  }

  static bool isWide(BuildContext context) =>
      MediaQuery.sizeOf(context).width >= 640.0;

  static bool isCompactHeight(BuildContext context) =>
      MediaQuery.sizeOf(context).height < 520.0;

  static bool isLandscape(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    return MediaQuery.orientationOf(context) == Orientation.landscape ||
        size.width > size.height;
  }

  static double horizontalPadding(BuildContext context) {
    return switch (formFactorOf(context)) {
      AppFormFactor.compactPhone => 12.0,
      AppFormFactor.phone => 16.0,
      AppFormFactor.tablet => 22.0,
      AppFormFactor.desktop => 28.0,
    };
  }

  static double contentMaxWidth(BuildContext context) {
    return switch (formFactorOf(context)) {
      AppFormFactor.compactPhone => double.infinity,
      AppFormFactor.phone => 560.0,
      AppFormFactor.tablet => 760.0,
      AppFormFactor.desktop => 960.0,
    };
  }
}
