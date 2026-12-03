import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';
import 'package:mobile_scanner/mobile_scanner.dart'; // تمت الإضافة لميزة الباركود

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (!kIsWeb && defaultTargetPlatform == TargetPlatform.windows) {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  }
  await StoreDatabase.instance.initialize();
  runApp(const SmartStore());
}

class StoreDatabase {
  StoreDatabase._();
  static final StoreDatabase instance = StoreDatabase._();

  Database? _db;

  Future<Database> get database async {
    if (_db != null) return _db!;
    final directory = await getDatabasesPath();
    await Directory(directory).create(recursive: true);
    // Keep the original database filename/location so existing Android data remains accessible.
    final dbPath = p.join(directory, 'smart_store.db');

    _db = await openDatabase(
      dbPath,
      version: 1,
      onCreate: (db, version) async {
        await db.execute(
          'CREATE TABLE products (id TEXT PRIMARY KEY, data TEXT NOT NULL)',
        );
        await db.execute(
          'CREATE TABLE invoices (id TEXT PRIMARY KEY, data TEXT NOT NULL)',
        );
        await db.execute(
          'CREATE TABLE customers (id TEXT PRIMARY KEY, data TEXT NOT NULL)',
        );
        await db.execute(
          'CREATE TABLE expenses (id TEXT PRIMARY KEY, data TEXT NOT NULL)',
        );
        await db.execute(
          'CREATE TABLE settings (key TEXT PRIMARY KEY, value TEXT NOT NULL)',
        );
      },
    );
    await _db!.execute(
      'CREATE TABLE IF NOT EXISTS expenses (id TEXT PRIMARY KEY, data TEXT NOT NULL)',
    );
    return _db!;
  }

  List<Map<String, dynamic>> _readLegacy(SharedPreferences prefs, String key) {
    final raw = prefs.getString(key);
    if (raw == null || raw.isEmpty) return [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return [];
      return decoded
          .whereType<Map>()
          .map((item) => Map<String, dynamic>.from(item))
          .toList();
    } catch (_) {
      throw FormatException('تعذر قراءة بيانات $key القديمة');
    }
  }

