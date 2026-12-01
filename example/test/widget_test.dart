// This is a basic Flutter widget test.
//
// To perform an interaction with a widget in your test, use the WidgetTester
// utility in the flutter_test package. For example, you can send tap and scroll
// gestures. You can also use WidgetTester to find child widgets in the widget
// tree, read text, and verify that the values of widget properties are correct.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:open_wearables_health_sdk_example/main.dart';

void main() {
  testWidgets('renders the wellnizz app shell', (WidgetTester tester) async {
    // Build our app and trigger a frame.
    await tester.pumpWidget(const MyApp());

    expect(find.text('wellnizz'), findsOneWidget);
    // The server host field was removed: users sign in with email only.
    expect(find.text('Host (e.g. https://api.example.com)'), findsNothing);
    expect(find.text('Email'), findsOneWidget);
  });
}
