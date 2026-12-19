import 'package:flutter/material.dart';

import '../../app/theme.dart';

/// How wide the line between a list and the video is, and the strip a folded list leaves. The
/// tab fills it, so this is also the tab's width.
const double kFoldLine = 18;

/// The little tab at the top of the line between a list and the video. A click folds the list
/// away so the video gets the whole width. It only ever folds when you click it.
class FoldTab extends StatelessWidget {
  final VoidCallback onTap;
  const FoldTab({super.key, required this.onTap});

  @override
  Widget build(BuildContext context) => Tooltip(
        message: 'Hide the list',
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(onTap: onTap, child: _tab(Icons.chevron_left)),
        ),
      );
}

/// What a folded list leaves behind: a slim strip. A click anywhere on it brings the list back
/// at the width it had.
class FoldedStrip extends StatelessWidget {
  final VoidCallback onTap;
  const FoldedStrip({super.key, required this.onTap});

  @override
  Widget build(BuildContext context) => Tooltip(
        message: 'Show the list',
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onTap,
            child: Container(
              width: kFoldLine,
              color: BMColors.surface,
              padding: const EdgeInsets.only(top: 8),
              child: Column(
                children: [
                  _tab(Icons.chevron_right),
                  const SizedBox(height: 6),
                  Expanded(child: Container(width: 1, color: BMColors.border)),
                ],
              ),
            ),
          ),
        ),
      );
}

Widget _tab(IconData icon) => Container(
      width: kFoldLine,
      height: 38,
      decoration: BoxDecoration(
        color: BMColors.surfaceHigh,
        border: Border.all(color: BMColors.border),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Icon(icon, size: 15, color: BMColors.text),
    );