  Future<void> initialize() async {
    final db = await database;
    final prefs = await SharedPreferences.getInstance();

    final marker = await db.query(
      'settings',
      columns: ['value'],
      where: 'key = ?',
      whereArgs: ['migration_v1'],
      limit: 1,
    );
    if (marker.isNotEmpty) return;

    final existingProducts = await db.rawQuery('SELECT COUNT(*) AS count FROM products');
    final existingInvoices = await db.rawQuery('SELECT COUNT(*) AS count FROM invoices');
    final existingCustomers = await db.rawQuery('SELECT COUNT(*) AS count FROM customers');

    final hasDatabaseData =
        ((existingProducts.first['count'] as int?) ?? 0) > 0 ||
        ((existingInvoices.first['count'] as int?) ?? 0) > 0 ||
        ((existingCustomers.first['count'] as int?) ?? 0) > 0;

    if (hasDatabaseData) {
      await db.insert(
        'settings',
        {'key': 'migration_v1', 'value': 'completed'},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      return;
    }

    final oldProducts = _readLegacy(prefs, 'products');
    final oldInvoices = _readLegacy(prefs, 'invoices');
    final oldCustomers = _readLegacy(prefs, 'customers');
    final oldExpenses = _readLegacy(prefs, 'expenses');

    await db.transaction((txn) async {
      Future<void> importRows(String table, List<Map<String, dynamic>> items, String prefix) async {
        for (var i = 0; i < items.length; i++) {
          final item = Map<String, dynamic>.from(items[i]);
          final currentId = item['id']?.toString();
          final id = currentId != null && currentId.isNotEmpty
              ? currentId
              : '${prefix}_${i}_${DateTime.now().microsecondsSinceEpoch}';
          item['id'] = id;
          await txn.insert(
            table,
            {'id': id, 'data': jsonEncode(item)},
            conflictAlgorithm: ConflictAlgorithm.ignore,
          );
        }
      }

      await importRows('products', oldProducts, 'product');
      await importRows('invoices', oldInvoices, 'invoice');
      await importRows('customers', oldCustomers, 'customer');
      await importRows('expenses', oldExpenses, 'expense');

      await txn.insert(
        'settings',
        {'key': 'migration_v1', 'value': 'completed'},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    });
  }

  Future<List<Map<String, dynamic>>> readList(String table) async {
    if (!['products', 'invoices', 'customers', 'expenses'].contains(table)) {
      throw ArgumentError('اسم جدول غير صالح');
    }
    final db = await database;
    final rows = await db.query(table, orderBy: 'rowid ASC');
    return rows.map((row) {
      final decoded = jsonDecode(row['data'] as String);
      return Map<String, dynamic>.from(decoded as Map);
    }).toList();
  }

  Future<void> _upsertRows(
    Transaction txn,
    String table,
    List<Map<String, dynamic>> items,
  ) async {
    final ids = <String>[];
    for (var i = 0; i < items.length; i++) {
      final item = items[i];
      final currentId = item['id']?.toString();
      final id = currentId != null && currentId.isNotEmpty
          ? currentId
          : '${table}_${DateTime.now().microsecondsSinceEpoch}_$i';
      item['id'] = id;
      ids.add(id);
      await txn.insert(
        table,
        {'id': id, 'data': jsonEncode(item)},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
    if (ids.isEmpty) {
      await txn.delete(table);
    } else {
      final placeholders = List.filled(ids.length, '?').join(',');
      await txn.rawDelete(
        'DELETE FROM $table WHERE id NOT IN ($placeholders)',
        ids,
      );
    }
  }

  Future<void> saveList(String table, List<Map<String, dynamic>> items) async {
    if (!['products', 'invoices', 'customers', 'expenses'].contains(table)) {
      throw ArgumentError('اسم جدول غير صالح');
    }
    final db = await database;
    await db.transaction((txn) async => _upsertRows(txn, table, items));
  }

  Future<void> saveSale(
    List<Map<String, dynamic>> products,
    List<Map<String, dynamic>> invoices,
  ) async {
    final db = await database;
    await db.transaction((txn) async {
      await _upsertRows(txn, 'products', products);
      await _upsertRows(txn, 'invoices', invoices);
    });
  }

  Future<Directory> _backupDirectory() async {
    final support = await getApplicationSupportDirectory();
    final directory = Directory(p.join(support.path, 'backups'));
    if (!await directory.exists()) await directory.create(recursive: true);
    return directory;
  }

  Future<File> createBackup() async {
    final db = await database;
    await db.rawQuery('PRAGMA wal_checkpoint(FULL)');
    final databaseDirectory = await getDatabasesPath();
    final source = File(p.join(databaseDirectory, 'smart_store.db'));
    if (!await source.exists()) throw StateError('ملف قاعدة البيانات غير موجود');
    final backupDir = await _backupDirectory();
    final stamp = DateTime.now().toIso8601String().replaceAll(':', '-');
    return source.copy(p.join(backupDir.path, 'rifad_$stamp.db'));
  }

  Future<File?> restoreLatestBackup() async {
    final backupDir = await _backupDirectory();
    final candidates = await backupDir
        .list()
        .where((entity) => entity is File && entity.path.toLowerCase().endsWith('.db') && !p.basename(entity.path).startsWith('before_restore_'))
        .cast<File>()
        .toList();
    if (candidates.isEmpty) return null;
    candidates.sort((a, b) => b.lastModifiedSync().compareTo(a.lastModifiedSync()));
    final selected = candidates.first;
    final databaseDirectory = await getDatabasesPath();
    final destination = File(p.join(databaseDirectory, 'smart_store.db'));
    final db = await database;
    await db.rawQuery('PRAGMA wal_checkpoint(FULL)');
    // Keep a safety copy of the current database before replacing it.
    if (await destination.exists()) {
      final stamp = DateTime.now().toIso8601String().replaceAll(':', '-');
      await destination.copy(p.join(backupDir.path, 'before_restore_$stamp.db'));
    }
    await db.close();
    _db = null;
    await selected.copy(destination.path);
    await database;
    return selected;
  }

}

class SmartStore extends StatefulWidget {
  const SmartStore({super.key});

  @override
  State<SmartStore> createState() => _SmartStoreState();
}

class _SmartStoreState extends State<SmartStore> {
  bool dark = true;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'إحصاء تاجر',
      theme: ThemeData(
        brightness: dark ? Brightness.dark : Brightness.light,
        colorSchemeSeed: const Color(0xFF00BFA5),
        useMaterial3: true,
        fontFamily: 'Roboto',
      ),
      home: StoreHome(
        dark: dark,
        onThemeChanged: () => setState(() => dark = !dark),
      ),
    );
  }
}

class StoreHome extends StatefulWidget {
  final bool dark;
  final VoidCallback onThemeChanged;

  const StoreHome({
    super.key,
    required this.dark,
    required this.onThemeChanged,
  });

  @override
  State<StoreHome> createState() => _StoreHomeState();
}

class _StoreHomeState extends State<StoreHome> {
  List<Map<String, dynamic>> products = [];
  List<Map<String, dynamic>> invoices = [];
  List<Map<String, dynamic>> customers = [];
  List<Map<String, dynamic>> expenses = [];
  bool loading = true;

  @override
  void initState() {
    super.initState();
    loadData();
  }

  Future<void> loadData() async {
    try {
      products = await StoreDatabase.instance.readList('products');
      invoices = await StoreDatabase.instance.readList('invoices');
      customers = await StoreDatabase.instance.readList('customers');
      expenses = await StoreDatabase.instance.readList('expenses');
      if (mounted) setState(() => loading = false);
    } catch (e) {
      if (mounted) {
        setState(() => loading = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('تعذر تحميل البيانات: $e')),
        );
      }
    }
  }

  Future<void> saveProducts() async {
    await StoreDatabase.instance.saveList('products', products);
    if (mounted) setState(() {});
  }

  Future<void> saveSale(List<Map<String, dynamic>> updatedProducts, Map<String, dynamic> invoice) async {
    final updatedInvoices = [
      Map<String, dynamic>.from(invoice),
      ...invoices.map((e) => Map<String, dynamic>.from(e)),
    ];
    await StoreDatabase.instance.saveSale(updatedProducts, updatedInvoices);
    products = updatedProducts;
    invoices = updatedInvoices;
    if (mounted) setState(() {});
  }

  Future<void> saveCustomers(List<Map<String, dynamic>> updated) async {
    await StoreDatabase.instance.saveList('customers', updated);
    customers = updated;
    if (mounted) setState(() {});
  }

  Future<void> saveExpenses(List<Map<String, dynamic>> updated) async {
    await StoreDatabase.instance.saveList('expenses', updated);
    expenses = updated;
    if (mounted) setState(() {});
  }

  void openExpenses() {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => ExpensesPage(expenses: expenses, onSave: saveExpenses),
      ),
    );
  }

  void openReports() {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => FinancialReportsPage(
          invoices: invoices,
          expenses: expenses,
          customers: customers,
        ),
      ),
    );
  }

  double number(dynamic value) {
    if (value is num) return value.toDouble();
    return double.tryParse(value?.toString() ?? '') ?? 0;
  }

  double get totalValue => products.fold(
        0.0,
        (sum, product) => sum + number(product['price']) * number(product['quantity']),
      );

  double get totalDebts => customers.fold(
        0.0,
        (sum, customer) => sum + number(customer['balance']),
      );

  void openSales() {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => SalesPage(
          products: products,
          invoices: invoices,
          onComplete: saveSale,
        ),
      ),
    );
  }

  void openCustomers() {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => CustomersPage(customers: customers, onSave: saveCustomers),
      ),
    );
  }

  void openInventory() {
    Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => InventoryPage(products: products)),
    );
  }

  void showProductForm({int? index}) {
    final old = index == null ? null : products[index];
    final name = TextEditingController(text: old?['name'] ?? '');
    final barcode = TextEditingController(text: old?['barcode'] ?? '');
    final buy = TextEditingController(text: old?['buy']?.toString() ?? '');
    final price = TextEditingController(text: old?['price']?.toString() ?? '');
    final quantity = TextEditingController(text: old?['quantity']?.toString() ?? '');
    final expiry = TextEditingController(text: old?['expiry'] ?? '');
    final cartonSize = TextEditingController(text: (old?['cartonSize'] ?? 1).toString());
    String unit = old?['unit'] ?? 'حبة';

    showDialog(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, updateDialog) => AlertDialog(
          title: Text(index == null ? 'إضافة منتج' : 'تعديل المنتج'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                field(name, 'اسم المنتج'),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(child: field(barcode, 'الباركود')) ,
                    const SizedBox(width: 8),
                    IconButton.filledTonal(
                      tooltip: 'مسح الباركود',
                      onPressed: () async {
                        final code = await Navigator.push<String>(
                          context,
                          MaterialPageRoute(builder: (_) => const BarcodeScannerPage()),
                        );
                        if (code != null && code.trim().isNotEmpty) {
                          updateDialog(() => barcode.text = code.trim());
                        }
                      },
                      icon: const Icon(Icons.qr_code_scanner),
                    ),
                  ],
                ),
                field(buy, 'سعر الشراء', numeric: true),
                field(price, 'سعر البيع', numeric: true),
                field(quantity, 'الكمية', numeric: true),
                field(expiry, 'تاريخ الانتهاء (YYYY-MM-DD)'),
                field(cartonSize, 'عدد الحبات في الكرتون', numeric: true),
                const SizedBox(height: 12),
                DropdownButtonFormField<String>(
                  value: unit,
                  decoration: const InputDecoration(
                    labelText: 'وحدة المخزون',
                    border: OutlineInputBorder(),
                  ),
                  items: ['حبة', 'كرتون', 'كيلو', 'لتر']
                      .map((u) => DropdownMenuItem(value: u, child: Text(u)))
                      .toList(),
                  onChanged: (value) {
                    if (value != null) updateDialog(() => unit = value);
                  },
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('إلغاء'),
            ),
            FilledButton(
              onPressed: () async {
                final q = double.tryParse(quantity.text);
                final b = double.tryParse(buy.text);
                final s = double.tryParse(price.text);
                final c = double.tryParse(cartonSize.text);

                if (name.text.trim().isEmpty || q == null || b == null || s == null || c == null || q < 0 || b < 0 || s < 0 || c < 1) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('تأكد من إدخال البيانات بشكل صحيح')),
                  );
                  return;
                }

                final enteredBarcode = barcode.text.trim();
                if (enteredBarcode.isNotEmpty && products.asMap().entries.any((entry) => entry.key != index && entry.value['barcode']?.toString().trim() == enteredBarcode)) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('هذا الباركود مسجل لمنتج آخر')),
                  );
                  return;
                }

                final product = old == null ? <String, dynamic>{} : Map<String, dynamic>.from(old);
                product.addAll({
                  if (old?['id'] != null) 'id': old!['id'],
                  'name': name.text.trim(),
                  'barcode': barcode.text.trim(),
                  'buy': b,
                  'price': s,
                  'quantity': q,
                  'unit': unit,
                  'expiry': expiry.text.trim(),
                  'cartonSize': c,
                });

                if (index == null) {
                  products.add(product);
                } else {
                  products[index] = product;
                }
                await saveProducts();
                if (dialogContext.mounted) Navigator.pop(dialogContext);
              },
              child: const Text('حفظ'),
            ),
          ],
        ),
      ),
    );
  }

  Widget field(TextEditingController controller, String label, {bool numeric = false}) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: TextField(
        controller: controller,
        keyboardType: numeric ? const TextInputType.numberWithOptions(decimal: true) : TextInputType.text,
        decoration: InputDecoration(
          labelText: label,
          border: const OutlineInputBorder(),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('إحصاء تاجر', style: TextStyle(fontWeight: FontWeight.bold)),
          actions: [
            IconButton(tooltip: 'المبيعات', onPressed: openSales, icon: const Icon(Icons.receipt_long)),
            IconButton(tooltip: 'العملاء', onPressed: openCustomers, icon: const Icon(Icons.people_alt)),
            IconButton(tooltip: 'المصروفات', onPressed: openExpenses, icon: const Icon(Icons.account_balance_wallet)),
            IconButton(tooltip: 'التقارير', onPressed: openReports, icon: const Icon(Icons.analytics)),
            IconButton(tooltip: 'المخزون', onPressed: openInventory, icon: const Icon(Icons.inventory_2)),
            PopupMenuButton<String>(
              tooltip: 'حماية البيانات',
              onSelected: (value) async {
                try {
                  if (value == 'backup') {
                    final file = await StoreDatabase.instance.createBackup();
                    if (mounted) ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(content: Text('تم إنشاء نسخة احتياطية: ${p.basename(file.path)}')),
                    );
                  } else if (value == 'restore') {
                    final confirmed = await showDialog<bool>(
                      context: context,
                      builder: (dialogContext) => AlertDialog(
                        title: const Text('استعادة نسخة احتياطية'),
                        content: const Text('سيتم استبدال البيانات الحالية بآخر نسخة احتياطية. سيتم حفظ نسخة من البيانات الحالية أولاً. هل تريد المتابعة؟'),
                        actions: [
                          TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('إلغاء')),
                          FilledButton(onPressed: () => Navigator.pop(dialogContext, true), child: const Text('استعادة')),
                        ],
                      ),
                    );
                    if (confirmed == true) {
                      final restored = await StoreDatabase.instance.restoreLatestBackup();
                      if (restored == null) {
                        if (mounted) ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('لا توجد نسخة احتياطية للاستعادة')),
                        );
                      } else {
                        await loadData();
                        if (mounted) ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('تمت استعادة آخر نسخة احتياطية')),
                        );
                      }
                    }
                  }
                } catch (e) {
                  if (mounted) ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text('تعذر تنفيذ العملية: $e')),
                  );
                }
              },
              itemBuilder: (_) => const [
                PopupMenuItem(value: 'backup', child: Text('إنشاء نسخة احتياطية')),
                PopupMenuItem(value: 'restore', child: Text('استعادة آخر نسخة')),
              ],
              icon: const Icon(Icons.shield_outlined),
            ),
            IconButton(
              onPressed: widget.onThemeChanged,
              icon: Icon(widget.dark ? Icons.light_mode : Icons.dark_mode),
            ),
          ],
        ),
        floatingActionButton: FloatingActionButton.extended(
          onPressed: () => showProductForm(),
          icon: const Icon(Icons.add),
          label: const Text('إضافة منتج'),
        ),
        body: loading
            ? const Center(child: CircularProgressIndicator())
            : RefreshIndicator(
                onRefresh: loadData,
                child: ListView(
                  padding: const EdgeInsets.all(16),
                  children: [
                    Container(
                      padding: const EdgeInsets.all(20),
                      decoration: BoxDecoration(
                        gradient: const LinearGradient(colors: [Color(0xFF00796B), Color(0xFF00BFA5)]),
                        borderRadius: BorderRadius.circular(20),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text('قيمة المخزون بسعر البيع', style: TextStyle(color: Colors.white70)),
                          const SizedBox(height: 8),
                          Text(
                            totalValue.toStringAsFixed(2),
                            style: const TextStyle(color: Colors.white, fontSize: 28, fontWeight: FontWeight.bold),
                          ),
                          const SizedBox(height: 12),
                          Text('عدد المنتجات: ${products.length}', style: const TextStyle(color: Colors.white)),
                          Text('عدد الفواتير: ${invoices.length}', style: const TextStyle(color: Colors.white)),
                          Text('ديون العملاء: ${totalDebts.toStringAsFixed(2)}', style: const TextStyle(color: Colors.white)),
                        ],
                      ),
                    ),
                    const SizedBox(height: 16),
                    SizedBox(height: 52, child: FilledButton.icon(onPressed: openSales, icon: const Icon(Icons.point_of_sale), label: const Text('المبيعات وإنشاء فاتورة'))),
                    const SizedBox(height: 10),
                    SizedBox(height: 52, child: OutlinedButton.icon(onPressed: openCustomers, icon: const Icon(Icons.people_alt), label: const Text('إدارة العملاء والديون'))),
                    const SizedBox(height: 10),
                    SizedBox(height: 52, child: OutlinedButton.icon(onPressed: openExpenses, icon: const Icon(Icons.account_balance_wallet), label: const Text('إدارة المصروفات'))),
                    const SizedBox(height: 10),
                    SizedBox(height: 52, child: OutlinedButton.icon(onPressed: openReports, icon: const Icon(Icons.analytics), label: const Text('الأرباح والتقارير المالية'))),
                    const SizedBox(height: 10),
                    SizedBox(height: 52, child: OutlinedButton.icon(onPressed: openInventory, icon: const Icon(Icons.inventory_2), label: const Text('عرض المخزون الكامل وتفاصيله'))),
                    const SizedBox(height: 24),
                    const Text('المنتجات', style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold)),
                    const SizedBox(height: 12),
                    if (products.isEmpty)
                      const Padding(
                        padding: EdgeInsets.all(35),
                        child: Column(
                          children: [
                            Icon(Icons.inventory_2_outlined, size: 55),
                            SizedBox(height: 12),
                            Text('لا توجد منتجات حتى الآن'),
                            Text('اضغط إضافة منتج للبدء'),
                          ],
                        ),
                      ),
                    ...products.asMap().entries.map((entry) {
                      final i = entry.key;
                      final product = entry.value;
                      return Card(
                        margin: const EdgeInsets.only(bottom: 10),
                        child: ListTile(
                          leading: const CircleAvatar(child: Icon(Icons.inventory_2)),
                          title: Text(product['name']?.toString() ?? '', style: const TextStyle(fontWeight: FontWeight.bold)),
                          subtitle: Text('الكمية: ${product['quantity']} ${product['unit']}\nالسعر: ${product['price']} | الباركود: ${product['barcode']}'),
                          isThreeLine: true,
                          trailing: PopupMenuButton<String>(
                            onSelected: (value) {
                              if (value == 'edit') {
                                showProductForm(index: i);
                              } else if (value == 'delete') {
                                showDialog(
                                  context: context,
                                  builder: (dialogContext) => AlertDialog(
                                    title: const Text('حذف المنتج؟'),
                                    content: const Text('هل تريد حذف هذا المنتج؟'),
                                    actions: [
                                      TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('إلغاء')),
                                      TextButton(
                                        onPressed: () async {
                                          products.removeAt(i);
                                          await saveProducts();
                                          if (dialogContext.mounted) Navigator.pop(dialogContext);
                                        },
                                        child: const Text('حذف'),
                                      ),
                                    ],
                                  ),
                                );
                              }
                            },
                            itemBuilder: (_) => const [
                              PopupMenuItem(value: 'edit', child: Text('تعديل')),
                              PopupMenuItem(value: 'delete', child: Text('حذف')),
                            ],
                          ),
                        ),
                      );
                    }),
                    const SizedBox(height: 80),
                  ],
                ),
              ),
      ),
    );
  }
}

