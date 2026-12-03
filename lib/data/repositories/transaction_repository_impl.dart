import 'dart:async';

import '../../core/storage/secure_storage_service.dart';
import '../../domain/entities/finance_transaction.dart';
import '../../domain/entities/transaction_summary.dart';
import '../../domain/failures/data_failure.dart';
import '../../domain/repositories/transaction_repository.dart';
import '../models/transaction_model.dart';
import '../sources/local/transaction_local_source.dart';
import '../sources/remote/transaction_remote_source.dart';

/// Transaction repository backed by the REST API with an offline-first cache.
///
/// Reads are served from SQLite first (so the UI paints immediately, even with
/// no connection) and then refreshed from the backend. Writes and deletes apply
/// to SQLite immediately for a consistent online/offline UX, while background
/// sync replays queued changes in strict order (deletes first, then creates).
class TransactionRepositoryImpl implements TransactionRepository {
  TransactionRepositoryImpl(
    this._remoteSource,
    this._localSource,
    this._storage,
  );

  final TransactionRemoteSource _remoteSource;
  final TransactionLocalSource _localSource;
  final SecureStorageService _storage;

  Future<void>? _syncFuture;
  int _localIdSeed = 0;

  String? get _userId {
    final id = _storage.userId;
    return (id == null || id.isEmpty) ? null : id;
  }

  @override
  Stream<List<FinanceTransaction>> watchCurrentUserTransactions() {
    return _watch<List<FinanceTransaction>>(
      () async {
        final userId = _userId;
        if (userId == null) return const [];
        final items = await _localSource.readTransactions(userId);
        return items.map((item) => item.toEntity()).toList(growable: false);
      },
      refresh: (userId) => _reload(userId),
    );
  }

  @override
  Stream<TransactionSummary?> watchSummary() {
    return _watch<TransactionSummary?>(
      _readSummary,
      refresh: (userId) => _refreshSummary(userId),
    );
  }

  @override
  Future<void> refresh() async {
    await _restore();
    final userId = _userId;
    if (userId == null) return;
    await _localSource.init();
    await syncPendingTransactions();
    await _reload(userId);
  }

  @override
  Future<void> refreshTransactions({
    DateTime? from,
    DateTime? to,
    String? category,
  }) async {
    await _restore();
    final userId = _userId;
    if (userId == null) return;
    await _localSource.init();

    // Always flush queued deletions/creations before pulling remote rows so
    // stale server records never overwrite local offline actions.
    await syncPendingTransactions();

    final categoryFilter = _trimmed(category);
    try {
      final remote = await _remoteSource.fetchTransactions(
        from: from,
        to: to,
        category: categoryFilter,
      );
      await _localSource.replaceRemoteTransactions(
        userId,
        _withUser(remote, userId),
        // A filtered response is a subset, so cached rows outside the window
        // must be kept; only an unfiltered fetch may prune stale rows.
        pruneMissing: from == null && to == null && categoryFilter == null,
      );
    } on DataFailure {
      // Offline or backend unavailable: keep serving the cached list.
    }
  }

  @override
  Future<void> syncPendingTransactions() {
    final existing = _syncFuture;
    if (existing != null) return existing;

    final future = _runSync().whenComplete(() {
      _syncFuture = null;
    });
    _syncFuture = future;
    return future;
  }

  Future<void> _runSync() async {
    await _restore();
    final userId = _userId;
    if (userId == null) return;
    await _localSource.init();

    var syncedAny = false;

    // 1. Flush offline deletions first so removed items are permanently
    // dropped on the server before any subsequent read or write.
    if (await _flushPendingDeletes(userId)) syncedAny = true;

    // 2. Push offline creations in insertion order.
    for (final item in await _localSource.readPending(userId)) {
      try {
        final stored = await _remoteSource.createTransaction(
          type: _typeOf(item.type),
          amount: item.amount,
          category: item.category,
          date: item.date,
          note: item.note,
        );
        final serverId = stored.id.isEmpty ? item.id : stored.id;
        final swapped = await _localSource.markSynced(
          item.id,
          stored.copyWith(
            id: serverId,
            userId: userId,
          ),
        );
        if (!swapped && serverId.isNotEmpty && !_isLocalId(serverId)) {
          // The user deleted this item while the upload was in flight; clean
          // up the newly created remote row immediately.
          try {
            await _remoteSource.deleteTransaction(serverId);
          } catch (_) {}
        }
        syncedAny = true;
      } on DataFailure catch (failure) {
        // Still offline: keep the rest of the queue for the next attempt.
        if (failure.isOffline) break;
        // The backend rejected this one; leave it queued and carry on.
      }
    }

    // 3. Re-flush deletes in case the user deleted an item while sync was
    // running.
    if (await _flushPendingDeletes(userId)) syncedAny = true;

    if (syncedAny) await _refreshSummary(userId);
  }

