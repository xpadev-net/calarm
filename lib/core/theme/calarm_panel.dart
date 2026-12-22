import 'package:flutter/material.dart';

import 'calarm_theme.dart';

/// A filled, rounded tile used to group related content.
///
/// Built on [Material] so ink effects of list tiles inside it stay visible.
class CalarmPanel extends StatelessWidget {
  const CalarmPanel({
    super.key,
    this.padding = EdgeInsets.zero,
    required this.child,
  });

  final EdgeInsetsGeometry padding;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Theme.of(context).colorScheme.surfaceContainer,
      borderRadius: BorderRadius.circular(calarmPanelRadius),
      clipBehavior: Clip.antiAlias,
      child: Padding(padding: padding, child: child),
    );
  }
}