class InventoryPage extends StatefulWidget {
  final List<Map<String, dynamic>> products;

  const InventoryPage({super.key, required this.products});

  @override
  State<InventoryPage> createState() => _InventoryPageState();
}

class _InventoryPageState extends State<InventoryPage> {
  final TextEditingController searchController = TextEditingController();
  String filter = 'الكل';

  double number(dynamic value) {
    if (value is num) return value.toDouble();
    return double.tryParse(value?.toString() ?? '') ?? 0;
  }

  DateTime? expiryDate(Map<String, dynamic> product) {
    final raw = product['expiry']?.toString().trim() ?? '';
    if (raw.isEmpty) return null;
    return DateTime.tryParse(raw);
  }

  bool isExpired(Map<String, dynamic> product) {
    final date = expiryDate(product);
    if (date == null) return false;
    final today = DateTime.now();
    return date.isBefore(DateTime(today.year, today.month, today.day));
  }

  bool isNearExpiry(Map<String, dynamic> product) {
    final date = expiryDate(product);
    if (date == null || isExpired(product)) return false;
    final today = DateTime.now();
    final days = date.difference(DateTime(today.year, today.month, today.day)).inDays;
    return days <= 30;
  }

  String status(Map<String, dynamic> product) {
    if (number(product['quantity']) <= 0) return 'نفد';
    if (isExpired(product)) return 'منتهي الصلاحية';
    if (isNearExpiry(product)) return 'قريب الانتهاء';
    if (number(product['quantity']) <= 5) return 'منخفض';
    return 'متوفر';
  }

  List<Map<String, dynamic>> get visibleProducts {
    final query = searchController.text.trim().toLowerCase();
    return widget.products.where((product) {
      final name = product['name']?.toString().toLowerCase() ?? '';
      final barcode = product['barcode']?.toString().toLowerCase() ?? '';
      final category = product['category']?.toString().toLowerCase() ?? '';
      final matchesSearch = query.isEmpty || name.contains(query) || barcode.contains(query) || category.contains(query);
      final currentStatus = status(product);
      final matchesFilter = filter == 'الكل' ||
          (filter == 'متوفر' && currentStatus == 'متوفر') ||
          (filter == 'منخفض' && currentStatus == 'منخفض') ||
          (filter == 'نفد' && currentStatus == 'نفد') ||
          (filter == 'الصلاحية' && (currentStatus == 'منتهي الصلاحية' || currentStatus == 'قريب الانتهاء'));
      return matchesSearch && matchesFilter;
    }).toList();
  }

  double get totalBuyValue => widget.products.fold<double>(
        0, (sum, product) => sum + number(product['buy']) * number(product['quantity']));

  double get totalSellValue => widget.products.fold<double>(
        0, (sum, product) => sum + number(product['price']) * number(product['quantity']));

  int get lowCount => widget.products.where((p) => status(p) == 'منخفض').length;
  int get outCount => widget.products.where((p) => status(p) == 'نفد').length;
  int get expiryCount => widget.products.where((p) => status(p) == 'منتهي الصلاحية' || status(p) == 'قريب الانتهاء').length;

  @override
  void dispose() {
    searchController.dispose();
    super.dispose();
  }

