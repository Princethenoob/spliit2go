import 'dart:async';

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../api/spliit_client.dart';
import '../db/app_database.dart';
import '../l10n/category_names.dart';
import '../l10n/context_l10n.dart';
import '../models/category.dart';
import '../models/expense.dart';
import '../models/group.dart';
import '../services/group_analytics.dart';
import '../sync/outbox.dart';
import '../widgets/empty_state.dart';
import '../widgets/expense_list.dart';
import 'expense_details_sheet.dart';

/// Every expense of one category in the Stats tab's date range: what a
/// tap on the category donut or a category row opens. Reimbursements are
/// left out, as from the figure that was tapped ([GroupAnalytics]).
///
/// Live, like Stats itself: it watches the group's cached expenses, so an
/// expense edited or deleted from its details here leaves or changes in
/// the list straight away, and works offline.
class CategoryExpensesScreen extends StatefulWidget {
  const CategoryExpensesScreen({
    super.key,
    required this.client,
    required this.db,
    required this.outbox,
    required this.group,
    required this.categoryId,
    required this.range,
    this.categories = const {},
    this.activeUserId,
  });

  final SpliitClient client;
  final AppDatabase db;
  final Outbox outbox;
  final Group group;
  final int categoryId;
  final StatsDateRange range;

  /// The categories Stats knows, by id, for names and icons.
  final Map<int, Category> categories;
  final String? activeUserId;

  @override
  State<CategoryExpensesScreen> createState() => _CategoryExpensesScreenState();
}

class _CategoryExpensesScreenState extends State<CategoryExpensesScreen> {
  late final Stream<List<ExpenseRow>> _expensesStream = widget.db.watchExpensesForGroup(widget.group.id);

  Category _categoryFor(int id) => widget.categories[id] ?? Category(id: id, name: 'Category $id', grouping: 'Other');

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(localizedCategoryLabel(context, widget.categoryId, widget.categories[widget.categoryId])),
      ),
      body: StreamBuilder<List<ExpenseRow>>(
        stream: _expensesStream,
        builder: (context, snapshot) {
          final rows = snapshot.data;
          if (rows == null) return const Center(child: CircularProgressIndicator());
          final expenses = GroupAnalytics(
            participants: widget.group.participants,
            expenses: rows.map(widget.db.rowToExpense).toList(),
            range: widget.range,
            today: DateTime.now(),
          ).expensesInCategory(widget.categoryId);
          if (expenses.isEmpty) {
            return EmptyState(icon: LucideIcons.chartPie, title: context.l10n.statsCategoryExpensesEmpty);
          }
          return ExpenseDateList(
            expenses: expenses,
            currency: widget.group.currency,
            decimalDigits: widget.group.decimalDigits,
            categoryFor: _categoryFor,
            participants: widget.group.participants,
            activeUserId: widget.activeUserId,
            onTap: _openExpenseDetails,
          );
        },
      ),
    );
  }

  // Something changed there (an edit saved, a failed expense requeued):
  // send what's pending, as the group screen does. The list itself
  // follows the cache on its own.
  Future<void> _openExpenseDetails(Expense e) async {
    final changed = await showExpenseDetails(
      context,
      expenseId: e.id,
      group: widget.group,
      db: widget.db,
      client: widget.client,
      outbox: widget.outbox,
      categories: widget.categories.values.toList(),
      activeUserId: widget.activeUserId,
    );
    if (changed) unawaited(widget.outbox.flush().then<void>((_) {}, onError: (Object _) {}));
  }
}
