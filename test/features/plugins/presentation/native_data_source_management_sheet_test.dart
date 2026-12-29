import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:mg_read/shared/presentation/theme/app_theme.dart';
import 'package:mg_read/features/plugins/presentation/data_source_management_sheets.dart';

void main() {
  testWidgets('native runtime build exposes the Rust data-source entry', (tester) async {
    DataSourceImportChoice? result;
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(onPressed: () async => result = await showDataSourceImportSheet(context), child: const Text('open')),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    if (!const bool.fromEnvironment('MGREAD_NATIVE_RUNTIME') && !supportsNativeSourceImport) {
      expect(find.byKey(const Key('data-source-add-native')), findsNothing);
      expect(find.byKey(const Key('data-source-add-node')), findsOneWidget);
      return;
    }
    expect(find.byKey(const Key('data-source-add-native')), findsOneWidget);
    if (!supportsSourceCollectionImport) {
      expect(find.text('本地安装包（原生）'), findsOneWidget);
      expect(find.byKey(const Key('data-source-add-node')), findsNothing);
    }
    await tester.tap(find.byKey(const Key('data-source-add-native')));
    await tester.pumpAndSettle();
    expect(result, DataSourceImportChoice.native);
  });
}