  Widget summaryCard(String title, String value, IconData icon) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Row(children: [
          CircleAvatar(child: Icon(icon)),
          const SizedBox(width: 10),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(title, style: Theme.of(context).textTheme.bodySmall),
            const SizedBox(height: 4),
            Text(value, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 17)),
          ])),
        ]),
      ),
    );
  }

  void showDetails(Map<String, dynamic> product) {
    final expiry = product['expiry']?.toString().trim() ?? '';
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) => Directionality(
        textDirection: TextDirection.rtl,
        child: SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: Wrap(runSpacing: 12, children: [
              Text(product['name']?.toString() ?? 'منتج', style: const TextStyle(fontSize: 21, fontWeight: FontWeight.bold)),
              const Divider(),
              detailRow('التصنيف', product['category']?.toString() ?? 'غير محدد'),
              detailRow('الباركود', product['barcode']?.toString() ?? 'غير مسجل'),
              detailRow('الكمية الحالية', '${product['quantity'] ?? 0} ${product['unit'] ?? ''}'),
              detailRow('سعر الشراء', '${product['buy'] ?? 0}'),
              detailRow('سعر البيع', '${product['price'] ?? 0}'),
              detailRow('قيمة الكمية بسعر الشراء', (number(product['buy']) * number(product['quantity'])).toStringAsFixed(2)),
              detailRow('قيمة الكمية بسعر البيع', (number(product['price']) * number(product['quantity'])).toStringAsFixed(2)),
              detailRow('تاريخ الانتهاء', expiry.isEmpty ? 'غير محدد' : expiry),
              detailRow('حالة المنتج', status(product)),
            ]),
          ),
        ),
      ),
    );
  }

  Widget detailRow(String label, String value) {
    return Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
      Text(label, style: const TextStyle(color: Colors.grey)),
      const SizedBox(width: 12),
      Flexible(child: Text(value, textAlign: TextAlign.end, style: const TextStyle(fontWeight: FontWeight.w600))),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final items = visibleProducts;
    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        appBar: AppBar(title: const Text('المخزون الكامل')),
        body: ListView(padding: const EdgeInsets.all(16), children: [
          GridView.count(
            crossAxisCount: 2,
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            childAspectRatio: 2.0,
            children: [
              summaryCard('عدد المنتجات', '${widget.products.length}', Icons.inventory_2),
              summaryCard('قيمة الشراء', totalBuyValue.toStringAsFixed(2), Icons.shopping_bag),
              summaryCard('قيمة البيع', totalSellValue.toStringAsFixed(2), Icons.sell),
              summaryCard('المنتجات المنخفضة', '$lowCount', Icons.trending_down),
              summaryCard('المنتجات النافدة', '$outCount', Icons.remove_shopping_cart),
              summaryCard('تنبيهات الصلاحية', '$expiryCount', Icons.event_busy),
            ],
          ),
          const SizedBox(height: 12),
          TextField(
            controller: searchController,
            onChanged: (_) => setState(() {}),
            decoration: InputDecoration(
              hintText: 'ابحث باسم المنتج أو الباركود أو التصنيف',
              prefixIcon: const Icon(Icons.search),
              suffixIcon: searchController.text.isEmpty ? null : IconButton(
                onPressed: () { searchController.clear(); setState(() {}); },
                icon: const Icon(Icons.close),
              ),
              border: const OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 10),
          Wrap(spacing: 8, runSpacing: 8, children: ['الكل', 'متوفر', 'منخفض', 'نفد', 'الصلاحية']
              .map((item) => ChoiceChip(
                    label: Text(item),
                    selected: filter == item,
                    onSelected: (_) => setState(() => filter = item),
                  )).toList()),
          const SizedBox(height: 12),
          Text('المنتجات (${items.length})', style: const TextStyle(fontSize: 19, fontWeight: FontWeight.bold)),
          const SizedBox(height: 8),
          if (items.isEmpty)
            const Card(child: Padding(
              padding: EdgeInsets.all(24),
              child: Center(child: Text('لا توجد منتجات مطابقة للبحث أو التصفية')),
            )),
          ...items.map((product) {
            final currentStatus = status(product);
            final color = currentStatus == 'نفد' || currentStatus == 'منتهي الصلاحية'
                ? Colors.red
                : currentStatus == 'منخفض' || currentStatus == 'قريب الانتهاء'
                    ? Colors.orange
                    : Colors.green;
            return Card(
              margin: const EdgeInsets.only(bottom: 10),
              child: ListTile(
                onTap: () => showDetails(product),
                leading: const CircleAvatar(child: Icon(Icons.inventory_2_outlined)),
                title: Text(product['name']?.toString() ?? '', style: const TextStyle(fontWeight: FontWeight.bold)),
                subtitle: Text(
                  'الكمية: ${product['quantity'] ?? 0} ${product['unit'] ?? ''}\n'
                  'شراء: ${product['buy'] ?? 0} | بيع: ${product['price'] ?? 0}\n'
                  'الصلاحية: ${(product['expiry']?.toString().isNotEmpty ?? false) ? product['expiry'] : 'غير محددة'}',
                ),
                isThreeLine: true,
                trailing: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                  Icon(Icons.circle, color: color, size: 12),
                  const SizedBox(height: 4),
                  Text(currentStatus, style: TextStyle(color: color, fontSize: 11)),
                  const Icon(Icons.chevron_left, size: 18),
                ]),
              ),
            );
          }),
          const SizedBox(height: 24),
        ]),
      ),
    );
  }
}

// ============================================================
// صفحة الماسح الضوئي للباركود (تمت الإضافة)
// ============================================================
class BarcodeScannerPage extends StatefulWidget {
  const BarcodeScannerPage({super.key});

  @override
  State<BarcodeScannerPage> createState() => _BarcodeScannerPageState();
}

class _BarcodeScannerPageState extends State<BarcodeScannerPage> {
  MobileScannerController? controller;
  final TextEditingController usbController = TextEditingController();
  bool _isScanned = false;

  bool get _isWindows => !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;

  @override
  void initState() {
    super.initState();
    if (!_isWindows) controller = MobileScannerController();
  }

  void _returnCode(String value) {
    final code = value.trim();
    if (_isScanned || code.isEmpty) return;
    _isScanned = true;
    Navigator.of(context).pop(code);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('مسح الباركود')),
      body: _isWindows
          ? Padding(
              padding: const EdgeInsets.all(20),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const Icon(Icons.usb, size: 72),
                  const SizedBox(height: 18),
                  const Text(
                    'وصّل قارئ الباركود USB ثم امسح الرمز.\nسيُدخل القارئ الرقم تلقائياً مثل لوحة المفاتيح.',
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 17),
                  ),
                  const SizedBox(height: 22),
                  TextField(
                    controller: usbController,
                    autofocus: true,
                    onSubmitted: _returnCode,
                    decoration: const InputDecoration(
                      labelText: 'الباركود المستلم من القارئ',
                      hintText: 'وجّه القارئ إلى الباركود واضغط زر المسح',
                      prefixIcon: Icon(Icons.qr_code_scanner),
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 12),
                  FilledButton.icon(
                    onPressed: () => _returnCode(usbController.text),
                    icon: const Icon(Icons.check),
                    label: const Text('اعتماد الباركود'),
                  ),
                  const SizedBox(height: 8),
                  const Text('ملاحظة: يجب أن يكون القارئ مضبوطاً لإرسال Enter بعد قراءة الرمز.'),
                ],
              ),
            )
          : MobileScanner(
              controller: controller!,
              errorBuilder: (context, error) {
                final details = error.errorDetails;
                return ColoredBox(
                  color: Colors.black,
                  child: SizedBox.expand(
                    child: Center(
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.all(24),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(
                              Icons.camera_alt_outlined,
                              color: Colors.white,
                              size: 52,
                            ),
                            const SizedBox(height: 16),
                            const Text(
                              'تعذّر تشغيل الكاميرا',
                              style: TextStyle(
                                color: Colors.white,
                                fontSize: 20,
                                fontWeight: FontWeight.bold,
                              ),
                              textAlign: TextAlign.center,
                            ),
                            const SizedBox(height: 14),
                            Text(
                              'رمز الخطأ: ${error.errorCode.name}',
                              style: const TextStyle(
                                color: Colors.orangeAccent,
                                fontWeight: FontWeight.bold,
                              ),
                              textAlign: TextAlign.center,
                            ),
                            const SizedBox(height: 8),
                            Text(
                              error.errorCode.message,
                              style: const TextStyle(color: Colors.white),
                              textAlign: TextAlign.center,
                            ),
                            if (details?.code != null) ...[
                              const SizedBox(height: 8),
                              Text(
                                'رمز النظام: ${details!.code}',
                                style: const TextStyle(color: Colors.white70),
                                textAlign: TextAlign.center,
                              ),
                            ],
                            if (details?.message != null) ...[
                              const SizedBox(height: 8),
                              Text(
                                'رسالة النظام: ${details!.message}',
                                style: const TextStyle(color: Colors.white70),
                                textAlign: TextAlign.center,
                              ),
                            ],
                            if (details?.details != null) ...[
                              const SizedBox(height: 8),
                              Text(
                                'تفاصيل إضافية: ${details!.details}',
                                style: const TextStyle(color: Colors.white54),
                                textAlign: TextAlign.center,
                              ),
                            ],
                            const SizedBox(height: 18),
                            const Text(
                              'التقط صورة لهذه الرسالة وأرسلها لفحص سبب المشكلة.',
                              style: TextStyle(color: Colors.white70),
                              textAlign: TextAlign.center,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                );
              },
              onDetect: (capture) {
                if (_isScanned) return;
                for (final barcode in capture.barcodes) {
                  final value = barcode.rawValue;
                  if (value != null && value.trim().isNotEmpty) {
                    _returnCode(value);
                    break;
                  }
                }
              },
            ),
    );
  }

  @override
  void dispose() {
    controller?.dispose();
    usbController.dispose();
    super.dispose();
  }
}

