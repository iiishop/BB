import 'package:flutter/material.dart';

/// A labelled search field using the same controls and typography as forms.
class AppSearchField extends StatelessWidget {
  const AppSearchField({
    super.key,
    required this.label,
    required this.onChanged,
    this.onSubmitted,
  });

  final String label;
  final ValueChanged<String> onChanged;
  final ValueChanged<String>? onSubmitted;

  @override
  Widget build(BuildContext context) => TextField(
    style: Theme.of(context).textTheme.bodyMedium,
    textInputAction: TextInputAction.search,
    decoration: InputDecoration(
      labelText: label,
      floatingLabelBehavior: FloatingLabelBehavior.always,
      prefixIcon: const Icon(Icons.search_rounded),
    ),
    onChanged: onChanged,
    onSubmitted: onSubmitted,
  );
}
