/// 首页书架分区与状态筛选控件。
///
/// 职责：
/// - 在同一视觉节奏中呈现最近阅读、书架和状态筛选。
/// - 通过显式回调更新首页局部选择，不拥有书架数据。
///
/// 注意：
/// - 窄屏状态筛选保持单行横向滚动，不压缩或换行。
///
library;

import 'package:mg_read_motion/mg_read_motion.dart';
import 'package:flutter/material.dart';

import 'package:mg_read/shared/presentation/theme/app_theme.dart';
import 'package:mg_read/features/library/presentation/library_home_view_data.dart';

/// Two-section navigation for recently updated and shelf views.
class LibrarySectionNavigation extends StatelessWidget {
  /// Creates the section control with an explicit selected value.
  const LibrarySectionNavigation({required this.selected, required this.onSelected, super.key});

  final LibraryHomeSection selected;
  final ValueChanged<LibraryHomeSection> onSelected;

  @override
  Widget build(BuildContext context) {
    final AppThemeTokens tokens = AppThemeTokens.of(context);
    return _SegmentTrack(
      color: tokens.mutedSurface.withValues(alpha: 0.78),
      border: Border.all(color: tokens.divider),
      children: <Widget>[
        _SectionButton(label: '最近阅读', section: LibraryHomeSection.recentUpdates, selected: selected, onSelected: onSelected),
        _SectionButton(label: '书架', section: LibraryHomeSection.shelf, selected: selected, onSelected: onSelected),
      ],
    );
  }
}

/// The track is inset vertically so each segment retains its full touch area.
class _SegmentTrack extends StatelessWidget {
  const _SegmentTrack({required this.color, required this.children, this.border});

  final Color color;
  final Border? border;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: <Widget>[
        Positioned.fill(
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: (AppSpacing.compactTouchTarget - AppSpacing.sectionControlHeight) / 2),
            child: DecoratedBox(
              decoration: BoxDecoration(color: color, borderRadius: AppRadii.pill, border: border),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2),
          child: Row(mainAxisSize: MainAxisSize.min, children: children),
        ),
      ],
    );
  }
}

class _SegmentLabel extends StatelessWidget {
  const _SegmentLabel({
    required this.selected,
    required this.color,
    required this.child,
    this.minWidth = AppSpacing.compactTouchTarget,
    this.border,
    this.shadow,
  });

  final bool selected;
  final Color color;
  final double minWidth;
  final Border? border;
  final List<BoxShadow>? shadow;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    const labelHeight = AppSpacing.sectionControlHeight - AppSpacing.unit;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: (AppSpacing.compactTouchTarget - labelHeight) / 2),
      child: AnimatedContainer(
        duration: AppMotion.effectiveDuration(context, AppMotion.navigationSelection),
        constraints: BoxConstraints(minWidth: minWidth, minHeight: labelHeight),
        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.compact, vertical: AppSpacing.unit),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: selected ? color : Colors.transparent,
          borderRadius: AppRadii.pill,
          border: border,
          boxShadow: selected ? shadow : null,
        ),
        child: child,
      ),
    );
  }
}

class _SectionButton extends StatelessWidget {
  const _SectionButton({required this.label, required this.section, required this.selected, required this.onSelected});

  final String label;
  final LibraryHomeSection section;
  final LibraryHomeSection selected;
  final ValueChanged<LibraryHomeSection> onSelected;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final AppThemeTokens tokens = AppThemeTokens.of(context);
    final bool isSelected = section == selected;

    return Semantics(
      button: true,
      selected: isSelected,
      child: MotionMaterial(
        color: Colors.transparent,
        child: InkWell(
          onTap: () => onSelected(section),
          borderRadius: AppRadii.pill,
          child: _SegmentLabel(
            selected: isSelected,
            color: tokens.surface,
            minWidth: AppSpacing.minimumTouchTarget,
            shadow: <BoxShadow>[BoxShadow(color: tokens.shadow.withValues(alpha: 0.08), blurRadius: 6, offset: const Offset(0, 2))],
            child: Text(
              label,
              style: theme.textTheme.bodyMedium?.copyWith(
                height: 1.1,
                fontWeight: isSelected ? FontWeight.w600 : FontWeight.w400,
                color: isSelected ? tokens.accent : tokens.mutedText,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Horizontally scrollable status filters with touch-safe hit targets.
class LibraryStatusFilterBar extends StatelessWidget {
  /// Creates the status filter control with a single selected filter.
  const LibraryStatusFilterBar({required this.selected, required this.onSelected, super.key});

  final LibraryStatusFilter selected;
  final ValueChanged<LibraryStatusFilter> onSelected;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      container: true,
      label: '书籍状态筛选',
      child: LayoutBuilder(
        key: const Key('library-status-filter-bar'),
        builder: (BuildContext context, BoxConstraints constraints) {
          return SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: ConstrainedBox(
              constraints: BoxConstraints(minWidth: constraints.maxWidth),
              child: Align(
                alignment: Alignment.centerRight,
                child: _SegmentTrack(
                  color: AppThemeTokens.of(context).mutedSurface.withValues(alpha: 0.62),
                  children: <Widget>[
                    for (final LibraryStatusFilter filter in LibraryStatusFilter.values)
                      _FilterChip(filter: filter, selected: filter == selected, onSelected: onSelected),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

class _FilterChip extends StatelessWidget {
  const _FilterChip({required this.filter, required this.selected, required this.onSelected});

  final LibraryStatusFilter filter;
  final bool selected;
  final ValueChanged<LibraryStatusFilter> onSelected;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final AppThemeTokens tokens = AppThemeTokens.of(context);
    final String label = _labelFor(filter);

    return Semantics(
      button: true,
      selected: selected,
      label: label,
      key: ValueKey<String>('library-filter-${filter.name}'),
      child: MotionMaterial(
        color: Colors.transparent,
        child: InkWell(
          onTap: () => onSelected(filter),
          borderRadius: AppRadii.pill,
          child: _SegmentLabel(
            selected: selected,
            color: tokens.accentSoft,
            border: Border.all(color: selected ? tokens.accent.withValues(alpha: 0.22) : Colors.transparent),
            child: ExcludeSemantics(
              child: Text(
                label,
                style: theme.textTheme.bodySmall?.copyWith(
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                  height: 1,
                  color: selected ? tokens.accent : tokens.mutedText,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  String _labelFor(LibraryStatusFilter filter) {
    return switch (filter) {
      LibraryStatusFilter.all => '全部',
      LibraryStatusFilter.ongoing => '连载',
      LibraryStatusFilter.completed => '完结',
      LibraryStatusFilter.local => '本地',
    };
  }
}