// ============================================================
// صفحة المبيعات (تم تصحيح الحسابات وإضافة ميزة الكاميرا)
// ============================================================
class SalesPage extends StatefulWidget {
  final List<Map<String, dynamic>> products;
  final List<Map<String, dynamic>> invoices;
  final Future<void> Function(List<Map<String, dynamic>>, Map<String, dynamic>) onComplete;

  const SalesPage({
    super.key,
    required this.products,
    required this.invoices,
    required this.onComplete,
  });

  @override
  State<SalesPage> createState() => _SalesPageState();
}

class _SalesPageState extends State<SalesPage> {
  late List<Map<String, dynamic>> stock;
  late List<Map<String, dynamic>> invoiceList;
  final List<Map<String, dynamic>> cart = [];
  int? selectedProduct;
  String selectedUnit = '';
  final quantityController = TextEditingController(text: '1');
  bool saving = false;

  @override
  void initState() {
    super.initState();
    stock = widget.products.map((e) => Map<String, dynamic>.from(e)).toList();
    invoiceList = widget.invoices.map((e) => Map<String, dynamic>.from(e)).toList();
    if (stock.isNotEmpty) {
      selectedProduct = 0;
      selectedUnit = unitsFor(0).first;
    }
  }

  @override
  void dispose() {
    quantityController.dispose();
    super.dispose();
  }

  double number(dynamic value) {
    if (value is num) return value.toDouble();
    return double.tryParse(value?.toString() ?? '') ?? 0;
  }

  double get cartTotal => cart.fold(0.0, (sum, item) => sum + number(item['total']));
  double get invoiceTotal => invoiceList.fold(0.0, (sum, invoice) => sum + number(invoice['total']));

  // خيارات البيع: الحبة والكرتون متاحتان لمنتجات الحبة/الكرتون فقط.
  // لا نعرض تحويل الكرتون للكيلو أو اللتر.
  List<String> unitsFor(int index) {
    final product = stock[index];
    final storageUnit = product['unit']?.toString() ?? 'حبة';
    final carton = number(product['cartonSize'] ?? 1);

    if ((storageUnit == 'حبة' || storageUnit == 'كرتون') && carton > 1) {
      return ['حبة', 'كرتون'];
    }

    return [storageUnit];
  }

  // الكمية والأسعار محفوظة بوحدة المخزون؛ نحول وحدة البيع إليها.
  double getUnitMultiplier(Map<String, dynamic> product, String saleUnit) {
    final storageUnit = product['unit']?.toString() ?? 'حبة';
    final carton = number(product['cartonSize'] ?? 1);

    if (saleUnit == storageUnit) return 1.0;
    if (carton <= 0) return 1.0;

    if (storageUnit == 'حبة' && saleUnit == 'كرتون') {
      return carton;
    }
    if (storageUnit == 'كرتون' && saleUnit == 'حبة') {
      return 1.0 / carton;
    }

    return 1.0;
  }

  double reservedQuantity(int index) {
    return cart.where((item) => item['productIndex'] == index).fold(0.0, (sum, item) => sum + number(item['baseNeeded']));
  }

