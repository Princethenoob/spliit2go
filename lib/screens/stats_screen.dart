import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../api/spliit_client.dart';
import '../db/app_database.dart';
import '../l10n/category_names.dart';
import '../l10n/context_l10n.dart';
import '../models/category.dart';
import '../models/group.dart';
import '../services/category_store.dart';
import '../services/group_analytics.dart';
import '../services/stats_calculator.dart';
import '../sync/outbox.dart';
import '../theme.dart';
import '../utils/date_format.dart';
import '../utils/money.dart';
import '../widgets/bottom_inset.dart';
import '../widgets/category_icon.dart';
import '../widgets/empty_state.dart';
import '../widgets/group_monogram.dart';
import '../widgets/grouped_section.dart';
import '../widgets/label_and_value.dart';
import '../widgets/money.dart';
import '../widgets/participant_colors.dart';
import '../widgets/stats_charts.dart';
import '../widgets/text_scaled.dart';
import 'category_expenses_screen.dart';

/// The web app's Stats tab and more (issue #27, split from #6 alongside
/// Activity -- see issue #26), computed entirely from a live
/// [AppDatabase.watchExpensesForGroup] stream (issue #47) the same way
/// Balances is. Works offline, reflects any pending unsynced expenses
/// immediately, and -- since it's a stream rather than a one-shot load --
/// picks up any later change (an expense added/edited/synced elsewhere)
/// without needing its own reload wiring.
///
/// A date range (all time, today, the last 7 days, or a custom range
/// from Material's date range picker) drives every section under it:
/// - "The group" (issue #103): the group's total spending.
/// - Daily burn rate: the average spending per active day, and the
///   group's spending each day as bars.
/// - By category: a donut of the categories' parts, and their totals;
///   tapping a slice or a row lists that category's expenses in the
///   range ([CategoryExpensesScreen]).
/// - Fair share: what each participant paid next to what they actually
///   consumed, as bars side by side.
/// - By participant: those two figures as amounts, and the category
///   most of each person's share went to.
///
/// Every figure comes from [GroupAnalytics], plain Dart with no widgets:
/// reimbursements left out, each share by its split mode. Not ported from
/// the web app: month-by-month trends and recurring-spending projections
/// (decisions/feature-backlog.md item 10).
///
/// Category *names* are best-effort: a live fetch on open, the last list
/// read, or Spliit's seeded list offline (#132), falling back to
/// "Category <id>". The totals themselves never depend on that fetch
/// succeeding.
class StatsScreen extends StatefulWidget {
  final SpliitClient client;
  final AppDatabase db;
  final Outbox outbox;
  final Group group;

  /// See BalancesScreen's own doc comment on its identical field --
  /// same reasoning (issue #38): true embeds just the content, with no
  /// Scaffold/AppBar of its own, for use as one of GroupScreen's tab
  /// bodies.
  final bool embedded;

  /// Who "you" are, for the people's colors (#306).
  final String? activeUserId;

  const StatsScreen({
    super.key,
    required this.client,
    required this.db,
    required this.outbox,
    required this.group,
    this.embedded = false,
    this.activeUserId,
  });

  @override
  State<StatsScreen> createState() => _StatsScreenState();
}

class _StatsScreenState extends State<StatsScreen> {
  late final Stream<List<ExpenseRow>> _expensesStream;
  Map<int, Category> _categoryNames = {for (final c in spliitSeedCategories) c.id: c};
  StreamSubscription<List<Category>>? _categoriesSub;

  /// Not kept past this screen: Stats opens on all time.
  StatsDateRange _range = const StatsDateRange.allTime();

  @override
  void initState() {
    super.initState();
    _expensesStream = widget.db.watchExpensesForGroup(widget.group.id);
    // Best-effort only -- see class doc comment. Never blocks the
    // totals, which don't need category names to be correct. Offline,
    // the names are the ones last read, or Spliit's seeded ones (#132).
    final categories = CategoryStore.of(widget.db);
    _categoriesSub = categories.watch(widget.client).listen((cats) {
      if (mounted) setState(() => _categoryNames = {for (final c in cats) c.id: c});
    });
    categories.refresh(widget.client);
  }