  @override
  Future<FinanceTransaction> addTransaction({
    required TransactionType type,
    required double amount,
    required String category,
    required DateTime date,
    String? note,
  }) {
    return _createTransaction(
      type: type,
      amount: amount,
      category: category,
      date: date,
      note: note,
    );
  }

  @override
  Future<FinanceTransaction> addTransactionWithUserUpdate({
    required TransactionType type,
    required double amount,
    required String category,
    required DateTime date,
    String? note,
  }) {
    // The backend updates the user's totals atomically with the insert, so this
    // maps to the same endpoint as [addTransaction].
    return _createTransaction(
      type: type,
      amount: amount,
      category: category,
      date: date,
      note: note,
    );
  }

  @override
  Future<FinanceTransaction> updateTransaction({
    required String id,
    required TransactionType type,
    required double amount,
    required String category,
    required DateTime date,
    String? note,
  }) async {
    await _restore();
    final userId = _requireUserId();
    await _localSource.init();

    try {
      final stored = await _remoteSource.updateTransaction(
        id: id,
        type: type,
        amount: amount,
        category: category,
        date: date,
        note: note,
      );
      final cached = stored.copyWith(
        id: stored.id.isEmpty ? id : stored.id,
        userId: userId,
      );
      await _localSource.insertTransaction(cached, pendingSync: false);
      unawaited(_refreshSummary(userId));
      return cached.toEntity();
    } on DataFailure {
      rethrow;
    } catch (_) {
      throw const DataFailure('Could not update the transaction.');
    }
  }

  @override
  Future<void> deleteTransaction(FinanceTransaction transaction) async {
    await _restore();
    final userId = _requireUserId();
    await _localSource.init();

    final id = transaction.id.trim();
    if (id.isEmpty) {
      throw const DataFailure('Could not delete the transaction.');
    }

    // A transaction that never reached the backend — created offline, still
    // queued (`pending_sync = 1`) or carrying a temporary `local-…` id — only
    // lives in SQLite, so dropping the row is the whole delete.
    if (_isLocalId(id) || await _localSource.isPending(id)) {
      await _localSource.deleteTransaction(id);
      unawaited(_refreshSummary(userId));
      return;
    }

    // Offline-first delete: mark the row as `pending_delete = 1` in SQLite
    // immediately so the UI list and balance update identically whether online
    // or offline, and so no concurrent fetch can ever resurrect this row.
    await _localSource.markPendingDelete(id);

    // Attempt immediate remote cleanup; if offline, slow, or interrupted when
    // the user exits the app, `syncPendingTransactions` will replay the delete
    // reliably on the next connection.
    unawaited(_deleteRemoteAndPurge(id, userId));
  }

  Future<void> _deleteRemoteAndPurge(String id, String userId) async {
    try {
      await _remoteSource.deleteTransaction(id);
      await _localSource.deleteTransaction(id);
      await _refreshSummary(userId);
    } on DataFailure catch (failure) {
      if (failure.statusCode == 404) {
        await _localSource.deleteTransaction(id);
        await _refreshSummary(userId);
      }
      // Keep `pending_delete = 1` for any offline/transient error so the
      // background sync queue finishes it cleanly later.
    } catch (_) {
      // Keep `pending_delete = 1` for retry.
    }
  }

  Future<FinanceTransaction> _createTransaction({
    required TransactionType type,
    required double amount,
    required String category,
    required DateTime date,
    String? note,
  }) async {
    await _restore();
    final userId = _requireUserId();
    await _localSource.init();

    try {
      final stored = await _remoteSource.createTransaction(
        type: type,
        amount: amount,
        category: category,
        date: date,
        note: note,
      );
      final cached = stored.copyWith(
        id: stored.id.isEmpty ? _newLocalId() : stored.id,
        userId: userId,
      );
      await _localSource.insertTransaction(cached, pendingSync: false);
      unawaited(_refreshSummary(userId));
      return cached.toEntity();
    } on DataFailure catch (failure) {
      if (!failure.isOffline) rethrow;

      // Offline: keep the transaction locally and replay it once we're back.
      final queued = TransactionModel(
        id: _newLocalId(),
        userId: userId,
        type: type.name,
        amount: amount,
        category: category,
        date: date,
        note: note,
      );
      await _localSource.insertTransaction(queued, pendingSync: true);
      return queued.toEntity();
    }
  }