  // دالة مسح الباركود
  Future<void> _scanBarcode() async {
    final scannedCode = await Navigator.push<String>(
      context,
      MaterialPageRoute(builder: (_) => const BarcodeScannerPage()),
    );

    if (scannedCode != null) {
      final index = stock.indexWhere((p) => p['barcode']?.toString().trim() == scannedCode.trim());
      if (index != -1) {
        setState(() {
          selectedProduct = index;
          selectedUnit = unitsFor(index).first;
        });
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('تم العثور على المنتج: ${stock[index]['name']}')),
        );
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('المنتج غير موجود في المخزون!')),
        );
      }
    }
  }

  void addToCart() {
    if (selectedProduct == null || stock.isEmpty) return;
    final index = selectedProduct!;
    final product = stock[index];
    final qty = double.tryParse(quantityController.text);

    if (qty == null || qty <= 0) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('أدخل كمية صحيحة')));
      return;
    }

    final validUnits = unitsFor(index);
    if (!validUnits.contains(selectedUnit)) {
      setState(() => selectedUnit = validUnits.first);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('تم تصحيح وحدة البيع لهذا المنتج، أعد إضافة الصنف')),
      );
      return;
    }

    final multiplier = getUnitMultiplier(product, selectedUnit);
    final needed = qty * multiplier; // الكمية المخصومة من المخزون الأساسي
    final available = number(product['quantity']) - reservedQuantity(index);

    if (needed > available) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('الكمية المطلوبة أكبر من المخزون المتاح')));
      return;
    }

    final unitPrice = number(product['price']) * multiplier;
    final unitCost = number(product['buy']) * multiplier;
    final costTotal = unitCost * qty;
    final totalPrice = unitPrice * qty;

    setState(() {
      cart.add({
        'productIndex': index,
        'name': product['name'],
        'quantity': qty,
        'unit': selectedUnit,
        'unitPrice': unitPrice,
        'total': totalPrice,
        'costUnitPrice': unitCost,
        'costTotal': costTotal,
        'baseNeeded': needed,
      });
      quantityController.text = '1';
    });
  }

  Future<void> completeSale() async {
    if (cart.isEmpty || saving) return;

    final updated = stock.map((e) => Map<String, dynamic>.from(e)).toList();
    for (final item in cart) {
      final index = item['productIndex'] as int;
      final needed = number(item['baseNeeded']);
      final available = number(updated[index]['quantity']);
      if (needed > available) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('المخزون غير كافٍ لإتمام هذه الفاتورة')));
        return;
      }
      updated[index]['quantity'] = available - needed;
    }

    final invoice = <String, dynamic>{
      'id': DateTime.now().microsecondsSinceEpoch.toString(),
      'date': DateTime.now().toIso8601String(),
      'items': cart.map((e) {
        final item = Map<String, dynamic>.from(e);
        item.remove('productIndex');
        item.remove('baseNeeded');
        return item;
      }).toList(),
      'total': cartTotal,
      'costTotal': cart.fold(0.0, (sum, item) => sum + number(item['costTotal'])),
    };

    setState(() => saving = true);
    try {
      await widget.onComplete(updated, invoice);
      if (!mounted) return;
      setState(() {
        stock = updated;
        invoiceList.insert(0, invoice);
        cart.clear();
      });
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('تم حفظ الفاتورة بنجاح')));
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('تعذر حفظ الفاتورة')));
      }
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  String formatDate(dynamic value) {
    final date = DateTime.tryParse(value?.toString() ?? '');
    if (date == null) return '';
    return '${date.year}/${date.month}/${date.day} ${date.hour}:${date.minute.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        appBar: AppBar(title: const Text('المبيعات والفواتير')),
        body: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('إنشاء فاتورة جديدة', style: TextStyle(fontSize: 19, fontWeight: FontWeight.bold)),
                    const SizedBox(height: 16),
                    if (stock.isEmpty)
                      const Text('أضف منتجات أولاً لتتمكن من البيع')
                    else ...[
                      Row(
                        children: [
                          Expanded(
                            child: DropdownButtonFormField<int>(
                              value: selectedProduct,
                              isExpanded: true,
                              decoration: const InputDecoration(
                                labelText: 'اختر المنتج',
                                border: OutlineInputBorder(),
                              ),
                              items: stock.asMap().entries.map((entry) {
                                final product = entry.value;
                                return DropdownMenuItem(
                                  value: entry.key,
                                  child: Text('${product['name']} - المتوفر: ${product['quantity']} ${product['unit']}', overflow: TextOverflow.ellipsis),
                                );
                              }).toList(),
                              onChanged: (value) {
                                if (value == null) return;
                                setState(() {
                                  selectedProduct = value;
                                  selectedUnit = unitsFor(value).first;
                                });
                              },
                            ),
                          ),
                          const SizedBox(width: 8),
                          // زر الكاميرا لمسح الباركود
                          Container(
                            height: 55,
                            width: 55,
                            decoration: BoxDecoration(
                              color: Theme.of(context).colorScheme.primaryContainer,
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: IconButton(
                              icon: const Icon(Icons.qr_code_scanner),
                              tooltip: 'مسح الباركود',
                              onPressed: _scanBarcode,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      if (selectedProduct != null)
                        DropdownButtonFormField<String>(
                          value: selectedUnit,
                          decoration: const InputDecoration(
                            labelText: 'وحدة البيع',
                            border: OutlineInputBorder(),
                          ),
                          items: unitsFor(selectedProduct!).map((unit) => DropdownMenuItem(value: unit, child: Text(unit))).toList(),
                          onChanged: (value) {
                            if (value != null) setState(() => selectedUnit = value);
                          },
                        ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: quantityController,
                        keyboardType: const TextInputType.numberWithOptions(decimal: true),
                        decoration: const InputDecoration(labelText: 'الكمية المطلوبة', border: OutlineInputBorder()),
                      ),
                      const SizedBox(height: 12),
                      SizedBox(
                        width: double.infinity,
                        child: OutlinedButton.icon(
                          onPressed: addToCart,
                          icon: const Icon(Icons.add_shopping_cart),
                          label: const Text('إضافة إلى الفاتورة'),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            const SizedBox(height: 16),
            const Text('محتويات الفاتورة', style: TextStyle(fontSize: 19, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            if (cart.isEmpty)
              const Card(child: Padding(padding: EdgeInsets.all(20), child: Center(child: Text('لم تتم إضافة منتجات بعد')))),
            ...cart.asMap().entries.map((entry) {
              final i = entry.key;
              final item = entry.value;
              return Card(
                child: ListTile(
                  title: Text(item['name'].toString()),
                  subtitle: Text('${item['quantity']} ${item['unit']} × ${number(item['unitPrice']).toStringAsFixed(2)}'),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(number(item['total']).toStringAsFixed(2), style: const TextStyle(fontWeight: FontWeight.bold)),
                      IconButton(
                        onPressed: () => setState(() => cart.removeAt(i)),
                        icon: const Icon(Icons.delete_outline),
                      ),
                    ],
                  ),
                ),
              );
            }),
            const SizedBox(height: 12),
            Card(
              color: Theme.of(context).colorScheme.primaryContainer,
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Text('الإجمالي', style: TextStyle(fontWeight: FontWeight.bold)),
                        Text(cartTotal.toStringAsFixed(2), style: const TextStyle(fontSize: 23, fontWeight: FontWeight.bold)),
                      ],
                    ),
                    const SizedBox(height: 12),
                    SizedBox(
                      width: double.infinity,
                      child: FilledButton.icon(
                        onPressed: cart.isEmpty || saving ? null : completeSale,
                        icon: saving ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.check_circle),
                        label: Text(saving ? 'جارٍ الحفظ...' : 'تأكيد البيع وحفظ الفاتورة'),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 28),
            const Text('سجل الفواتير السابقة', style: TextStyle(fontSize: 19, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            if (invoiceList.isEmpty)
              const Card(child: Padding(padding: EdgeInsets.all(20), child: Center(child: Text('لا توجد فواتير حتى الآن')))),
            ...invoiceList.map((invoice) {
              final items = (invoice['items'] as List?) ?? [];
              return Card(
                child: ExpansionTile(
                  title: Text('فاتورة رقم ${invoice['id']}', maxLines: 1, overflow: TextOverflow.ellipsis),
                  subtitle: Text('${formatDate(invoice['date'])} | الإجمالي: ${number(invoice['total']).toStringAsFixed(2)}'),
                  children: items.map<Widget>((raw) {
                    final item = Map<String, dynamic>.from(raw as Map);
                    return ListTile(
                      dense: true,
                      title: Text(item['name'].toString()),
                      subtitle: Text('${item['quantity']} ${item['unit']}'),
                      trailing: Text(number(item['total']).toStringAsFixed(2)),
                    );
                  }).toList(),
                ),
              );
            }),
            const SizedBox(height: 12),
            Text('إجمالي قيمة الفواتير: ${invoiceTotal.toStringAsFixed(2)}', style: const TextStyle(fontWeight: FontWeight.bold)),
          ],
        ),
      ),
    );
  }
}

class CustomersPage extends StatefulWidget {
  final List<Map<String, dynamic>> customers;
  final Future<void> Function(List<Map<String, dynamic>>) onSave;

  const CustomersPage({super.key, required this.customers, required this.onSave});

  @override
  State<CustomersPage> createState() => _CustomersPageState();
}

class _CustomersPageState extends State<CustomersPage> {
  late List<Map<String, dynamic>> customers;
  bool saving = false;

  @override
  void initState() {
    super.initState();
    customers = widget.customers.map((customer) {
      final copy = Map<String, dynamic>.from(customer);
      copy['balance'] = (copy['balance'] as num?)?.toDouble() ?? 0.0;
      copy['history'] = List<Map<String, dynamic>>.from((copy['history'] as List? ?? []).map((entry) => Map<String, dynamic>.from(entry)));
      return copy;
    }).toList();
  }

  double balance(Map<String, dynamic> customer) => (customer['balance'] as num?)?.toDouble() ?? 0;

  Future<void> save() async {
    if (saving) return;
    setState(() => saving = true);
    try {
      await widget.onSave(customers);
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('تعذر حفظ بيانات العميل: $e')));
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  void customerForm({int? index}) {
    final old = index == null ? null : customers[index];
    final name = TextEditingController(text: old?['name'] ?? '');
    final phone = TextEditingController(text: old?['phone'] ?? '');

    showDialog(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(index == null ? 'إضافة عميل' : 'تعديل العميل'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(controller: name, decoration: const InputDecoration(labelText: 'اسم العميل', border: OutlineInputBorder())),
            const SizedBox(height: 12),
            TextField(controller: phone, keyboardType: TextInputType.phone, decoration: const InputDecoration(labelText: 'رقم الهاتف', border: OutlineInputBorder())),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('إلغاء')),
          FilledButton(
            onPressed: () async {
              if (name.text.trim().isEmpty) return;
              if (index == null) {
                customers.add({
                  'id': DateTime.now().microsecondsSinceEpoch.toString(),
                  'name': name.text.trim(),
                  'phone': phone.text.trim(),
                  'balance': 0.0,
                  'history': <Map<String, dynamic>>[],
                });
              } else {
                customers[index]['name'] = name.text.trim();
                customers[index]['phone'] = phone.text.trim();
              }
              await save();
              if (dialogContext.mounted) Navigator.pop(dialogContext);
            },
            child: const Text('حفظ'),
          ),
        ],
      ),
    );
  }

  void transactionForm(int index, bool isPayment) {
    final customer = customers[index];
    final amount = TextEditingController();

    showDialog(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(isPayment ? 'تسجيل دفعة من العميل' : 'إضافة دين'),
        content: TextField(
          controller: amount,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          decoration: const InputDecoration(labelText: 'المبلغ', border: OutlineInputBorder()),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('إلغاء')),
          FilledButton(
            onPressed: () async {
              final value = double.tryParse(amount.text);
              if (value == null || value <= 0) return;
              final current = balance(customer);
              if (isPayment && value > current) {
                ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('المبلغ أكبر من الدين المستحق')));
                return;
              }
              customer['balance'] = isPayment ? current - value : current + value;
              final history = List<Map<String, dynamic>>.from(customer['history'] ?? []);
              history.insert(0, {'type': isPayment ? 'دفعة' : 'دين', 'amount': value, 'date': DateTime.now().toIso8601String()});
              customer['history'] = history;
              await save();
              if (dialogContext.mounted) Navigator.pop(dialogContext);
            },
            child: const Text('تأكيد'),
          ),
        ],
      ),
    );
  }

  void showHistory(int index) {
    final customer = customers[index];
    final history = List<Map<String, dynamic>>.from(customer['history'] ?? []);

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) => Directionality(
        textDirection: TextDirection.rtl,
        child: SizedBox(
          height: MediaQuery.of(sheetContext).size.height * 0.7,
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.all(16),
                child: Text('سجل حساب ${customer['name']}', style: const TextStyle(fontSize: 20, fontWeight: FontWeight.bold)),
              ),
              Text('الرصيد المستحق: ${balance(customer).toStringAsFixed(2)}', style: const TextStyle(fontWeight: FontWeight.bold)),
              const Divider(),
              Expanded(
                child: history.isEmpty
                    ? const Center(child: Text('لا توجد حركات مالية'))
                    : ListView.builder(
                        itemCount: history.length,
                        itemBuilder: (_, i) {
                          final entry = history[i];
                          final payment = entry['type'] == 'دفعة';
                          return ListTile(
                            leading: Icon(payment ? Icons.check_circle : Icons.money_off, color: payment ? Colors.green : Colors.orange),
                            title: Text(entry['type'].toString()),
                            subtitle: Text(entry['date'].toString()),
                            trailing: Text((entry['amount'] as num).toStringAsFixed(2)),
                          );
                        },
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final totalDebt = customers.fold<double>(0, (sum, customer) => sum + balance(customer));

    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        appBar: AppBar(title: const Text('العملاء والديون')),
        floatingActionButton: FloatingActionButton.extended(
          onPressed: () => customerForm(),
          icon: const Icon(Icons.person_add),
          label: const Text('إضافة عميل'),
        ),
        body: saving
            ? const Center(child: CircularProgressIndicator())
            : ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  Card(
                    color: Theme.of(context).colorScheme.primaryContainer,
                    child: Padding(
                      padding: const EdgeInsets.all(20),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text('إجمالي ديون العملاء'),
                          const SizedBox(height: 8),
                          Text(totalDebt.toStringAsFixed(2), style: const TextStyle(fontSize: 28, fontWeight: FontWeight.bold)),
                          Text('عدد العملاء: ${customers.length}'),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 16),
                  if (customers.isEmpty) const Padding(padding: EdgeInsets.all(35), child: Center(child: Text('لا يوجد عملاء. أضف أول عميل للبدء.'))),
                  ...customers.asMap().entries.map((entry) {
                    final i = entry.key;
                    final customer = entry.value;
                    final debt = balance(customer);
                    return Card(
                      margin: const EdgeInsets.only(bottom: 12),
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        child: Column(
                          children: [
                            ListTile(
                              leading: const CircleAvatar(child: Icon(Icons.person)),
                              title: Text(customer['name'].toString(), style: const TextStyle(fontWeight: FontWeight.bold)),
                              subtitle: Text('${customer['phone']}\nالدين المتبقي: ${debt.toStringAsFixed(2)}'),
                              isThreeLine: true,
                              trailing: PopupMenuButton<String>(
                                onSelected: (value) {
                                  if (value == 'edit') customerForm(index: i);
                                  else if (value == 'history') showHistory(i);
                                  else if (value == 'delete') {
                                    showDialog(
                                      context: context,
                                      builder: (dialogContext) => AlertDialog(
                                        title: const Text('حذف العميل؟'),
                                        content: const Text('سيتم حذف سجل حساب هذا العميل أيضًا.'),
                                        actions: [
                                          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('إلغاء')),
                                          TextButton(
                                            onPressed: () async {
                                              customers.removeAt(i);
                                              await save();
                                              if (dialogContext.mounted) Navigator.pop(dialogContext);
                                            },
                                            child: const Text('حذف'),
                                          ),
                                        ],
                                      ),
                                    );
                                  }
                                },
                                itemBuilder: (_) => const [
                                  PopupMenuItem(value: 'edit', child: Text('تعديل')),
                                  PopupMenuItem(value: 'history', child: Text('سجل الحساب')),
                                  PopupMenuItem(value: 'delete', child: Text('حذف')),
                                ],
                              ),
                            ),
                            const Divider(),
                            Row(
                              children: [
                                Expanded(child: OutlinedButton(onPressed: () => transactionForm(i, false), child: const Text('إضافة دين'))),
                                const SizedBox(width: 8),
                                Expanded(child: FilledButton(onPressed: debt > 0 ? () => transactionForm(i, true) : null, child: const Text('تسجيل دفعة'))),
                              ],
                            ),
                          ],
                        ),
                      ),
                    );
                  }),
                  const SizedBox(height: 80),
                ],
              ),
      ),
    );
  }
}

