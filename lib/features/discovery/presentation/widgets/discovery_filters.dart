/// Mobile discovery filters. The source supplies complete navigation targets
/// for each option and for reset. Selection stays with the document owner.
library;

import 'package:flutter/material.dart';
import 'package:mgread_plugin_runtime/mgread_plugin_runtime.dart';

class DiscoveryFilters extends StatelessWidget {
  const DiscoveryFilters({required this.component, required this.onSelected, super.key});

  final PluginDiscoveryFiltersComponent component;
  final ValueChanged<String> onSelected;

  @override
  Widget build(BuildContext context) {
    if (component.groups.isEmpty) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final group in component.groups) ...[
          Text(group.label, style: Theme.of(context).textTheme.titleMedium),
          SingleChildScrollView(
            key: PageStorageKey((component.id, group.id)),
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (final option in group.options)
                  Padding(
                    padding: const EdgeInsets.only(right: 10),
                    child: ChoiceChip(
                      label: Text(option.label),
                      selected: option.id == group.selectedOptionId,
                      onSelected: (_) => onSelected(option.target),
                    ),
                  ),
              ],
            ),
          ),
        ],
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton(onPressed: () => onSelected(component.resetTarget), child: const Text('重置筛选')),
        ),
      ],
    );
  }
}