  @override
  void dispose() {
    _categoriesSub?.cancel();
    super.dispose();
  }

  // Delegates to the app-wide formatMoney helper (issue #50), in the
  // group's currency.
  String _money(int cents) =>
      formatMoney(cents, widget.group.currency, decimalDigits: widget.group.decimalDigits, locale: context.appLocale);

  // Translated at presentation time (issue #51); an id whose Category
  // hasn't been fetched falls back to the localized "General" (id 0) or
  // "Category {id}".
  String _categoryLabel(int categoryId) => localizedCategoryLabel(context, categoryId, _categoryNames[categoryId]);

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<List<ExpenseRow>>(
      stream: _expensesStream,
      builder: (context, snapshot) {
        final rows = snapshot.data;
        final Widget body;
        if (rows == null) {
          body = const Center(child: CircularProgressIndicator());
        } else {
          final expenses = rows.map(widget.db.rowToExpense).toList();
          // Settlements alone aren't spending: still the empty state, with
          // no range to pick from.
          if (expenses.every((e) => e.isSettlement)) {
            body = EmptyState(icon: LucideIcons.chartColumn, title: context.l10n.commonNoExpensesYet);
          } else {
            body = _body(
              context,
              GroupAnalytics(
                participants: widget.group.participants,
                expenses: expenses,
                range: _range,
                today: DateTime.now(),
              ),
            );
          }
        }
        if (widget.embedded) return body;
        return Scaffold(appBar: AppBar(title: Text(context.l10n.statsTitle)), body: body);
      },
    );
  }

  Widget _body(BuildContext context, GroupAnalytics analytics) {
    return GroupedScrollClip(
      child: ListView(
        padding: withBottomInset(context, const EdgeInsets.only(top: 16)),
        children: [
          _rangeChips(context, analytics),
          if (analytics.isEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 32),
              child: EmptyState(
                icon: LucideIcons.calendarSearch,
                title: context.l10n.statsRangeEmptyTitle,
                description: context.l10n.statsRangeEmptyBody,
              ),
            )
          else ...[
            _groupSection(context, analytics),
            _burnRateSection(context, analytics),
            _categorySection(context, analytics),
            _fairShareSection(context, analytics),
            _participantSection(context, analytics),
          ],
        ],
      ),
    );
  }

  // --- The date range ---

  Widget _rangeChips(BuildContext context, GroupAnalytics analytics) {
    final l10n = context.l10n;
    Widget chip(StatsRangePreset preset, String label, VoidCallback onSelected) => ChoiceChip(
          label: Text(label),
          selected: _range.preset == preset,
          onSelected: (_) => onSelected(),
        );
    void select(StatsDateRange range) {
      if (range != _range) setState(() => _range = range);
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(GroupedSection.inset, 0, GroupedSection.inset, GroupedSection.spacing),
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          chip(StatsRangePreset.allTime, l10n.statsRangeAllTime, () => select(const StatsDateRange.allTime())),
          chip(StatsRangePreset.today, l10n.statsRangeToday, () => select(const StatsDateRange.today())),
          chip(StatsRangePreset.last7Days, l10n.statsRangeLast7Days, () => select(const StatsDateRange.last7Days())),
          // Picked again on every tap, so a chosen range can be changed.
          chip(StatsRangePreset.custom, _customLabel(context, analytics.today), () => _pickRange(analytics.today)),
        ],
      ),
    );
  }

  /// "Custom range" until one is picked, then its first and last day,
  /// with the year only when it isn't this one.
  String _customLabel(BuildContext context, DateTime today) {
    final start = _range.start, end = _range.end;
    if (_range.preset != StatsRangePreset.custom || start == null || end == null) {
      return context.l10n.statsRangeCustom;
    }
    final locale = context.regionalDateLocale;
    final withYear = start.year != today.year || end.year != today.year;
    return context.l10n.statsRangeCustomValue(
      formatDate(start, locale: locale, withYear: withYear),
      formatDate(end, locale: locale, withYear: withYear),
    );
  }

  Future<void> _pickRange(DateTime today) async {
    final current = _range.boundsOn(today);
    final picked = await showDateRangePicker(
      context: context,
      // Far enough either way for any group's expenses, upcoming ones
      // included.
      firstDate: DateTime(today.year - 20),
      lastDate: DateTime(today.year + 5, 12, 31),
      currentDate: today,
      initialDateRange: _range.preset == StatsRangePreset.custom && current != null
          ? DateTimeRange(start: current.first, end: current.last)
          : null,
    );
    if (picked == null || !mounted) return;
    setState(() => _range = StatsDateRange.custom(picked.start, picked.end));
  }

  // --- The sections ---

  // One figure, like spliit-ios's StatsView "The group" section (issue
  // #103): the group's total, unsigned, under a label that says which way
  // it goes. Negative only if refunds outweigh spending, which spliit-ios
  // calls earnings.
  Widget _groupSection(BuildContext context, GroupAnalytics analytics) {
    final theme = Theme.of(context);
    final total = analytics.totalCents;
    return GroupedSection(
      caption: context.l10n.statsSectionGroup,
      footer: context.l10n.statsGroupFooter,
      children: [
        Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                total < 0 ? context.l10n.statsGroupTotalEarnings : context.l10n.statsGroupTotalSpending,
                style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant),
              ),
              const SizedBox(height: 4),
              Money(_money(total.abs()), size: MoneySize.hero),
            ],
          ),
        ),
      ],
    );
  }

  Widget _burnRateSection(BuildContext context, GroupAnalytics analytics) {
    final theme = Theme.of(context);
    final l10n = context.l10n;
    return GroupedSection(
      caption: l10n.statsSectionBurnRate,
      footer: l10n.statsBurnRateFooter,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                l10n.statsBurnRateLabel,
                style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant),
              ),
              const SizedBox(height: 4),
              Money(_money(analytics.burnRateCents), size: MoneySize.lead),
              const SizedBox(height: 2),
              Text(l10n.statsBurnRateActiveDays(analytics.activeDayCount), style: theme.textTheme.bodySmall),
              const SizedBox(height: 16),
              DailySpendingChart(days: analytics.dailySpending, money: _money),
            ],
          ),
        ),
      ],
    );
  }

  Widget _categorySection(BuildContext context, GroupAnalytics analytics) {
    final categories = analytics.categoryTotals;
    // Each slice's color by its place, so neighbours differ; the category
    // icons' colors are by grouping, which several slices can share.
    final colors = <int, Color>{
      for (final (i, c) in categories.where((c) => c.totalCents > 0).indexed)
        c.categoryId: monogramPalette[i % monogramPalette.length],
    };
    final slices = [
      for (final c in categories)
        if (colors[c.categoryId] case final color?)
          DonutSlice(categoryId: c.categoryId, fraction: analytics.categoryFraction(c), color: color),
    ];
    return LayoutBuilder(builder: (context, constraints) {
      // Category names are short and known, so the amounts go under
      // only when a row's own name and amount don't fit, not by Paid
      // for's half-the-row rule, nor the longest name against the
      // largest amount (Kenneth, #306): one large total put them all
      // under. Still all or none. The row's chevron takes its share.
      final label = Theme.of(context).textTheme.bodyLarge;
      final room = constraints.maxWidth - 4 * GroupedSection.inset - context.textScaled(24) - 16 - 16 - 24 - 16;
      final under = categories.any((c) =>
          measuredTextWidth(context, _categoryLabel(c.categoryId), label) +
              measuredTextWidth(context, _money(c.totalCents), Money.styleOf(context)) >
          room);
      return GroupedSection(
        caption: context.l10n.statsSectionByCategory,
        footer: context.l10n.statsCategoryFooter,
        dividerIndent: 56,
        children: [
          if (slices.isNotEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 16),
              child: CategoryDonutChart(
                slices: slices,
                onTap: (id) => _openCategory(context, id),
              ),
            ),
          for (final c in categories)
            _categoryTile(context, c, analytics.categoryFraction(c), colors[c.categoryId], under),
        ],
      );
    });
  }

  Widget _fairShareSection(BuildContext context, GroupAnalytics analytics) {
    final l10n = context.l10n;
    final paidColor = Theme.of(context).colorScheme.primary;
    final consumedColor = SpliitColors.of(context).brandSecondary;
    return GroupedSection(
      caption: l10n.statsSectionFairShare,
      footer: l10n.statsFairShareFooter,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                spacing: 16,
                runSpacing: 4,
                children: [
                  ChartLegendEntry(color: paidColor, label: l10n.statsFairSharePaid),
                  ChartLegendEntry(color: consumedColor, label: l10n.statsFairShareConsumed),
                ],
              ),
              const SizedBox(height: 16),
              FairShareChart(
                shares: analytics.fairShares,
                colors: participantColors(widget.group.participants, widget.activeUserId),
                money: _money,
                paidColor: paidColor,
                consumedColor: consumedColor,
              ),
            ],
          ),
        ),
      ],
    );
  }

  // A monogram before each name, as Paid for's (#306); every amount
  // under its name or none, as there.
  Widget _participantSection(BuildContext context, GroupAnalytics analytics) {
    final shares = analytics.fairShares;
    return LayoutBuilder(builder: (context, constraints) {
      final colors = participantColors(widget.group.participants, widget.activeUserId);
      final under = _valuesGoUnder(context, constraints, [for (final p in shares) p.paidCents]);
      return GroupedSection(
        caption: context.l10n.statsSectionByParticipant,
        dividerIndent: 56,
        children: [for (final p in shares) _participantTile(context, p, colors, under)],
      );
    });
  }

  void _openCategory(BuildContext context, int categoryId) {
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => CategoryExpensesScreen(
        client: widget.client,
        db: widget.db,
        outbox: widget.outbox,
        group: widget.group,
        categoryId: categoryId,
        range: _range,
        categories: _categoryNames,
        activeUserId: widget.activeUserId,
      ),
    ));
  }

  // Rows are a label and an amount that share a line when they fit and
  // stack when they don't, not ListTile.trailing: a trailing amount has
  // no width limit, and in French at large text it took the whole tile
  // (#103).
  bool _valuesGoUnder(BuildContext context, BoxConstraints constraints, List<int> cents) => valuesGoUnder(
      row: constraints.maxWidth - 4 * GroupedSection.inset,
      label: context.textScaled(24) + 16,
      widest: 16 +
          [for (final c in cents) measuredTextWidth(context, _money(c), Money.styleOf(context))].fold(0.0, math.max));

  Widget _participantTile(BuildContext context, ParticipantFairShare p, Map<String, Color> colors, bool under) {
    final small = Theme.of(context).textTheme.bodySmall;
    final top = p.topCategoryId;
    return GroupedRow(
      title: MonogramLabel(
        monogram: Monogram(name: p.name, color: colors[p.participantId] ?? monogramPalette.first, radius: 12),
        name: Text(p.name),
      ),
      value: Money(_money(p.paidCents)),
      valueUnder: under,
      // Under the name, past the monogram.
      subtitle: Padding(
        padding: EdgeInsetsDirectional.only(start: context.textScaled(24) + 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _pair(
              Text(context.l10n.statsParticipantPaidCount(p.paidCount)),
              Text(context.l10n.statsParticipantShare(_money(p.consumedCents)), style: small),
            ),
            if (top != null) Text(context.l10n.statsTopCategory(_categoryLabel(top)), style: small),
          ],
        ),
      ),
    );
  }

  Widget _categoryTile(BuildContext context, CategorySpending c, double fraction, Color? color, bool under) {
    return GroupedRow(
      // The expense rows' icon, at a monogram's size.
      title: MonogramLabel(
        monogram: CategoryIconGlyph(category: _categoryNames[c.categoryId], size: 24),
        name: Text(_categoryLabel(c.categoryId)),
      ),
      value: Money(_money(c.totalCents)),
      valueUnder: under,
      // Its part of the donut, in the slice's color: the chart's legend.
      subtitle: color == null
          ? null
          : Padding(
              padding: EdgeInsetsDirectional.only(start: context.textScaled(24) + 16),
              child: ChartLegendEntry(
                color: color,
                label: formatPercent(fraction, locale: context.appLocale),
              ),
            ),
      navigates: true,
      onTap: () => _openCategory(context, c.categoryId),
    );
  }

  Widget _pair(Widget label, Widget amount) => Wrap(
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 16,
        children: [label, amount],
      );
}