// ============================================================
// إدارة المصروفات
// ============================================================
class ExpensesPage extends StatefulWidget {
  final List<Map<String, dynamic>> expenses;
  final Future<void> Function(List<Map<String, dynamic>>) onSave;

  const ExpensesPage({super.key, required this.expenses, required this.onSave});

  @override
  State<ExpensesPage> createState() => _ExpensesPageState();
}

class _ExpensesPageState extends State<ExpensesPage> {
  late List<Map<String, dynamic>> expenses;
  bool saving = false;

  static const categories = ['إيجار', 'كهرباء', 'ماء', 'رواتب', 'نقل', 'صيانة', 'اتصالات', 'أخرى'];

  @override
  void initState() {
    super.initState();
    expenses = widget.expenses.map((e) => Map<String, dynamic>.from(e)).toList();
    expenses.sort((a, b) => (b['date'] ?? '').toString().compareTo((a['date'] ?? '').toString()));
  }

  double amountOf(Map<String, dynamic> item) {
    final value = item['amount'];
    if (value is num) return value.toDouble();
    return double.tryParse(value?.toString() ?? '') ?? 0;
  }

  double get total => expenses.fold(0.0, (sum, e) => sum + amountOf(e));

  Future<void> persist() async {
    if (saving) return;
    setState(() => saving = true);
    try {
      await widget.onSave(expenses);
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('تعذر حفظ المصروفات: $e')));
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  String dateLabel(dynamic value) {
    final date = DateTime.tryParse(value?.toString() ?? '');
    if (date == null) return 'تاريخ غير معروف';
    return '${date.year}/${date.month.toString().padLeft(2, '0')}/${date.day.toString().padLeft(2, '0')}';
  }