  /// The cached summary plus the deltas of everything still queued offline, so
  /// the overview reflects an offline transaction immediately. Returns `null`
  /// while nothing is known yet, letting the caller fall back to the profile.
  Future<TransactionSummary?> _readSummary() async {
    final userId = _userId;
    if (userId == null) return null;

    final cached = await _localSource.readSummary(userId);
    final pending = await _localSource.readPending(userId);
    final pendingDeletes = await _localSource.readPendingDeletes(userId);
    if (cached == null && pending.isEmpty && pendingDeletes.isEmpty) {
      return null;
    }

    var balance = cached?.balance ?? 0;
    var income = cached?.totalIncome ?? 0;
    var expense = cached?.totalExpense ?? 0;
    // Offline creates add to the cached (server) totals…
    for (final item in pending) {
      if (item.type == TransactionType.income.name) {
        balance += item.amount;
        income += item.amount;
      } else {
        balance -= item.amount;
        expense += item.amount;
      }
    }
    // …while offline deletions subtract from them, so the balance tracks the
    // list even before the queued `DELETE` reaches the backend.
    for (final item in pendingDeletes) {
      if (item.type == TransactionType.income.name) {
        balance -= item.amount;
        income -= item.amount;
      } else {
        balance += item.amount;
        expense -= item.amount;
      }
    }
    return TransactionSummary(
      balance: balance,
      totalIncome: income,
      totalExpense: expense,
    );
  }

  /// Replays every locally queued deletion (`pending_delete = 1`) on the
  /// backend. A row is dropped from SQLite once the server confirms with
  /// `200`/`204`, or with `404` because it is already gone. Returns `true` when
  /// at least one row was removed so the caller can refresh the summary.
  Future<bool> _flushPendingDeletes(String userId) async {
    final pending = await _localSource.readPendingDeletes(userId);
    if (pending.isEmpty) return false;

    var removedAny = false;
    for (final item in pending) {
      try {
        await _remoteSource.deleteTransaction(item.id);
        await _localSource.deleteTransaction(item.id);
        removedAny = true;
      } on DataFailure catch (failure) {
        // Still offline: keep the rest of the queue for the next attempt.
        if (failure.isOffline) break;
        if (failure.statusCode == 404) {
          // Already gone on the server — the local row can go too.
          await _localSource.deleteTransaction(item.id);
          removedAny = true;
          continue;
        }
        // The backend rejected the delete (auth, validation, server error);
        // leave it queued and carry on with the rest.
      }
    }
    return removedAny;
  }

  Future<void> _reload(String userId) async {
    await syncPendingTransactions();
    try {
      final remote = await _remoteSource.fetchTransactions();
      await _localSource.replaceRemoteTransactions(
        userId,
        _withUser(remote, userId),
      );
    } on DataFailure {
      // Offline: the cached list already covers the UI.
    }
    await _refreshSummary(userId);
  }

  Future<void> _refreshSummary(String userId) async {
    try {
      final summary = await _remoteSource.fetchSummary();
      await _localSource.saveSummary(userId, summary);
    } on DataFailure {
      // Offline: keep the cached summary.
    }
  }

  /// Emits the cached value as soon as a listener attaches, re-emits on every
  /// local change, and kicks off a sync + backend refresh in the background.
  Stream<T> _watch<T>(
    Future<T> Function() read, {
    required Future<void> Function(String userId) refresh,
  }) {
    final controller = StreamController<T>();
    StreamSubscription<void>? changes;
    var closed = false;

    Future<void> emit() async {
      if (closed) return;
      try {
        final value = await read();
        if (!closed) controller.add(value);
      } catch (error, stackTrace) {
        if (!closed) controller.addError(error, stackTrace);
      }
    }

    controller.onListen = () async {
      await _restore();
      await _localSource.init();
      await emit();
      changes = _localSource.changes.listen((_) => unawaited(emit()));
      final userId = _userId;
      if (userId != null) unawaited(_syncThenRefresh(userId, refresh));
    };

    controller.onCancel = () async {
      closed = true;
      await changes?.cancel();
      changes = null;
    };

    return controller.stream;
  }

  Future<void> _restore() => _storage.restore();

  /// Pushes the offline queue first, then reloads, so a reconnecting device
  /// uploads its queued writes before pulling the fresh state back.
  Future<void> _syncThenRefresh(
    String userId,
    Future<void> Function(String userId) refresh,
  ) async {
    await syncPendingTransactions();
    await refresh(userId);
  }

  String _requireUserId() {
    final userId = _userId;
    if (userId == null) throw const DataFailure('You must be signed in.');
    return userId;
  }

  List<TransactionModel> _withUser(
    List<TransactionModel> items,
    String userId,
  ) {
    return items
        .map((item) => item.userId.isEmpty ? item.copyWith(userId: userId) : item)
        .toList(growable: false);
  }

  TransactionType _typeOf(String value) {
    return value == TransactionType.income.name
        ? TransactionType.income
        : TransactionType.expense;
  }

  String? _trimmed(String? value) {
    final trimmed = value?.trim();
    return (trimmed == null || trimmed.isEmpty) ? null : trimmed;
  }

  String _newLocalId() {
    return 'local-${DateTime.now().microsecondsSinceEpoch}-${_localIdSeed++}';
  }

  /// True for the temporary ids minted locally for transactions the backend
  /// never acknowledged (`local-<micros>-<seed>`).
  bool _isLocalId(String id) => id.startsWith('local-');
}