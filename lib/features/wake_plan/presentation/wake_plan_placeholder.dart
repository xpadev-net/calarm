import 'package:flutter/material.dart';

import '../../../core/theme/calarm_panel.dart';

class WakePlanPlaceholder extends StatelessWidget {
  const WakePlanPlaceholder({super.key});

  @override
  Widget build(BuildContext context) {
    return const _FeatureTile(
      title: 'Wake plan',
      subtitle: 'Boundary for planned wake schedule flows.',
    );
  }
}

class _FeatureTile extends StatelessWidget {
  const _FeatureTile({required this.title, required this.subtitle});

  final String title;
  final String subtitle;

  @override
  Widget build(BuildContext context) {
    return CalarmPanel(
      child: ListTile(title: Text(title), subtitle: Text(subtitle)),
    );
  }
}