  Future<void> showExpenseForm({int? index}) async {
    final old = index == null ? null : expenses[index];
    final amountController = TextEditingController(text: old?['amount']?.toString() ?? '');
    final descriptionController = TextEditingController(text: old?['description']?.toString() ?? '');
    String category = categories.contains(old?['category']) ? old!['category'].toString() : 'أخرى';
    DateTime selectedDate = DateTime.tryParse(old?['date']?.toString() ?? '') ?? DateTime.now();

    await showDialog(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, refreshDialog) => AlertDialog(
          title: Text(index == null ? 'إضافة مصروف' : 'تعديل المصروف'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                DropdownButtonFormField<String>(
                  value: category,
                  decoration: const InputDecoration(labelText: 'نوع المصروف', border: OutlineInputBorder()),
                  items: categories.map((e) => DropdownMenuItem(value: e, child: Text(e))).toList(),
                  onChanged: (value) {
                    if (value != null) refreshDialog(() => category = value);
                  },
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: amountController,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  decoration: const InputDecoration(labelText: 'المبلغ', border: OutlineInputBorder()),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: descriptionController,
                  maxLines: 2,
                  decoration: const InputDecoration(labelText: 'الوصف أو التفاصيل', border: OutlineInputBorder()),
                ),
                const SizedBox(height: 12),
                OutlinedButton.icon(
                  onPressed: () async {
                    final picked = await showDatePicker(context: dialogContext, initialDate: selectedDate, firstDate: DateTime(2000), lastDate: DateTime(2100));
                    if (picked != null) refreshDialog(() => selectedDate = picked);
                  },
                  icon: const Icon(Icons.calendar_month),
                  label: Text(dateLabel(selectedDate.toIso8601String())),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('إلغاء')),
            FilledButton(
              onPressed: () async {
                final amount = double.tryParse(amountController.text.trim());
                if (amount == null || amount <= 0) {
                  ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('أدخل مبلغاً صحيحاً أكبر من صفر')));
                  return;
                }
                final item = old == null ? <String, dynamic>{'id': DateTime.now().microsecondsSinceEpoch.toString()} : Map<String, dynamic>.from(old);
                item.addAll({
                  'date': DateTime(selectedDate.year, selectedDate.month, selectedDate.day).toIso8601String(),
                  'category': category,
                  'amount': amount,
                  'description': descriptionController.text.trim(),
                });
                setState(() {
                  if (index == null) expenses.insert(0, item);
                  else expenses[index] = item;
                  expenses.sort((a, b) => (b['date'] ?? '').toString().compareTo((a['date'] ?? '').toString()));
                });
                Navigator.pop(dialogContext);
                await persist();
              },
              child: const Text('حفظ'),
            ),
          ],
        ),
      ),
    );
    amountController.dispose();
    descriptionController.dispose();
  }

  Future<void> deleteExpense(int index) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('حذف المصروف'),
        content: const Text('هل تريد حذف هذا المصروف من السجل؟'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('إلغاء')),
          FilledButton(onPressed: () => Navigator.pop(dialogContext, true), child: const Text('حذف')),
        ],
      ),
    );
    if (confirmed != true) return;
    setState(() => expenses.removeAt(index));
    await persist();
  }

  @override
  Widget build(BuildContext context) {
    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        appBar: AppBar(title: const Text('إدارة المصروفات')),
        floatingActionButton: FloatingActionButton.extended(
          onPressed: saving ? null : () => showExpenseForm(),
          icon: const Icon(Icons.add),
          label: const Text('إضافة مصروف'),
        ),
        body: Column(
          children: [
            Card(
              margin: const EdgeInsets.all(12),
              child: ListTile(
                leading: const CircleAvatar(child: Icon(Icons.account_balance_wallet)),
                title: const Text('إجمالي المصروفات المسجلة'),
                subtitle: Text('${expenses.length} عملية مصروف'),
                trailing: Text(total.toStringAsFixed(2), style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 18)),
              ),
            ),
            if (saving) const LinearProgressIndicator(),
            Expanded(
              child: expenses.isEmpty
                  ? const Center(child: Text('لا توجد مصروفات مسجلة'))
                  : ListView.builder(
                      padding: const EdgeInsets.fromLTRB(12, 0, 12, 90),
                      itemCount: expenses.length,
                      itemBuilder: (_, index) {
                        final item = expenses[index];
                        return Card(
                          child: ListTile(
                            leading: const CircleAvatar(child: Icon(Icons.receipt_long)),
                            title: Text(item['category']?.toString() ?? 'أخرى', style: const TextStyle(fontWeight: FontWeight.bold)),
                            subtitle: Text('${dateLabel(item['date'])}\n${item['description'] ?? ''}'),
                            isThreeLine: true,
                            trailing: PopupMenuButton<String>(
                              onSelected: (value) {
                                if (value == 'edit') showExpenseForm(index: index);
                                else if (value == 'delete') deleteExpense(index);
                              },
                              itemBuilder: (_) => const [
                                PopupMenuItem(value: 'edit', child: Text('تعديل')),
                                PopupMenuItem(value: 'delete', child: Text('حذف')),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

// ============================================================
// لوحة الأرباح والتقارير والمقارنة اليومية
// ============================================================
class FinancialReportsPage extends StatefulWidget {
  final List<Map<String, dynamic>> invoices;
  final List<Map<String, dynamic>> expenses;
  final List<Map<String, dynamic>> customers;

  const FinancialReportsPage({super.key, required this.invoices, required this.expenses, required this.customers});

  @override
  State<FinancialReportsPage> createState() => _FinancialReportsPageState();
}

class _FinancialReportsPageState extends State<FinancialReportsPage> {
  String period = 'هذا الشهر';

  double number(dynamic value) {
    if (value is num) return value.toDouble();
    return double.tryParse(value?.toString() ?? '') ?? 0;
  }

  DateTime? dateOf(dynamic value) => DateTime.tryParse(value?.toString() ?? '');
  DateTime get now => DateTime.now();

  DateTime get rangeStart {
    if (period == 'هذا العام') return DateTime(now.year);
    if (period == 'هذا الشهر') return DateTime(now.year, now.month);
    return DateTime(2000);
  }

  bool inRange(dynamic value) {
    final date = dateOf(value);
    if (date == null) return false;
    return !date.isBefore(rangeStart) && !date.isAfter(now);
  }

  List<Map<String, dynamic>> get periodInvoices => widget.invoices.where((e) => inRange(e['date'])).toList();
  List<Map<String, dynamic>> get periodExpenses => widget.expenses.where((e) => inRange(e['date'])).toList();

  double get totalSales => periodInvoices.fold(0.0, (s, e) => s + number(e['total']));

  bool hasSavedCost(Map<String, dynamic> invoice) {
    if (invoice['costTotal'] is num) return true;
    final items = invoice['items'];
    return items is List && items.isNotEmpty && items.every((item) => item is Map && item['costTotal'] is num);
  }

  double invoiceCost(Map<String, dynamic> invoice) {
    if (invoice['costTotal'] is num) return number(invoice['costTotal']);
    final items = invoice['items'];
    if (items is List) {
      return items.fold<double>(0, (sum, item) {
        if (item is Map) return sum + number(item['costTotal']);
        return sum;
      });
    }
    return 0;
  }

  List<Map<String, dynamic>> get invoicesWithCost => periodInvoices.where(hasSavedCost).toList();
  List<Map<String, dynamic>> get invoicesWithoutCost => periodInvoices.where((e) => !hasSavedCost(e)).toList();

  double get costOfGoods => invoicesWithCost.fold(0.0, (sum, invoice) => sum + invoiceCost(invoice));
  double get salesWithCost => invoicesWithCost.fold(0.0, (sum, invoice) => sum + number(invoice['total']));
  double get grossProfit => salesWithCost - costOfGoods;
  double get expenseTotal => periodExpenses.fold(0.0, (sum, e) => sum + number(e['amount']));
  double get netProfit => grossProfit - expenseTotal;
  double get customerDebts => widget.customers.fold(0.0, (sum, customer) => sum + number(customer['balance']));

  double salesForDay(DateTime day) {
    return widget.invoices.fold(0.0, (sum, invoice) {
      final date = dateOf(invoice['date']);
      if (date == null || date.year != day.year || date.month != day.month || date.day != day.day) {
        return sum;
      }
      return sum + number(invoice['total']);
    });
  }

  String money(double value) => value.toStringAsFixed(2);

  Widget metric(String title, double value, IconData icon, {Color? color, String? note}) {
    return Card(
      child: ListTile(
        leading: CircleAvatar(
          backgroundColor: (color ?? Theme.of(context).colorScheme.primary).withOpacity(.12),
          child: Icon(icon, color: color),
        ),
        title: Text(title),
        subtitle: note == null ? null : Text(note),
        trailing: Text(money(value), style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
      ),
    );
  }

  Widget dailyComparison() {
    final today = DateTime(now.year, now.month, now.day);
    final yesterday = today.subtract(const Duration(days: 1));
    final todaySales = salesForDay(today);
    final yesterdaySales = salesForDay(yesterday);
    final difference = todaySales - yesterdaySales;
    final percent = yesterdaySales == 0
        ? (todaySales == 0 ? 0.0 : 100.0)
        : difference / yesterdaySales.abs() * 100;
    final up = difference > 0;
    final same = difference == 0;
    final color = same ? Colors.blueGrey : up ? Colors.green : Colors.red;
    final maxValue = (todaySales > yesterdaySales ? todaySales : yesterdaySales);
    final safeMax = maxValue <= 0 ? 1.0 : maxValue;

    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('مقارنة مبيعات اليوم وأمس', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 17)),
            const SizedBox(height: 14),
            _DailyBar(label: 'اليوم', value: todaySales, max: safeMax),
            const SizedBox(height: 10),
            _DailyBar(label: 'أمس', value: yesterdaySales, max: safeMax),
            const SizedBox(height: 12),
            Row(
              children: [
                Icon(same ? Icons.horizontal_rule : up ? Icons.trending_up : Icons.trending_down, color: color),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '${same ? 'لا يوجد تغير' : up ? 'ارتفاع' : 'انخفاض'}: ${money(difference.abs())} (${percent.toStringAsFixed(1)}%)',
                    style: TextStyle(color: color, fontWeight: FontWeight.bold),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget categorySummary() {
    final totals = <String, double>{};
    for (final item in periodExpenses) {
      final category = item['category']?.toString() ?? 'أخرى';
      totals[category] = (totals[category] ?? 0) + number(item['amount']);
    }
    if (totals.isEmpty) {
      return const Card(child: Padding(padding: EdgeInsets.all(16), child: Text('لا توجد مصروفات في الفترة المحددة')));
    }
    final entries = totals.entries.toList()..sort((a, b) => b.value.compareTo(a.value));
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('المصروفات حسب التصنيف', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 17)),
            const SizedBox(height: 8),
            ...entries.map(
              (entry) => ListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                title: Text(entry.key),
                trailing: Text(money(entry.value), style: const TextStyle(fontWeight: FontWeight.bold)),
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        appBar: AppBar(title: const Text('الأرباح والتقارير المالية')),
        body: ListView(
          padding: const EdgeInsets.all(12),
          children: [
            SegmentedButton<String>(
              segments: const [
                ButtonSegment(value: 'هذا الشهر', label: Text('شهري')),
                ButtonSegment(value: 'هذا العام', label: Text('سنوي')),
                ButtonSegment(value: 'الكل', label: Text('كل المدة')),
              ],
              selected: {period},
              onSelectionChanged: (value) => setState(() => period = value.first),
            ),
            const SizedBox(height: 12),
            dailyComparison(),
            metric('إجمالي المبيعات', totalSales, Icons.point_of_sale),
            metric('تكلفة البضاعة المباعة', costOfGoods, Icons.inventory),
            metric('مجمل الربح للفواتير ذات التكلفة', grossProfit, Icons.account_balance, color: Colors.teal),
            metric('إجمالي المصروفات', expenseTotal, Icons.account_balance_wallet, color: Colors.orange),
            metric('صافي الربح المحسوب', netProfit, Icons.trending_up, color: netProfit >= 0 ? Colors.green : Colors.red, note: 'مجمل الربح الدقيق ناقص المصروفات'),
            metric('ديون العملاء الحالية', customerDebts, Icons.people_alt, color: Colors.orange, note: 'رصيد مستقل، لا يضاف إلى المبيعات'),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Text(
                  'عدد الفواتير في الفترة: ${periodInvoices.length}\n'
                  'فواتير لها تكلفة محفوظة: ${invoicesWithCost.length}\n'
                  'فواتير قديمة بلا تكلفة محفوظة: ${invoicesWithoutCost.length}\n\n'
                  'تنبيه: الفواتير القديمة التي لا تحتوي تكلفة شراء محفوظة تدخل في إجمالي المبيعات، لكنها مستبعدة من حساب مجمل وصافي الربح حتى لا يظهر الربح أعلى من حقيقته.',
                ),
              ),
            ),
            categorySummary(),
            const SizedBox(height: 24),
          ],
        ),
      ),
    );
  }
}

class _DailyBar extends StatelessWidget {
  final String label;
  final double value;
  final double max;

  const _DailyBar({required this.label, required this.value, required this.max});

  @override
  Widget build(BuildContext context) {
    final fraction = (value / max).clamp(0.0, 1.0).toDouble();
    return Row(
      children: [
        SizedBox(width: 48, child: Text(label)),
        Expanded(
          child: ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: LinearProgressIndicator(
              value: fraction,
              minHeight: 14,
              backgroundColor: Theme.of(context).colorScheme.surfaceContainerHighest,
            ),
          ),
        ),
        const SizedBox(width: 10),
        SizedBox(width: 82, child: Text(value.toStringAsFixed(2), textAlign: TextAlign.end)),
      ],
    );
  }
}
