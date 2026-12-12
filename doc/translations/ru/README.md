<h1 align="center">
  <img src="../../resource/logo-tostore.svg" width="400" alt="ToStore">
</h1>

<p align="center">
  <a href="https://pub.dev/packages/tostore"><img src="https://img.shields.io/pub/v/tostore.svg" alt="pub package"></a>
  <a href="https://pub.dev/packages/tostore/score"><img src="https://img.shields.io/pub/points/tostore.svg" alt="Pub Points"></a>
  <a href="https://pub.dev/packages/tostore/likes"><img src="https://img.shields.io/pub/likes/tostore.svg" alt="Pub Likes"></a>
  <a href="https://pub.dev/packages/tostore"><img src="https://img.shields.io/pub/dm/tostore.svg" alt="Monthly Downloads"></a>
</p>

<p align="center">
  <a href="https://opensource.org/licenses/Apache-2.0"><img src="https://img.shields.io/badge/License-Apache_2.0-blue.svg" alt="License"></a>
  <a href="https://pub.dev/packages/tostore"><img src="https://img.shields.io/badge/Platform-Multi--Platform-02569B?logo=dart" alt="Platform"></a>
  <img src="https://img.shields.io/badge/Architecture-Neural--Distributed-orange" alt="Architecture">
</p>

<p align="center">
  <a href="../../../README.md">English</a> |
  <a href="../zh-CN/README.md">简体中文</a> |
  <a href="../ja/README.md">日本語</a> |
  <a href="../ko/README.md">한국어</a> |
  <a href="../es/README.md">Español</a> |
  <a href="../pt-BR/README.md">Português (Brasil)</a> |
  Русский |
  <a href="../de/README.md">Deutsch</a> |
  <a href="../fr/README.md">Français</a> |
  <a href="../it/README.md">Italiano</a> |
  <a href="../tr/README.md">Türkçe</a>
</p>

## Быстрая навигация
- [Почему ToStore](#why-tostore) | [Основные характеристики](#key-features) | [Руководство по установке](#installation) | [Режим КВ](#quick-start-kv) | [Режим таблицы](#quick-start-table) | [Режим памяти](#quick-start-memory)
- [Определение схемы](#schema-definition) | [Распределенная архитектура](#distributed-architecture) | [Каскадирование внешних ключей](#foreign-keys) | [Мобильный/Настольный компьютер](#mobile-integration) | [Сервер/Агент](#server-integration) | [Алгоритмы первичного ключа](#primary-key-examples)
- [Расширенные запросы (ПРИСОЕДИНИТЬСЯ)](#query-advanced) | [Агрегация и статистика](#aggregation-stats) | [Сложная логика (QueryCondition)](#query-condition) | [Реактивный запрос (смотреть)](#reactive-query) | [Запрос потоковой передачи](#streaming-query)
- [Продвинутый KV](#kv-advanced) | [Массовые операции](#bulk-operations) | [Гарантия восстановления](#recovery-durability) | [Гибридный поиск (плотный / разреженный / полнотекст)](#hybrid-advanced) | [TTL на уровне таблицы](#ttl-config) | [Вытеснение по ёмкости](#capacity-eviction) | [Эффективное разбиение на страницы](#query-pagination) | [Зонд памяти и синхронный поиск (peek)](#query-peek) | [Кэш запросов](#query-cache) | [Атомарные выражения](#atomic-expressions) | [Транзакции](#transactions)
- [Администрирование](#database-maintenance) | [Конфигурация безопасности](#security-config) | [Оптимизация размера](#bundle-size) | [Обработка ошибок](#error-handling) | [Производительность и диагностика](#performance) | [Вклад](#contribute) | [ИИ-помощники](#for-ai-coding-assistants)

## <a id="why-tostore"></a>Почему стоит выбрать ToStore?

ToStore — движок данных нового поколения для эпохи AGI, который единой архитектурой покрывает локальные, периферийные и облачные сценарии. Объединяет реляционные структурированные данные, ключ–значение, плотные векторы, нейросетевые разреженные векторы и неструктурированный текст; встроены полнотекстовый поиск BM25, векторный поиск, нейросетевой разреженный поиск и мультимодальный гибридный поиск — слияние семантических ассоциаций и точного фактического поиска. Производительность операций и поиска логически отделена от масштаба данных: даже обычный одиночный узел на периферии выдерживает сверхбольшие объёмы, а ёмкость ограничена дисковым пространством.

Моделирование во время выполнения и неблокирующие пути исполнения держат эволюцию архитектуры всегда онлайн: декларативные изменения схемы, ротация ключей и масштабный рефакторинг завершаются без простоя. Поддерживает автономное моделирование и динамическую эволюцию памяти агентов, а также автоматизированную эксплуатацию, автономную эволюцию и непрерывную итерацию — без прерывания сервиса. Возможности базы данных корпоративного уровня включают транзакции ACID, сложные реляционные запросы (JOIN, каскадные внешние ключи), TTL на уровне таблиц, вытеснение по ёмкости (FIFO / LRU), агрегации, атомарные выражения, шифрование, многопространственную изоляцию с глобальным шарингом, самовосстановление и стандартизированный протокол кодов состояния — для высоконагруженных сценариев, песочничного моделирования и мультитенантности, а также естественно закрывает потребности агентов в метаболизме памяти, когнитивной изоляции субъекта и совместном использовании коллективных знаний, детерминированной обратной связи и самокоррекции.

По мере внедрения иммерсивных открытых миров, смешанной реальности и круглосуточных агентов-компаньонов вычисления уходят на устройство: терминалы становятся интеллектуальными узлами локальной генерации, восприятия среды, решений в реальном времени и совместной работы с данными. Традиционные узкоспециализированные архитектуры плохо одновременно обеспечивают низкую задержку, высокую доступность, offline-first и онлайн-эволюцию. Изначально возникший из фундаментальных задач разработки движка генерации реальности [ToWorld](https://github.com/TowayWorld/toworld) и развивающийся как независимый универсальный движок данных, ToStore создан именно для этого — со встроенной Self-Routing-архитектурой распределённых узлов и несколькими алгоритмами распределённых первичных ключей узлы высоко автономны и упруго масштабируются горизонтально. Используйте сразу как встраиваемую local-first базу данных или эволюционируйте в облачный многоузловой кластер с периферийно-облачным взаимодействием — основа данных для LLM-приложений, мультимодального взаимодействия, кратковременной и долгосрочной памяти агентов, RAG, локальных баз знаний, пространственного моделирования и автономного ИИ-взаимодействия на устройстве.

## <a id="key-features"></a>Ключевые особенности

- 🤖 **Эволюция во время выполнения и интеллектуальная эксплуатация**
  - Декларативные изменения схемы — автоматический рефакторинг, без ручного версионирования
  - Ротация ключей, миграция схемы, масштабный рефакторинг — всё онлайн, прозрачно для бизнеса
  - Встроенная спецификация состояний для автоматизированной эксплуатации и распознавания агентов
  - Поддерживает автономную эволюцию и непрерывную итерацию без прерывания сервиса

- 🧠 **Самомаршрутизируемая распределенная архитектура**
  - Архитектура самомаршрутизируемых узлов, отделяющая физическую адресацию от масштаба данных
  - Высокоавтономные узлы совместно создают гибкую топологию данных
  - Упругая горизонтальная масштабируемость; динамическое расширение и распределение задач по нагрузке

- 🌐 **Единый кроссплатформенный движок данных**
  - Единый API для мобильных, настольных, серверных и Web-сред (Wasm / IndexedDB)
  - Мультимодельность: реляционные таблицы, KV, плотные / разреженные векторы и текст
  - Чистый Dart SDK без нативных бинарников — от локального узла до облака

- 🔍 **Структурированные запросы и гибридный поиск**
  - Сложные предикаты, JOIN, агрегации, TTL на уровне таблиц и вытеснение по ёмкости (FIFO / LRU)
  - Полнотекстовый поиск BM25, векторный и нейросетевой разреженный поиск в одной цепочке
  - Многоканальное слияние (взвешенное / RRF) с оценками и диагностикой каналов

- ⚡ **Параллельное выполнение и планирование ресурсов**
  - Холодный старт остаётся около 35 мс независимо от масштаба данных
  - Планирование нагрузки с учётом ресурсов; многоузловая параллельная декомпозиция задач
  - Временное разделение сохраняет плавность анимации интерфейса даже при большой нагрузке

- 🔐 **Offline-First и конфиденциальность**
  - Данные остаются на устройстве и доступны офлайн, снижая зависимость от облака и поверхность утечки
  - Многопространственная изоляция с опциональным глобальным обменом — готова к многопользовательским / мультитенантным сценариям
  - Встроенное шифрование при хранении ChaCha20-Poly1305 и AES-256-GCM
  - Подтверждено множественными сложными сценариями аварийного восстановления

## <a id="installation"></a>Установка

> [!IMPORTANT]
> **Обновление с версии 2.x?** Прочтите [Руководство по обновлению до версии 3.x](../../UPGRADE_GUIDE_v3.md), чтобы узнать о важных этапах миграции и критических изменениях.

Добавьте `tostore` к вашему `pubspec.yaml`:

```yaml
dependencies:
  tostore: ^3.6.5
```

### For AI Coding Assistants

При генерации клиентского кода ToStore с помощью ИИ-помощника передайте ему единый файл спецификации [`llms-full.txt`](../../../llms-full.txt) — например `@llms-full.txt` в IDE, загрузите/вставьте файл или добавьте его [raw URL](https://raw.githubusercontent.com/TowayWorld/tostore/main/llms-full.txt) в документацию помощника. Файл содержит сигнатуры API, ограничения и антипаттерны, чтобы модель опиралась на реальную публичную поверхность. Индекс: [`llms.txt`](../../../llms.txt).

## <a id="quick-start"></a>Быстрый старт

> [!TIP]
> **Как выбрать режим хранения?**
> 1. [**Режим «ключ-значение» (KV)**](#quick-start-kv): лучше всего подходит для доступа к конфигурации, управления разрозненным состоянием или хранения данных JSON. Это самый быстрый способ начать работу.
> 2. [**Режим структурированной таблицы**](#quick-start-table): лучше всего подходит для основных бизнес-данных, требующих сложных запросов, проверки ограничений или крупномасштабного управления данными. Включив логику целостности в механизм, вы можете значительно сократить затраты на разработку и обслуживание на уровне приложений.
> 3. [**Режим памяти**](#quick-start-memory): лучше всего подходит для временных вычислений, модульных тестов, ограниченных in-memory кэшей (TTL и вытеснение по ёмкости FIFO / LRU) или **сверхбыстрого глобального управления состоянием**. С помощью глобальных запросов и прослушивателей `watch` вы можете изменить взаимодействие приложения, не сохраняя кучу глобальных переменных.

### <a id="quick-start-kv"></a>Хранилище ключей и значений (KV)
Этот режим подходит, когда вам не нужны заранее определенные структурированные таблицы. Это простой, практичный и поддерживаемый высокопроизводительным механизмом хранения данных. **Эффективная архитектура индексирования обеспечивает высокую стабильность производительности запросов и высокую скорость реагирования даже на обычных мобильных устройствах при очень больших объемах данных.** Данные в разных пространствах естественным образом изолированы, но также поддерживается глобальное совместное использование.

```dart
// Initialize the database
final db = await ToStore.open();

// Set key-value pairs (supports String, int, bool, double, Map, List, Json, and more)
await db.setValue('user_profile', {
  'name': 'John',
  'age': 25,
});

// Switch space - isolate data for different users
await db.switchSpace(spaceName: 'user_123');

// Set a globally shared variable (isGlobal: true enables cross-space sharing, such as login state)
await db.setValue('current_user', 'John', isGlobal: true);

// Automatic expiration cleanup (TTL)
// Supports either a relative lifetime (ttl) or an absolute expiration time (expiresAt)
await db.setValue('temp_config', 'value', ttl: Duration(hours: 2));
await db.setValue('session_token', 'abc', expiresAt: DateTime(2026, 2, 28));

// Read data
final profile = await db.getValue('user_profile'); // Map<String, dynamic>

// Listen for real-time value changes (useful for refreshing local UI without extra state frameworks)
db.watchValue('current_user', isGlobal: true).listen((value) {
  print('Logged-in user changed to: $value');
});

// Listen to multiple keys at once
db.watchValues(['current_user', 'login_status']).listen((map) {
  print('Multiple config values were updated: $map');
});

// Remove data
await db.removeValue('current_user');
```

> [!TIP]
> **Нужно больше функций для работы с ключами и значениями?**
> Для расширенных операций, таких как безопасное чтение типов (`getInt`, `getBool`), атомарное приращение, поиск по префиксу, **цепочечные постраничные запросы записей** (`db.kv.query()`), см. раздел [**Расширенные операции «ключ-значение» (db.kv)**](#kv-advanced).

#### Пример автоматического обновления пользовательского интерфейса Flutter
Во Flutter `StreamBuilder` плюс `watchValue` дает вам очень краткий поток реактивного обновления:

```dart
StreamBuilder(
  // When listening to a global variable, remember to set isGlobal: true
  stream: db.watchValue('current_user', isGlobal: true),
  builder: (context, snapshot) {
    // snapshot.data is the latest value of 'current_user' in KV storage
    final user = snapshot.data ?? 'Not logged in';
    return Text('Current user: $user');
  },
)
```

### <a id="quick-start-table"></a>Режим структурированной таблицы
CRUD в структурированных таблицах требует предварительного создания схемы (см. [Определение схемы](#schema-definition)). Рекомендуемые подходы к интеграции для разных сценариев:
- **Мобильный/Настольный компьютер**: для [сценариев частого запуска](#mobile-integration) рекомендуется передавать `schemas` во время инициализации.
- **Сервер/Агент**: Для [длительных сценариев](#server-integration) рекомендуется создавать таблицы динамически через `createTables`.

```dart
// 1. Initialize the database
final db = await ToStore.open();

// 2. Insert data (prepare some base records)
final result = await db.insert('users', {
  'username': 'John',
  'email': 'john@example.com',
  'age': 25,
});

// Unified operation result model: DbResult
// It is recommended to check hasErrors
if (!result.hasErrors) {
  print('Insert succeeded, generated primary key ID: ${result.firstPrimaryKey}');
} else {
  print('Insert failed: ${result.message}');
}

// Chained query (see [Query Operators](#query-operators); supports =, !=, >, <, LIKE, IN, and more)
final users = await db.query('users')
    .where('age', '>', 20)
    .where('username', 'like', '%John%')
    .orderByDesc('age')
    .limit(20);

// Update and delete
await db.update('users', {'age': 26}).where('username', '=', 'John');
await db.delete('users').where('username', '=', 'John');

// Real-time listening (see [Reactive Query](#reactive-query) for more details)
db.query('users').where('age', '>', 18).watch().listen((users) {
  print('Users matching the condition have changed: $users');
});

// Pair with Flutter StreamBuilder for automatic local UI refresh
StreamBuilder(
  stream: db.query('users').where('age', '>', 18).watch(),
  builder: (context, snapshot) {
    final users = snapshot.data ?? [];
    return ListView.builder(
      itemCount: users.length,
      itemBuilder: (context, index) => Text(users[index]['username']),
    );
  },
);
```

### <a id="quick-start-memory"></a>Режим памяти

Для таких сценариев, как кэширование, временные вычисления или рабочие нагрузки, не требующие сохранения на диске, вы можете инициализировать базу данных, находящуюся исключительно в памяти, через `ToStore.memory()`. В этом режиме все данные, включая схемы, индексы и пары «ключ-значение», полностью хранятся в памяти для максимальной производительности чтения/записи.

Режим памяти поддерживает несколько стратегий вытеснения: по времени — [TTL на уровне таблицы](#ttl-config) / KV TTL, и по числу или размеру — [Вытеснение по ёмкости](#capacity-eviction) (**FIFO / LRU**). Используйте по отдельности или вместе, чтобы горячие данные истекали по расписанию или оставались в пределах лимита. Идеально для сессионных кэшей, пулов результатов запросов и чувствительных к памяти путей.

#### 💡 Также работает как управление глобальным состоянием
Вам не нужна куча глобальных переменных или тяжелая структура управления состоянием. Комбинируя режим памяти с `watchValue` или `watch()`, вы можете добиться полностью автоматического обновления пользовательского интерфейса виджетов и страниц. Он сохраняет мощные возможности поиска данных из базы данных, одновременно предоставляя вам возможности реагирования, выходящие далеко за рамки обычных переменных, что делает его идеальным для состояния входа в систему, оперативной конфигурации или глобальных счетчиков сообщений.

> [!CAUTION]
> **Примечание**. Данные, созданные в режиме чистой памяти, полностью теряются после закрытия или перезапуска приложения. Не используйте его для основных бизнес-данных.

```dart
// Pure in-memory DB — TTL and/or FIFO/LRU capacity eviction as needed
final memDb = await ToStore.memory(
  config: DataStoreConfig(
    kvCapacityConfig: CapacityConfig(
      maxEntries: 5000,
      policy: CapacityEvictionPolicy.lru,
    ),
  ),
);

// Set a global state value (for example: unread message count)
await memDb.setValue('unread_count', 5, isGlobal: true);

// Listen from anywhere in the UI without passing parameters around
memDb.watchValue<int>('unread_count', isGlobal: true).listen((count) {
  print('UI automatically sensed the message count change: $count');
});

// All CRUD, KV access, and vector search run at in-memory speed
await memDb.insert('active_users', {'name': 'Marley', 'status': 'online'});
```


## <a id="schema-definition"></a>Определение схемы
**Определите один раз, и пусть механизм осуществляет сквозное автоматизированное управление, чтобы ваше приложение больше не требовало трудоемкого обслуживания проверки.**

В следующих примерах для мобильных устройств, на стороне сервера и агентов повторно используется `appSchemas`, определенный здесь.


### Обзор схемы таблицы

```dart
const userSchema = TableSchema(
  name: 'users', // Table name, required
  tableId: 'users', // Unique identifier of the table, optional
  primaryKeyConfig: PrimaryKeyConfig(
    name: 'id', // Primary key field name, defaults to id
    type: PrimaryKeyType.sequential, // Primary key auto-generation strategy
    sequentialConfig: SequentialIdConfig(
      initialValue: 1000, // Initial value for sequential IDs
      increment: 1, // Step size
      useRandomIncrement: false, // Whether to use random step sizes
    ),
  ),
  fields: [
    FieldSchema(
      name: 'username', // Field name, required
      type: DataType.text, // Field data type, required
      nullable: false, // Whether null is allowed
      minLength: 3, // Minimum length
      maxLength: 32, // Maximum length
      unique: true, // Whether it must be unique
      fieldId: 'username', // Stable field identifier, optional, used to detect field renames
      comment: 'Login name', // Optional comment
    ),
    FieldSchema(
      name: 'status',
      type: DataType.integer,
      minValue: 0, // Minimum numeric value
      maxValue: 150, // Maximum numeric value
      defaultValue: 0, // Static default value
      createIndex: true, // Shortcut for creating an index
    ),
    FieldSchema(
      name: 'created_at',
      type: DataType.datetime,
      nullable: false,
      defaultValueType: DefaultValueType.currentTimestamp, // Automatically fill with current time
      createIndex: true,
    ),
  ],
  indexes: const [
    IndexSchema(
      indexName: 'idx_users_status_created_at', // Optional index name
      fields: ['status', 'created_at'], // Composite index fields
      unique: false, // Whether it is a unique index
      type: IndexType.btree, // Index type: btree/vector
    ),
  ],
  foreignKeys: const [], // Optional foreign-key constraints; see "Foreign Keys & Cascading"
  isGlobal: false, // Whether this is a global table; true means it can be shared across spaces
  ttlConfig: null, // Optional table-level TTL; see "Table-level TTL"
  capacityConfig: null, // Optional capacity eviction; see "Capacity Eviction"
);

const appSchemas = [userSchema];
```

- **Общие сопоставления `DataType`**:
  | Тип | Соответствующий тип дротика | Описание |
  | :--- | :--- | :--- |
| `integer` | `int` | Стандартное целое число, подходящее для идентификаторов, счетчиков и подобных данных |
  | `bigInt` | `BigInt` / `String` | Большие целые числа; рекомендуется, когда числа превышают 18 цифр, чтобы избежать потери точности |
  | `double` | `double` | Число с плавающей запятой, подходящее для цен, координат и аналогичных данных |
  | `text` | `String` | Текстовая строка с дополнительными ограничениями длины |
  | `blob` | `Uint8List` | Необработанные двоичные данные |
  | `boolean` | `bool` | Логическое значение |
  | `datetime` | `DateTime` / `String` | Дата/время; хранится внутри как ISO8601 |
  | `array` | `List` | Тип списка или массива |
  | `json` | `Map<String, dynamic>` | JSON-объект, подходящий для динамических структурированных данных |
  | `vector` | `VectorData` / `List<num>` | Плотные векторы для семантического поиска ближайших соседей (Embedding) |
  | `sparse` | `SparseVectorData` | Нейросетевые разреженные векторы для разреженного поиска |

- **`PrimaryKeyType` стратегии автогенерации**:
  | Стратегия | Описание | Характеристики |
  | :--- | :--- | :--- |
| `none` | Нет автоматической генерации | Вы должны вручную указать первичный ключ во время вставки |
  | `sequential` | Последовательное приращение | Хорошо подходит для удобных для пользователя идентификаторов, но менее подходит для распределенной производительности |
  | `timestampBased` | На основе временных меток | Рекомендуется для распределенных сред |
  | `datePrefixed` | С префиксом даты | Полезно, когда читаемость даты важна для бизнеса |
  | `shortCode` | Первичный ключ короткого кода | Компактный и подходит для внешнего дисплея |

> По умолчанию все первичные ключи сохраняются как `text` (`String`).


### Ограничения и автоматическая проверка

Вы можете написать общие правила проверки непосредственно в `FieldSchema`, избегая дублирования логики в коде приложения:

- `nullable: false`: ненулевое ограничение
- `minLength` / `maxLength`: ограничения длины текста.
- `minValue` / `maxValue`: ограничения диапазона целых чисел или чисел с плавающей запятой.
- `defaultValue` / `defaultValueType`: статические значения по умолчанию и динамические значения по умолчанию.
- `unique`: уникальное ограничение
- `createIndex`: создание индексов для высокочастотной фильтрации, сортировки или связей.
- `fieldId` / `tableId`: помогает обнаружить переименование полей и таблиц во время миграции.

Кроме того, `unique: true` автоматически создает уникальный индекс из одного поля. `createIndex: true` и внешние ключи автоматически создают нормальные индексы с одним полем; `indexes` лучше подходит для составных индексов, именованных индексов, а также полнотекстовых / разреженных / векторных поисковых индексов. Сильные стороны и типичные сценарии — см. [Какой индекс выбрать](#hybrid-advanced).

### <a id="schema-evolution"></a>Эволюция схемы (Schema Evolution)

Движок автоматически обнаруживает изменения структуры (добавление, удаление или переименование таблиц/полей, изменение атрибутов, индексов и т. д.) и выполняет миграцию данных — без ручного версионирования и скриптов. Декларативные `schemas` эволюционируют при `ToStore.open()`; во время выполнения также доступен `updateSchema` — **прозрачно для бизнеса**, чтение и запись не прерываются.

#### <a id="promote-primary-key"></a>Повышение уникального поля до первичного ключа

Можно повысить существующее **уникальное и не-null** поле до первичного ключа (с переименованием; при наличии данных; прозрачно для бизнеса). **Не сочетайте** с `setPrimaryKeyConfig`.

- **Мобильный (декларативные `schemas`)**: Автоопределение при `ToStore.open()`. Целевой первичный ключ **должен** быть `PrimaryKeyType.none` (значения берутся из исходного уникального поля; другие автогенерируемые типы не поддерживаются). При совпадении имён достаточно имени; для переименования укажите `fieldId` исходного поля в `fromFieldId`.
- **Сервер (runtime)**: Вызовите `updateSchema(...).promoteFieldToPrimaryKey(sourceFieldName: ..., targetPrimaryKeyName: ...)`. `targetPrimaryKeyName` необязателен; без него сохраняется имя исходного поля.

### Выбор метода интеграции

- **Мобильный/Настольный компьютер**: лучше всего передавать `appSchemas` непосредственно в `ToStore.open(...)`.
- **Сервер/Агент**: лучше всего использовать при динамическом создании схем во время выполнения через `createTables(appSchemas)`.


## <a id="mobile-integration"></a>Интеграция для мобильных устройств, настольных компьютеров и других сценариев частого запуска

📱 **Пример**: [mobile_quickstart.dart](../../../example/lib/mobile_quickstart.dart)

```dart
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

// On Android/iOS, resolve the app's writable directory first, then pass dbPath explicitly
final docDir = await getApplicationDocumentsDirectory();
final dbRoot = p.join(docDir.path, 'common');

// Reuse the appSchemas defined above
final db = await ToStore.open(
  dbPath: dbRoot,
  schemas: appSchemas,
);

// Multi-space architecture - isolate data for different users
await db.switchSpace(spaceName: 'user_123');
```

### Отслеживание прогресса запуска

Обычные изменения схемы прозрачны для бизнес-логики и не блокируют запуск. Только в редких исключительных случаях, специфичных для мобильных приложений, которые часто принудительно закрываются (например, краткая проверка данных и восстановление после аварийного завершения) инициализация может занять заметное время — используйте `onStartupProgress` для отображения заставки или индикатора прогресса:

```dart
final db = await ToStore.open(
  dbPath: dbRoot,
  schemas: appSchemas,
  onStartupProgress: (progress, stage) {
    // progress: 0.0 – 1.0  |  stage: opening → recovering → optimizing → ready
    print('Прогресс запуска ${(progress * 100).toStringAsFixed(0)}% [$stage]');
    // Обновить заставку / индикатор прогресса
  },
);
// База данных полностью готова
```

Этапы:
- `opening` — Загрузка конфигурации, подготовка базового движка
- `recovering` — Проверки безопасности и восстановление после сбоя
- `optimizing` — Внутренняя настройка движка и оптимизация структуры
- `ready` — Инициализация завершена, готов к использованию


### Сохранение состояния входа и выхода из системы (активное пространство)

Мультипространство идеально подходит для **изоляции пользовательских данных**: одно пространство на каждого пользователя при включенном входе в систему. С помощью **Активного пространства** и параметров закрытия вы можете сохранить текущего пользователя при перезапуске приложения и обеспечить чистый выход из системы.

- **Сохранять состояние входа**. После переключения пользователя в собственное пространство отметьте это пространство как активное. Следующий запуск может войти в это пространство непосредственно при открытии экземпляра по умолчанию, без шага «сначала по умолчанию, затем переключение».
- **Выход**: когда пользователь выходит из системы, закройте базу данных с помощью `keepActiveSpace: false`. Следующий запуск не приведет автоматически к входу в пространство предыдущего пользователя.

```dart
// After login: switch to the user's space and mark it active
await db.switchSpace(spaceName: 'user_$userId', keepActive: true);

// Optional: strictly stay in default when needed (for example, login screen only)
// final db = await ToStore.open(..., applyActiveSpaceOnDefault: false);

// On logout: close and clear the active space so the next launch starts from default
await db.close(keepActiveSpace: false);
```


## <a id="server-integration"></a>Интеграция на стороне сервера/агента (длительные сценарии)

🖥️ **Пример**: [server_quickstart.dart](../../../example/lib/server_quickstart.dart)

```dart
final db = await ToStore.open();

// Create table structures while the process is running
await db.createTables(appSchemas);

// Online schema updates
final result = await db.updateSchema('users')
  .renameTable('users_new')                // Rename table
  .modifyField(
    'username',
    minLength: 5,
    maxLength: 20,
    unique: true
  )                                        // Modify field attributes
  .renameField('old_name', 'new_name')     // Rename field
  .removeField('deprecated_field')         // Remove field
  .addField('created_at', type: DataType.datetime)  // Add field
  .removeIndex(fields: ['age'])            // Remove index
  .setPrimaryKeyConfig(                    // Change auto-generated PK strategy; avoid when the table already has data
    const PrimaryKeyConfig(type: PrimaryKeyType.shortCode)
  );
// Promote a unique field to PK (see promote-primary-key section; do not chain with the above):
// await db.updateSchema('users').promoteFieldToPrimaryKey(
//   sourceFieldName: 'user_id',
//   targetPrimaryKeyName: 'uid', // optional; omit to keep the source field name
// );

// Monitor migration progress
final taskId = result.taskId;
if (taskId != null) {
  // Inspect migration metadata
  print('Estimated duration: ${result.estimateDuration?.inMilliseconds} ms');
  print('Migration write mode: ${result.writeMode}'); // e.g. MigrationWriteMode.indexOnly

  final status = await db.queryMigrationTaskStatus(taskId);
  print('Migration progress: ${status?.progressPercentage}%');
}


// Optional performance tuning for pure server workloads
// yieldDurationMs controls how often long-running work yields time slices.
// The default is tuned to 8ms to keep frontend UI animations smooth.
// In environments without UI, 50ms is recommended for higher throughput.
final dbServer = await ToStore.open(
  config: DataStoreConfig(yieldDurationMs: 50),
);
```


## <a id="advanced-usage"></a>Расширенное использование

ToStore предоставляет богатый набор расширенных возможностей для сложных бизнес-сценариев:


### <a id="kv-advanced"></a>Продвинутые операции «ключ-значение» (db.kv)

Для более сложных сценариев «ключ-значение» рекомендуется использовать пространство имен `db.kv`. Оно предоставляет полный набор API с изоляцией пространства, глобальным общим доступом, поддержкой множества типов данных, а также цепочечными сложными запросами/фильтрами (например, `db.kv.query().prefix(...).orderBy...().limit(...)` для пагинации, сортировки, фильтрации по сроку действия и т. д.).

- **Базовый доступ (Basic Access)**
  ```dart
  // Установить значение (поддерживает String, int, bool, double, Map, List и т. д.)
  await db.kv.set('key', 'value', ttl: Duration(hours: 1));
  
  // Получить необработанное динамическое значение
  dynamic val = await db.kv.get('key');

  // Удалить один ключ
  await db.kv.remove('key');
  ```

- **Типизированное чтение (Type-Safe Getters)**
  Получайте данные напрямую в целевом формате без ручного преобразования:
  ```dart
  String? name = await db.kv.getString('user_name');
  int? age = await db.kv.getInt('user_age');
  bool? isVip = await db.kv.getBool('is_vip');
  Map<String, dynamic>? profile = await db.kv.getMap('profile');
  List<String>? tags = await db.kv.getList<String>('tags');
  ```

- **Массовые операции (Bulk Operations)**
  Эффективная обработка нескольких пар «ключ-значение» за одну операцию:
  ```dart
  // Массовая установка
  await db.kv.setMany({
    'theme': 'dark',
    'language': 'ru_RU',
  });

  // Массовое удаление
  await db.kv.removeKeys(['temp_1', 'temp_2']);
  ```

- **Атомарные счетчики (Atomic Increment)**
  Безопасно увеличивайте или уменьшайте числовые значения в сценариях с высокой конкурентностью:
  ```dart
  // Увеличить на 1 (по умолчанию)
  await db.kv.setIncrement('view_count');
  // Уменьшить на 5 (передав отрицательное значение)
  await db.kv.setIncrement('stock_count', amount: -5);
  ```

- **Цепочечный запрос записей (db.kv.query)**
  Цепочечный API, аналогичный `db.query()`, для запроса **записей** «ключ-значение» (включая декодированное `value`) с поддержкой пагинации. В отличие от `getKeys` (только имена ключей), возвращает полные записи.


  ```dart
  // Первая страница: фильтр по префиксу, сортировка по времени обновления по убыванию, 20 на страницу
  final page = await db.kv.query()
      .prefix('setting_')
      .orderByUpdatedAtDesc() // или orderByKeyAsc / orderByKeyDesc / orderByUpdatedAtAsc
      .limit(20);

  for (final record in page.data) {
    // record содержит: key, value, updated_at, expires_at
    print('${record['key']} = ${record['value']}');
  }

  // Рекомендуется: листать через next() / prev() (как у табличных запросов — самый простой способ)
  if (page.hasMore) {
    final page2 = await page.next();
    print('Следующая страница: ${page2.data.length}');
    if (page2.hasPrev) {
      final back = await page2.prev();
      print('Предыдущая страница: ${back.data.length}');
    }
  }

  // Пагинация через Offset (взаимоисключающе с cursor; для глубокой пагинации предпочтите next() выше)
  final byOffset = await db.kv.query()
      .orderByKeyAsc()
      .limit(20)
      .offset(20);

  // Общее число подходящих записей (без prefix — агрегация метаданных O(1))
  final total = await db.kv.query().prefix('setting_').count();

  // Получить первую подходящую запись
  final first = await db.kv.query().prefix('setting_').orderByKeyAsc().first();

  // Глобальное пространство KV
  final globalPage = await db.kv.query(isGlobal: true).limit(50);

  // По умолчанию просроченные записи отфильтрованы; чтобы включить ещё не очищенные просроченные:
  final withExpired = await db.kv.query()
      .includeExpired()
      .limit(20);
  ```

  Часто используемые цепочечные методы:

  | Метод | Описание |
  | --- | --- |
  | `prefix(String)` | Фильтр по префиксу key |
  | `orderByKeyAsc` / `orderByKeyDesc` | Сортировка по key (первичный ключ) |
  | `orderByUpdatedAtAsc` / `orderByUpdatedAtDesc` | Сортировка по `updated_at` |
  | `limit(n)` | Максимум записей на странице (рекомендуется всегда указывать явно) |
  | `offset(n)` | Пагинация со смещением (сбрасывает cursor) |
  | `cursor(token)` | Только особые сценарии: передача токена пагинации между процессами/по сети |
  | `includeExpired([true])` | Включать ли просроченные, но ещё не очищенные записи |
  | `count()` | Подсчёт подходящих записей |
  | `first()` | Вернуть первую запись (не влияет на limit исходного builder) |

  Результат запроса `QueryResult`: для обычной пагинации используйте `hasMore` / `hasPrev` + `next()` / `prev()`; `nextCursorToken` / `prevCursorToken` — только для кросс-энд передачи и особых сценариев (использование как у табличных запросов).

- **Исследование и управление (Discovery & Management)**
  ```dart
  // Перечислить только имена ключей (без value); опционально prefix / limit / offset
  final keys = await db.kv.getKeys(prefix: 'setting_');
  final pageKeys = await db.kv.getKeys(
    prefix: 'setting_',
    limit: 100,
    offset: 0,
  );

  // Подсчитать общее количество ключей в текущем пространстве
  final count = await db.kv.count();

  // Проверить существование ключа и срок его действия
  final exists = await db.kv.exists('config_cache');

  // Зонд памяти (синхронно, только при попадании в кэш — см. [Зонд памяти и синхронный поиск (peek)](#query-peek))
  final theme = db.kv.peekGet('theme') ?? await db.kv.get('theme');
  if (db.kv.peekExists('config_cache')) { /* ... */ }

  // Очистить все данные KV в текущем пространстве
  await db.kv.clear();
  ```

- **Управление жизненным циклом (TTL)**
  Проверка или обновление настроек срока действия для существующих ключей:
  ```dart
  // Получить оставшуюся длительность
  Duration? ttl = await db.kv.getTtl('token');

  // Обновить TTL для существующего ключа (истекает через 7 дней)
  await db.kv.setTtl('token', Duration(days: 7));
  ```

- **Реактивное наблюдение (Reactive Watch)**
  ```dart
  // Наблюдение за отдельным ключом
  db.kv.watch<int>('unread_count').listen((count) => print(count));

  // Наблюдение за снимком нескольких ключей
  db.kv.watchValues(['theme', 'font_size']).listen((map) => print(map));
  ```

- **Глобальный доступ (isGlobal)**
  Все вышеперечисленные методы поддерживают необязательный параметр `isGlobal`: `true` для глобального пространства (общего для всех пространств), `false` (по умолчанию) для текущего изолированного пространства.


### <a id="bulk-operations"></a>Массовые операции (Bulk Operations)

ToStore предоставляет специализированные интерфейсы пакетной обработки, оптимизированные для высокой пропускной способности данных. Эти интерфейсы используют параллельное распределение задач и квантование времени (time-slicing) для обеспечения отзывчивости пользовательского интерфейса во время интенсивных операций записи.

| Метод | Основная цель | Требования к данным | Особенности |
| :--- | :--- | :--- | :--- |
| `batchInsert` | Массовая вставка записей | Должна содержать все поля, не допускающие null | Чистая вставка, максимальная производительность |
| `batchUpsert` | Умная синхронизация (Upsert) | **Должна содержать все поля, не допускающие null** | Полная синхронизация, идентификация по первичному ключу или уникальному полю |
| `batchUpdate` | Массовое обновление записей | **Первичный ключ или уникальное поле** + Поля для обновления | Частичное обновление существующих записей |

- **Массовая вставка (batchInsert)**
  ```dart
  await db.batchInsert('users', [
    {'username': 'user1', 'email': '1@ex.com'},
    {'username': 'user2', 'email': '2@ex.com'},
  ]);
  ```

- **Интеллектуальная массовая синхронизация (batchUpsert)**
  Автоматически определяет "вставку" или "обновление" на основе первичного ключа или уникальных полей. Часто используется для полной синхронизации данных.
  > [!IMPORTANT]
  > **Требования к данным**: Поскольку может быть инициирована вставка, `batchUpsert` требует, чтобы каждая запись содержала все поля, не допускающие null (`nullable: false`).

- **Высокопроизводительное массовое обновление (batchUpdate)**
  Специально для обновления существующих записей. Каждая запись должна включать первичный ключ или уникальное поле в качестве идентификатора, а также поля, которые необходимо изменить.
  > [!TIP]
  > **Частичные обновления**: `batchUpdate` изменяет только предоставленные поля и не требует наличия всех полей, не допускающих null, что делает его идеальным для инкрементальных обновлений.
  ```dart
  await db.batchUpdate('users', [
    {'username': 'john', 'age': 27}, // Идентификация по уникальному полю 'username' и обновление 'age'
    {'id': '1002', 'status': 'active'}, // Также можно использовать первичный ключ напрямую
  ]);
  ```

> [!TIP]
> Вы можете установить `allowPartialErrors: true`, чтобы ошибки в отдельных записях (например, нарушение ограничения уникальности) не приводили к отклонению всей массовой операции.


### <a id="recovery-durability"></a>Гарантия восстановления записи (Recovery Durability)

ToStore позволяет гибко управлять уровнем самовосстановления на **момент возврата результата операции записи (завершение `await`)**:

| Уровень | Гарантия восстановления при ответе | Сценарии применения и характеристики |
| :--- | :--- | :--- |
| **`RecoveryDurability.standard`**<br>*(Рекомендуется по умолчанию)* | **Защита от сбоев до ответа** | Защита от аварийных завершений приложения, необработанных исключений и принудительного завершения процесса системой (OOM). Сочетает сверхвысокую пропускную способность с повседневной надежностью. |
| **`RecoveryDurability.durable`** | **Защита от отключения питания до ответа** | Принудительная синхронизация с физическим накопителем перед возвратом. Гарантирует полное самовосстановление даже при внезапном отключении питания или панике ядра. Идеально для финансовых транзакций и критических данных. |
| **`RecoveryDurability.async`** | **Максимальная скорость (асинхронное сохранение)** | Помещается в очередь в памяти и немедленно возвращает результат; после возврата ответа при малых объемах данных окно потери обычно составляет лишь **несколько миллисекунд**. Идеально для массового сбора логов и метрик. |

> [!NOTE]
> Обычные операции записи уже имеют гарантию восстановления до возврата результата (по умолчанию: `RecoveryDurability.standard`), а при крупных изменениях схемы, `backup()` и `close()` движок автоматически выполняет сброс данных. **Не** вызывайте `db.flush()` после обычных операций insert/update/delete или KV; если для отдельной записи нужна защита от отключения питания, используйте `durability: RecoveryDurability.durable`.

#### 1. Глобальная конфигурация по умолчанию
Настройте уровень восстановления по умолчанию для всего экземпляра в `DataStoreConfig`:
```dart
final db = await ToStore.open(
  config: DataStoreConfig(
    defaultRecoveryDurability: RecoveryDurability.standard, // По умолчанию: защита от сбоев до ответа
  ),
);
```

#### 2. Гибкое переопределение на уровне операций
Все операции записи в структурированные таблицы, пакетные операции, цепочечные обновления/удаления и **хранилище Ключ-Значение (KV)** поддерживают индивидуальное указание через параметр `durability`:

```dart
// 1. Операции со структурированными таблицами
await db.insert('orders', orderData, durability: RecoveryDurability.durable); // Критический заказ: защита от отключения питания
await db.batchInsert('logs', logList, durability: RecoveryDurability.async); // Массовые логи: сверхбыстрая асинхронная запись

// 2. Цепочечные обновления и удаления
await db.update('users', {'status': 'active'})
  .where('id', '=', userId)
  .durability(RecoveryDurability.durable);

// 3. Хранилище Ключ-Значение (KV)
await db.setValue('token', tokenVal, durability: RecoveryDurability.standard);
await db.kv.set('session_id', 'xyz', durability: RecoveryDurability.async);
await db.kv.setMany(settingsMap, durability: RecoveryDurability.durable);
```


### <a id="hybrid-advanced"></a>Векторный, полнотекстовый и гибридный поиск

Полнотекстовый поиск BM25, поиск по плотным векторам (приближённый поиск сходства ближайших соседей) и нейросетевой разреженный поиск используют одну цепочку запроса (`matchText` / `matchVector` / `matchSparse`), обеспечивая единый гибридный поиск без отдельной векторной базы данных или полнотекстового движка. Их можно сочетать со структурированными условиями в той же цепочке или сливать несколько ветвей отзыва (`weightedScore` или Reciprocal Rank Fusion, RRF) для LLM RAG, памяти агентов и локальных баз знаний. Оценки и диагностика каналов возвращаются в `QueryResult.retrieval` и выровнены 1:1 со строками `data`. Если нужны только первичные ключи и оценки, предпочитайте `.select(['id'])` (или имя поля PK), чтобы движок не материализовал полные строки таблицы — иначе гибридный поиск загружает целые записи (включая крупные embedding) и пропускная способность может резко упасть. Для выделенного ANN без фильтров и слияния `db.vectorSearch(...)` возвращает `List<VectorSearchResult>` (первичный ключ + оценка) по тому же основному пути поиска.

**Какой индекс выбрать**:

| Индекс | Сильные стороны | Типичные сценарии |
| :--- | :--- | :--- |
| Обычный индекс (B-tree) | Равенство / префикс / диапазон поля | Фильтры статуса, PK/FK, сортировка и JOIN |
| Полнотекстовый индекс (BM25, `IndexType.text`) | Совпадения слов/термов внутри текста (без embedding) | Поиск в приложении, память агентов, точный терм-канал для RAG |
| Плотный векторный индекс (`IndexType.vector`) | Семантический поиск сходства и перефраз | Семантический поиск, векторный поиск, общие соседи RAG |
| Нейросетевой разреженный индекс (`IndexType.sparse`) | Взвешенная разреженная семантика, более интерпретируемо | Разреженный поиск; смесь с полнотекстом / плотным |
| Гибрид (несколько путей в одной цепочке) | Точное совпадение ключевых слов + семантическое покрытие | Продакшен LLM RAG, локальные базы знаний и гибридный поиск |

**Видимость поиска**: После успешного insert/update/delete обычные, полнотекстовые и разреженные индексы сразу доступны для поиска. Видимость векторного поиска задаётся через `ReadConsistency` (параметр `consistency` на запрос или глобально `DataStoreConfig.defaultVectorReadConsistency`, по умолчанию `auto`): после редких или небольших записей новые векторы остаются сразу доступны; при устойчивой высокой частоте записи или крупных пакетах `auto` приоритезирует пропускную способность поиска, а новые данные становятся видимы после фоновой синхронизации. Используйте `strong`, если каждая свежая запись должна быть сразу доступна, или `eventual` — если нужен только уже синхронизированный индекс.

```dart
await db.createTables([
  const TableSchema(
    name: 'documents',
    primaryKeyConfig: PrimaryKeyConfig(
      name: 'id',
      type: PrimaryKeyType.timestampBased,
    ),
    fields: [
      FieldSchema(name: 'content', type: DataType.text, nullable: false),
      FieldSchema(
        name: 'category',
        type: DataType.text,
        nullable: false,
        createIndex: true,
      ),
      FieldSchema(
        name: 'features',
        type: DataType.sparse, // Neural sparse vector
        nullable: false,
      ),
      FieldSchema(
        name: 'embedding',
        type: DataType.vector, // Dense vector
        nullable: false,
        vectorConfig: VectorFieldConfig(
          dimensions: 128, // Written and queried vectors must match this width
        ),
      ),
    ],
    indexes: [
      IndexSchema(fields: ['content'], type: IndexType.text), // Полнотекстовый индекс (лексический)
      IndexSchema(fields: ['features'], type: IndexType.sparse), // Neural sparse index
      IndexSchema(
        fields: ['embedding'],
        type: IndexType.vector, // Dense vector index
        vectorConfig: VectorIndexConfig(
          indexType: VectorIndexType.ngh, // NGH: ToStore built-in dense index
          distanceMetric: VectorDistanceMetric.cosine,
        ),
      ),
    ],
  ),
]);

final queryVector =
    VectorData.fromList(List.generate(128, (i) => i * 0.01));
final querySparse = SparseVectorData.fromMap({12: 0.8, 45: 0.6, 90: 0.3});

// 1) Полнотекстовый поиск (встроенная многоязычная токенизация; внешние токенизаторы и словари не требуются)
//    - TextQuery.text: поиск по произвольному тексту (например, строка поиска); движок автоматически
//      токенизирует запрос и сопоставляет токены по `operator` (`or` по умолчанию / `and`)
final textHits = await db
    .query('documents')
    .select(['id'])
    .matchText('content', TextQuery.text('distributed kernel storage'))
    .limit(5);

//    - TextQuery.terms / termsWeighted: точное сопоставление по единицам (каждый элемент должен
//      совпасть целиком — идеально для точных ключевых слов, версий, символов и весов)
final exactHits = await db
    .query('documents')
    .select(['id'])
    .matchText('content', TextQuery.terms(['ToStore-v3.6.5', 'C++']))
    .limit(5);

// 2) Neural sparse retrieval
final sparseHits = await db
    .query('documents')
    .select(['id'])
    .matchSparse('features', querySparse, minScore: 0.30)
    .limit(5);

// 3) Dense vector ANN (default searchDepth = 50)
final result = await db
    .query('documents')
    .select(['id'])
    .matchVector('embedding', queryVector, minScore: 0.40)
    .limit(5);

for (var i = 0; i < result.data.length; i++) {
  final record = result.data[i];
  final entry = result.retrieval?.entries[i];
  print('pk=${record['id']}, score=${entry?.score}, '
      'rawScore=${entry?.rawScore}, distance=${entry?.meta?['distance']}');
}

// 4) Structured filter + vector (AND)
final filtered = await db
    .query('documents')
    .whereEqual('category', 'tech')
    .matchVector('embedding', queryVector, minScore: 0.40)
    .limit(5);

// 5) Multi-way fusion: text + sparse + vector (default weightedScore)
final fused = await db
    .query('documents')
    .matchText('content', TextQuery.text('distributed storage'), weight: 0.4)
    .matchSparse('features', querySparse, weight: 0.3, minScore: 0.20)
    .matchVector('embedding', queryVector, weight: 0.6, minScore: 0.40)
    .limit(10);
print('fusion=${fused.retrieval?.fusionMethod}'); // weightedScore

// Opt into rank-only fusion (relative scores — not absolute relevance bands)
final fusedRrf = await db
    .query('documents')
    .matchText('content', TextQuery.text('distributed storage'), weight: 0.4)
    .matchVector('embedding', queryVector, weight: 0.6, minScore: 0.40)
    .fusionMethod(RetrievalFusionMethod.rrf)
    .limit(10);
print('fusion=${fusedRrf.retrieval?.fusionMethod}'); // rrf

// Dedicated ANN (PK + score only; no query chain / fusion)
final ann = await db.vectorSearch(
  'documents',
  fieldName: 'embedding',
  queryVector: queryVector,
  topK: 5,
  minScore: 0.40,
);
```

**Сопоставление каналов и схемы**:

| Канал | Тип поля | Индекс | API запроса | Значение запроса |
| :--- | :--- | :--- | :--- | :--- |
| Полнотекст (лексический) | `DataType.text` | `IndexType.text` | `matchText` / `orMatchText` | `TextQuery.text` / `terms` / `termsWeighted` |
| Нейросетевой разреженный | `DataType.sparse` | `IndexType.sparse` | `matchSparse` / `orMatchSparse` | `SparseVectorData` |
| Плотный вектор | `DataType.vector` | `IndexType.vector` | `matchVector` / `orMatchVector` | `VectorData` и др. |

**Конфигурация плотных векторов** (`VectorFieldConfig`, `VectorIndexConfig`):

- `dimensions`: должна совпадать с фактической шириной записываемого embedding
- `indexType`: идентификатор плотного алгоритма; сейчас `ngh`
- `distanceMetric`: метрика сходства на стороне индекса (построение и поиск); `cosine` типична для семантических embedding, `l2` — для евклидова расстояния, `innerProduct` — для скалярного произведения. После записи данных изменение обычно требует перестройки векторного индекса.

**Параметры цепочечного поиска** (каждый `match*` / `orMatch*`, а также `limit` в цепочке):

- Текст
  - Встроенная многоязычная токенизация из коробки охватывает языки с пробелами, CJK/кану/хангыль и беспробельные письменности Юго-Восточной Азии — внешние токенизаторы и словари не требуются.
  - Необязательный `TextIndexConfig` в `IndexSchema` (`textConfig`; изменения сразу применяются к новым записям и запросам без перестройки существующих индексов):
    - `emitCjkUnigrams` (по умолчанию `false`): дополнительно индексирует отдельные символы CJK внутри многосимвольных последовательностей (включайте только при необходимости поиска по одному иероглифу; изолированные одиночные символы индексируются всегда)
    - `foldDiacritics` (по умолчанию `false`): приводит латинские диакритические знаки к базовым ASCII-буквам (например, `café` → `cafe`, `über` → `uber`)
  - `TextQuery.text(String)` — **Поиск по произвольному тексту** (например, строка поиска): движок автоматически токенизирует запрос и сопоставляет по `operator` (`or` по умолчанию: любой токен с ранжированием по релевантности; `and`: все токены). Поддерживает нормализацию регистра/полноширинных символов и составных токенов (`C++`, `.NET`, `AT&T`, `$100`, `alice@example.com`, `ToStore-v3.6.5`, `1920*1080`, `37°C`).
  - `TextQuery.terms(List<String>)` / `termsWeighted(List<TextTerm>)` — **Точное сопоставление по единицам и с весами**: каждый элемент рассматривается как неделимая единица (все его части должны совпасть вместе — идеально для точных слов, символов, версий и весов вроде `C++`, `.NET`, `ToStore-v3.6.5`, `alice@example.com`). Несколько элементов объединяются через `operator` (`or` / `and`).
  - `operator`: `or` (по умолчанию; любой токен/элемент) или `and` (каждый токен/элемент должен совпасть, затем ранжирование)
- Разреженный
  - `SparseVectorData` / `SparseVectorData.fromMap(...)`: разреженный вектор запроса
  - Веса на стороне документа предпочтительно в `(0, 1]`
- Вектор
  - `field` / `vector`: целевое поле и вектор запроса
  - `searchDepth`: `>= 1`, по умолчанию `50`; большие значения обычно повышают recall и задержку; приближённый поиск ближайших соседей — **не** гарантированный recall@K
  - `distanceThreshold`: верхний порог расстояния
  - `consistency`: `ReadConsistency` (`auto` / `strong` / `eventual`); если не указан → `DataStoreConfig.defaultVectorReadConsistency`
- Общие
  - `weight`: вес многоканального слияния; по умолчанию `1.0`
  - `minScore`: нижний порог релевантности
  - `limit`: число результатов (topK)
  - `.fusionMethod(...)`: для многоканального по умолчанию `weightedScore`; можно переключить на `rrf`

**Заметки о результате и оценке** (`QueryResult` / `VectorSearchResult`):

- Бизнес-записи в `data`; оценки и сведения о каналах в `retrieval.entries`, выровнены **1:1** с `data`. Если нужны только первичные ключи и оценки, предпочитайте `.select(['id'])`.
- `score` (нормализованная оценка релевантности, `0.0 ~ 1.0`): единая релевантность для текста, разреженного и векторного поиска (`выше` = релевантнее). Точное векторное самосовпадение даёт `1.0`. Используйте `minScore`, чтобы сохранять сильные попадания и отбрасывать слабые. Многоканальное слияние `weightedScore` по умолчанию сохраняет сильное одноканальное попадание; текст и разреженный остаются в `[0.0, 1.0)`.
- `rawScore`: ненормализованная физическая метрика — косинус / скалярное произведение / L2 / текстовый impact. Читайте `rawScore` / `distance`, когда нужна исходная метрика.
- `entry.meta['distance']`: ANN-расстояние на векторных каналах (`ниже` = ближе).
- `retrieval.fusionMethod`: `null` для одноканального отзыва; многоканальный по умолчанию `weightedScore` (переключается через `.fusionMethod(RetrievalFusionMethod.rrf)`).
- Верхнеуровневый `db.vectorSearch(...)` возвращает `List<VectorSearchResult>` (`primaryKey` / `score` / `rawScore` / `distance`) для выделенного ANN. Опциональный `minScore` использует тот же порог релевантности, что и `matchVector` (может вернуть меньше, чем `topK`).

**Оценка релевантности (`score`) и эталон порогов** (одноканальная и многоканальная `weightedScore`; не для `rrf`). Для типичных embedding (**размерность ≥ 128**); при более низкой размерности слабые соседи могут получать высокий score — при необходимости повысьте `minScore` или используйте `rawScore`:

| Релевантность (`score`) | Базовый смысл и типичные сценарии |
| :--- | :--- |
| `>= 0.85` | Совпадение той же сущности (проверка лица, биометрия, точная дедупликация) |
| `>= 0.70` | Высокоуверенное семантическое совпадение (ключевые факты, точный Q&A) |
| `>= 0.40` | Базовая семантическая релевантность (общий RAG, антигаллюцинации базы знаний) |
| `>= 0.30` | Широкий первичный recall (нечёткий поиск, пул кандидатов до rerank) |
| `< 0.30` | Слабая связь или фоновый шум |

Настраивайте канальный `minScore` по необходимости, чтобы отсекать попадания с низкой релевантностью.

### <a id="ttl-config"></a>TTL на уровне таблицы (автоматический срок действия на основе времени)

Для журналов, телеметрии, событий и других данных, срок действия которых истекает со временем, вы можете определить TTL на уровне таблицы через `ttlConfig`. Движок автоматически очистит просроченные записи в фоновом режиме:

```dart
const TableSchema(
  name: 'event_logs',
  fields: [
    FieldSchema(
      name: 'created_at',
      type: DataType.datetime,
      nullable: false,
      createIndex: true,
      defaultValueType: DefaultValueType.currentTimestamp,
    ),
  ],
  ttlConfig: TableTtlConfig(
    ttlMs: 7 * 24 * 60 * 60 * 1000, // Хранить 7 дней
    // Обязательно для новых таблиц / при первом включении TTL:
    // 1) DataType.datetime  2) nullable: false
    // 3) DefaultValueType.currentTimestamp
    sourceField: 'created_at',
  ),
);
```

### <a id="capacity-eviction"></a>Вытеснение по ёмкости (FIFO / LRU)

Ограничивает, сколько записей хранит таблица, по количеству и/или приблизительному размеру. Независимо от TTL — можно включить оба. Лишние строки удаляются автоматически в фоне.

```dart
// FIFO (по умолчанию): вытеснять самые старые по первичному ключу.
// Не задавайте sourceField (кроме PrimaryKeyType.none).
capacityConfig: CapacityConfig(
  maxEntries: 10000,
  // maxBytes: 50 * 1024 * 1024, // необязательный лимит размера
  policy: CapacityEvictionPolicy.fifo,
),

// LRU: sourceField обязателен (datetime, non-null, currentTimestamp).
// Обновляйте поле, когда запись должна считаться недавно использованной.
capacityConfig: CapacityConfig(
  maxEntries: 10000,
  policy: CapacityEvictionPolicy.lru,
  sourceField: 'last_active_at',
),
```

- Задайте хотя бы один из `maxEntries` / `maxBytes`.
- FIFO + `PrimaryKeyType.none` также требует `sourceField` (те же правила datetime).

Для существующей таблицы ёмкость можно включить, изменить или отключить во время работы (без переоткрытия БД):

```dart
// Включить / обновить
await db.updateSchema('recent_events').setCapacityConfig(
  CapacityConfig(
    maxEntries: 10000,
    policy: CapacityEvictionPolicy.lru,
    sourceField: 'last_active_at',
  ),
);

// Отключить (строки сохраняются; удаления по ёмкости прекращаются)
await db.updateSchema('recent_events').disableCapacity();
```

Ёмкость KV задаётся при открытии БД через `DataStoreConfig` (не в каждом `kv.set`):
- `kvCapacityConfig`: лимит ключей **текущего пространства**
- `globalKvCapacityConfig`: лимит **глобального** KV
- Та же форма, что у табличного `CapacityConfig`, но без `sourceField`

```dart
final db = await ToStore.open(
  dbPath: '...',
  config: DataStoreConfig(
    kvCapacityConfig: CapacityConfig(
      maxEntries: 5000,
      policy: CapacityEvictionPolicy.lru,
    ),
    globalKvCapacityConfig: CapacityConfig(
      maxEntries: 2000,
      policy: CapacityEvictionPolicy.fifo,
    ),
  ),
);
```

### Интеллектуальное хранилище (Upsert)
ToStore решает, обновлять или вставлять запись, на основе первичного ключа или уникального поля, включенного в `data`. `where` здесь не поддерживается; цель конфликта определяется самими данными.

```dart
// По первичному ключу
final result = await db.upsert('users', {
  'id': 1,
  'username': 'john',
  'email': 'john@example.com',
});

// По уникальному полю (запись должна содержать все поля, участвующие в ограничении уникальности, плюс обязательные поля)
await db.upsert('users', {
  'username': 'john',
  'email': 'john@example.com',
  'age': 26,
});

// Массовый upsert (поддерживает атомарный режим или режим частичного успеха)
// allowPartialErrors: true означает, что некоторые строки могут не выполниться, в то время как другие пройдут успешно
final batchResult = await db.batchUpsert('users', [
  {'username': 'a', 'email': 'a@example.com'},
  {'username': 'b', 'email': 'b@example.com'},
], allowPartialErrors: true);
```


### <a id="query-advanced"></a>Расширенные запросы

ToStore предоставляет API декларативных цепочек запросов с гибкой обработкой полей и сложными связями между несколькими таблицами.

#### 1. Выбор поля (`select`)
Метод `select` определяет, какие поля возвращаются. Если вы его не вызываете, все поля возвращаются по умолчанию.
- **Псевдонимы**: поддерживает синтаксис `field as alias` (без учета регистра) для переименования ключей в наборе результатов.
- **Поля с указанием таблицы**: при объединении нескольких таблиц `table.field` позволяет избежать конфликтов имен.
- **Смешивание агрегаций**: объекты `Agg` можно размещать непосредственно внутри списка `select`.

```dart
final results = await db.query('orders')
    .select([
      'orders.id',
      'users.name as customer_name',
      'orders.amount',
      Agg.count('id', alias: 'total_items')
    ])
    .join('users', 'orders.user_id', '=', 'users.id')
    .where('orders.amount', '>', 1000)
    .limit(20);
```

#### 2. Присоединяется (`join`)
Поддерживает стандарт `join` (внутреннее соединение), `leftJoin` и `rightJoin`.

#### 3. Умные соединения на основе внешнего ключа (рекомендуется)
Если `foreignKeys` правильно определены в `TableSchema`, вам не нужно писать условия соединения вручную. Механизм может разрешать ссылочные отношения и автоматически генерировать оптимальный путь JOIN.

- **`joinReferencedTable(tableName)`**: автоматически присоединяется к родительской таблице, на которую ссылается текущая таблица.
- **`joinReferencingTable(tableName)`**: автоматически объединяет дочерние таблицы, ссылающиеся на текущую таблицу.

```dart
// Assume posts defines a foreign key to users
final posts = await db.query('posts')
    .joinReferencedTable('users') // Automatically resolves to ON posts.user_id = users.id
    .select(['posts.title', 'users.username'])
    .limit(20);
```

---

### <a id="aggregation-stats"></a>Агрегация, группировка и статистика (Agg & GroupBy)

#### 1. Агрегация (`Agg` фабрика)
Агрегатные функции вычисляют статистику по набору данных. С помощью параметра `alias` вы можете настроить имена полей результатов.

| Метод | Цель | Пример |
| :--- | :--- | :--- |
| `Agg.count(field)` | Подсчет ненулевых записей | `Agg.count('id', alias: 'total')` |
| `Agg.sum(field)` | Сумма значений | `Agg.sum('amount', alias: 'total_price')` |
| `Agg.avg(field)` | Среднее значение | `Agg.avg('score', alias: 'average_score')` |
| `Agg.max(field)` | Максимальное значение | `Agg.max('age')` |
| `Agg.min(field)` | Минимальное значение | `Agg.min('price')` |

> [!TIP]
> **Два распространенных стиля агрегирования**
> 1. **Методы быстрого доступа (рекомендуются для отдельных метрик)**: вызов непосредственно в цепочке и немедленное получение обратно вычисленного значения.
> `num? totalAge = await db.query('users').sum('age');`
> 2. **Встроено в `select` (для нескольких метрик или группировки)**: передать объекты `Agg` в список `select`.
> `final stats = await db.query('orders').select(['status', Agg.sum('amount')]).groupBy(['status']);`

#### 2. Группировка и фильтрация (`groupBy` / `having`)
Используйте `groupBy` для категоризации записей, затем `having` для фильтрации агрегированных результатов, аналогично поведению SQL HAVING.

```dart
final stats = await db.query('orders')
    .select([
      'status',
      Agg.sum('amount', alias: 'sum_amount'),
      Agg.count('id', alias: 'order_count')
    ])
    .groupBy(['status'])
    // having accepts a QueryCondition used to filter aggregated results
    .having(QueryCondition().where(Agg.sum('amount'), '>', 5000))
    .limit(10);
```

#### 3. Вспомогательные методы запроса
- **`exists()` (высокая производительность)**: проверяет, совпадает ли какая-либо запись. В отличие от `count() > 0`, он выполняет короткое замыкание, как только будет найдено одно совпадение, что отлично подходит для очень больших наборов данных.
- **`count()`**: эффективно возвращает количество совпадающих записей.
- **`first()`**: удобный метод, эквивалентный `limit(1)` и возвращающий первую строку непосредственно как `Map`.
- **`distinct([fields])`**: дедупликация результатов. Если указаны `fields`, уникальность рассчитывается на основе этих полей.

```dart
// Efficient existence check
if (await db.query('users').whereEqual('email', 'test@test.com').exists()) {
  print('Email is already registered');
}

// Get a deduplicated city list
final cities = await db.query('users').distinct(['city']);
```

#### <a id="query-condition"></a>4. Сложная логика с `QueryCondition`
`QueryCondition` — это основной инструмент ToStore для вложенной логики и построения запросов в скобках. Когда простых связанных вызовов `where` недостаточно для таких выражений, как `(A AND B) OR (C AND D)`, можно использовать этот инструмент.

- **`condition(QueryCondition sub)`**: открывает вложенную группу `AND`.
- **`orCondition(QueryCondition sub)`**: открывает вложенную группу `OR`.
- **`or()`**: меняет следующий соединитель на `OR` (по умолчанию `AND`)

##### Пример 1: смешанные условия ИЛИ
Эквивалентный SQL: `WHERE is_active = true AND (role = 'admin' OR fans >= 1000)`

```dart
final subGroup = QueryCondition()
    .whereEqual('role', 'admin')
    .or()
    .whereGreaterThanOrEqualTo('fans', 1000);

final results = await db.query('users')
    .whereEqual('is_active', true)
    .condition(subGroup);
```

##### Пример 2: повторно используемые фрагменты условий
Вы можете один раз определить повторно используемые фрагменты бизнес-логики и объединить их в разных запросах:

```dart
final hotUser = QueryCondition().whereGreaterThan('fans', 5000);
final recentLogin = QueryCondition().whereGreaterThan('last_login', '2024-01-01');

final targetUsers = await db.query('users')
    .condition(hotUser)
    .condition(recentLogin);
```


#### <a id="streaming-query"></a>5. Потоковый запрос
Подходит для очень больших наборов данных, когда вы не хотите загружать все в память сразу. Результаты можно обрабатывать по мере их считывания.

```dart
db.streamQuery('users').listen((data) {
  print('Processing one record: $data');
});
```

#### <a id="reactive-query"></a>6. Реактивный запрос
Метод `watch()` позволяет отслеживать результаты запроса в режиме реального времени. Он возвращает `Stream` и автоматически повторно запускает запрос при каждом изменении соответствующих данных в целевой таблице.
- **Автоматическое устранение дребезга**: встроенное интеллектуальное устранение дребезжания позволяет избежать избыточных всплесков запросов.
- **Синхронизация пользовательского интерфейса**: естественно работает с Flutter `StreamBuilder` для списков, обновляемых в реальном времени.

```dart
// Simple listener
db.query('users').whereEqual('is_online', true).watch().listen((users) {
  print('Online user count changed: ${users.length}');
});

// Flutter StreamBuilder integration example
// Local UI refreshes automatically when data changes
StreamBuilder<List<Map<String, dynamic>>>(
  stream: db.query('messages').orderByDesc('id').limit(50).watch(),
  builder: (context, snapshot) {
    if (snapshot.hasData) {
      return ListView.builder(
        itemCount: snapshot.data!.length,
        itemBuilder: (context, index) => MessageTile(snapshot.data![index]),
      );
    }
    return CircularProgressIndicator();
  },
)
```

---

### <a id="query-cache"></a>Кэширование результатов запроса вручную (необязательно)

> [!IMPORTANT]
> **ToStore уже включает в себя эффективный многоуровневый интеллектуальный внутренний кэш LRU.**
> **Рутинное управление кэшем вручную не рекомендуется.** Учитывайте это только в особых случаях:
> 1. Дорогое полное сканирование неиндексированных данных, которые редко меняются.
> 2. Постоянные требования к сверхнизкой задержке даже для негорячих запросов.

- `useQueryCache([Duration? expiry])`: включить кеш и, при необходимости, установить срок действия.
- `noQueryCache()`: явно отключить кеш для этого запроса.
- `clearQueryCache()`: вручную аннулировать кэш для этого шаблона запроса.

```dart
final results = await db.query('heavy_table')
    .where('non_indexed_field', '=', 'value')
    .useQueryCache(const Duration(minutes: 10)); // Manual acceleration for a heavy query only
```


### <a id="query-pagination"></a>Запрос и эффективная пагинация

> [!TIP]
> **Всегда указывайте `limit` в качестве размера страницы**: Настоятельно рекомендуется явно задавать `limit` в каждом запросе. Если он опущен, движок по умолчанию ограничивает выборку 1000 записями, чтобы предотвратить единовременное чтение слишком большого объема данных.

ToStore поддерживает двухрежимную пагинацию. Для бесконечной прокрутки или подгрузки списков настоятельно рекомендуется использовать встроенную **бесшовную пагинацию по курсору**; для перехода на конкретную страницу достаточно использовать обычную пагинацию со смещением (offset):

#### 1. Базовая пагинация (режим Offset)
Подходит для сценариев с небольшим объемом данных (например, до 10 тысяч строк) или когда требуется точный переход на определенную страницу.

```dart
final result = await db.query('users')
    .orderByDesc('created_at')
    .offset(40) // Пропустить первые 40 строк
    .limit(20); // Взять 20 строк
```
> [!TIP]
> При очень больших значениях `offset` базе данных приходится сканировать и отбрасывать множество записей, из-за чего производительность падает линейно. Для глубокой пагинации или больших наборов данных рекомендуется использовать **режим курсора**.

#### 2. Пагинация по курсору (режим Cursor - рекомендуется)
Идеально подходит для больших наборов данных и бесконечной прокрутки. Благодаря фиксации начального положения текущего потока данных страницы, движок при переходе напрямую находит нужную позицию (seek), минуя необходимость сканировать и отбрасывать пройденные записи. Это обеспечивает стабильную и высокую скорость даже на очень глубоких страницах.

* **Автоматическое управление**: Задайте размер страницы через `limit` и просто вызывайте методы `next()` или `prev()` на полученном результате для перехода к соседним страницам — это самый простой и быстрый способ получить оптимальную производительность.
* **Смещение начальной точки**: Поддерживается сочетание с `.offset(N)` при первом запросе для определения начального окна, после чего последующие страницы запрашиваются прямым вызовом `next()`.

```dart
// 1. Выполнение первого запроса
final page1 = await db.query('users')
    .orderByDesc('id')
    .limit(20);

// 2. Получение следующей страницы
if (page1.hasMore) {
  final page2 = await page1.next(); 
  print('Количество записей на следующей странице: \${page2.data.length}');
  
  // 3. Получение предыдущей страницы
  if (page2.hasPrev) {
    final prevPage = await page2.prev();
    print('Данные предыдущей страницы: \${prevPage.data}');
  }
}
```

##### Расширенный сценарий: Пагинация без сохранения состояния на основе токенов (Token-based Cursor)
Для повседневной пагинации в приложении предпочитайте `next()` / `prev()` выше. Токены курсора используйте только для клиент-серверных API или при сериализации состояния пагинации между процессами/по сети:
* Первоначальный запрос возвращает строки `nextCursorToken` / `prevCursorToken`.
* Последующий запрос передаёт токен через `.cursor(token)` для seek.
* **Примечание**: `cursor` и `offset` взаимно исключают друг друга; установка одного очищает другой.


```dart
// Первоначальный запрос (например, на стороне сервера API)
final page1 = await db.query('users')
    .orderByDesc('id')
    .limit(20);

final String? nextToken = page1.nextCursorToken; // Этот токен сериализуется и возвращается клиенту

// Когда клиент запрашивает следующую страницу, передавая токен:
if (nextToken != null) {
  final page2 = await db.query('users')
      .orderByDesc('id')
      .limit(20)
      .cursor(nextToken); // Передача токена для точного позиционирования и чтения
}
```

| Особенность | Режим Offset | Режим Cursor |
| :--- | :--- | :--- |
| **Производительность запросов** | Падает по мере увеличения номера страницы | Стабильно высокая при любой глубине страниц |
| **Лучше всего подходит для** | Небольших наборов данных, точных переходов | **Огромных наборов данных, бесконечной прокрутки** |
| **Согласованность при изменениях** | Изменения в данных могут приводить к пропуску или дублированию строк | Исключает дублирование и пропуски из-за изменений данных |


### <a id="query-peek"></a>Зонд памяти и синхронный поиск (peek)

Для сценариев с экстремальными требованиями к пропускной способности и задержке ToStore предоставляет серию `peek` — чисто синхронный поиск в памяти, поглощающий всплески горячих чтений непосредственно в процессе: **на edge** — миллионы запросов чтения в секунду; **на серверах** с более мощным оборудованием — десятки миллионов на машину (см. [Бенчмарки](#performance)).

> [!NOTE]
> **Только кэш в памяти**: `peek` — чистый обход памяти без планирования. При промахе кэша немедленно возвращает пустое/`null`; движок не выполняет синхронный файловый I/O (избегая блокировки цикла событий при высокой конкуренции). Для полных персистентных результатов используйте `await query()` в приложении.

#### Методы peek
| Метод | Тип возврата | Описание |
| :--- | :--- | :--- |
| `peekFirst()` | `Map<String, dynamic>?` | Одна запись; `null` при промахе кэша |
| `peek()` | `QueryResult<T>` | `QueryResult` со списком `data` и метаданными пагинации (`hasMore`, курсоры и т.д.); данные только при попадании в кэш |
| `peekExists()` | `bool` | Синхронно проверяет наличие совпадающей записи в кэше |
| `peekCount()` | `int` | Синхронно считает совпадающие записи в кэше |
| `result.peekNext()` | `QueryResult<T>` | Синхронная следующая страница при кэшированном результате пагинации |
| `result.peekPrev()` | `QueryResult<T>` | Синхронная предыдущая страница при кэшированном результате пагинации |

#### Лучшая практика: сначала зонд памяти (Peek-Through)
```dart
// Одна запись: сначала зонд памяти, при промахе — стандартный асинхронный запрос
final q = db.query('users').where('id', '=', userId);
final user = q.peekFirst() ?? await q.first();

// Пагинированный зонд
final listQ = db.query('users').orderByDesc('id').limit(20);
var page = listQ.peek();
if (page.data.isEmpty) page = await listQ;

if (page.hasMore) {
  final next = page.peekNext(); // попадание в кэш: синхронная смена страницы
  if (next.data.isEmpty) await page.next();
}
```

#### Зонд KV (`db.kv`)

| Метод | Async-аналог | Описание |
| :--- | :--- | :--- |
| `peekGet(key)` | `get(key)` | Синхронная точечная проверка в памяти; просроченные ключи → `null` |
| `peekExists(key)` | `exists(key)` | Синхронная проверка существования в памяти |
| `db.kv.query().peek()` | `await db.kv.query()` | Синхронная пагинированная сонда (префикс / сортировка / limit) |
| `db.kv.query().peekFirst()` | `await db.kv.query().first()` | Синхронная сонда первой записи |

```dart
// Точечный: сначала зонд, при промахе — async
final theme = db.kv.peekGet('theme', isGlobal: true) ?? await db.kv.get('theme', isGlobal: true);

// Пагинированная KV-сонда
var page = db.kv.query().prefix('setting_').limit(20).peek();
if (page.data.isEmpty) page = await db.kv.query().prefix('setting_').limit(20);
```

> [!TIP]
> **Рекомендация**: Стандартные асинхронные запросы (`await query()`) обеспечивают долгосрочную стабильность и справедливость многозадачности через планирование событий; 100k+ QPS достаточно для большинства нагрузок. Серия `peek` предназначена для экстремальных пиков горячих чтений на уровне миллионов/десятков миллионов QPS на машину.


### <a id="foreign-keys"></a>Внешние ключи и каскадирование

Внешние ключи гарантируют ссылочную целостность и позволяют настраивать каскадные обновления и удаления. Отношения проверяются при записи и обновлении. Если включены каскадные политики, связанные данные обновляются автоматически, что снижает согласованность кода приложения.

```dart
await db.createTables([
  const TableSchema(
    name: 'users',
    primaryKeyConfig: PrimaryKeyConfig(name: 'id'),
    fields: [
      FieldSchema(name: 'username', type: DataType.text, nullable: false),
    ],
  ),
  TableSchema(
    name: 'posts',
    primaryKeyConfig: const PrimaryKeyConfig(name: 'id'),
    fields: [
      const FieldSchema(name: 'title', type: DataType.text, nullable: false),
      const FieldSchema(name: 'user_id', type: DataType.integer, nullable: false),
      const FieldSchema(name: 'content', type: DataType.text),
    ],
    foreignKeys: [
        ForeignKeySchema(
          name: 'fk_posts_user',
          fields: ['user_id'],              // Field in the current table
          referencedTable: 'users',         // Referenced table
          referencedFields: ['id'],         // Referenced field
          onDelete: ForeignKeyCascadeAction.cascade,  // Delete posts automatically when the user is deleted
          onUpdate: ForeignKeyCascadeAction.cascade,  // Cascade updates
        ),
    ],
  ),
]);
```


### <a id="query-operators"></a>Операторы запроса

Все условия `where(field, operator, value)` поддерживают следующие операторы (без учета регистра):

| Оператор | Описание | Пример / Производительность |
| :--- | :--- | :--- |
| `=` | Равно | `where('status', '=', 'val')` — **[Рекомендуется]** Поиск по индексу (Seek) |
| `!=`, `<>` | Не равно | `where('role', '!=', 'val')` — **[Осторожно]** Полное сканирование таблицы |
| `>` , `>=`, `<`, `<=` | Сравнение | `where('age', '>', 18)` — **[Рекомендуется]** Сканирование по индексу |
| `IN` | В списке | `where('id', 'IN', [...])` — **[Рекомендуется]** Поиск по индексу (Seek) |
| `NOT IN` | Не в списке | `where('status', 'NOT IN', [...])` — **[Осторожно]** Полное сканирование таблицы |
| `BETWEEN` | Диапазон | `where('age', 'BETWEEN', [18, 65])` — **[Рекомендуется]** Сканирование по индексу |
| `LIKE` | Соответствие шаблону (`%` = любые символы, `_` = один символ) | `where('name', 'LIKE', 'John%')` — **[Осторожно]** См. примечание ниже |
| `NOT LIKE` | Несоответствие шаблона | `where('email', 'NOT LIKE', '...')` — **[Осторожно]** Полное сканирование таблицы |
| `IS` | null | `where('deleted_at', 'IS', null)` — **[Рекомендуется]** Поиск по индексу (Seek) |
| `IS NOT` | Не null | `where('email', 'IS NOT', null)` — **[Осторожно]** Полное сканирование таблицы |

### Методы семантических запросов (рекомендуется)

Рекомендуется, чтобы избежать рукописных строк операторов и улучшить поддержку IDE.

#### 1. Сравнение
Используется для прямого числового или строкового сравнения.

```dart
db.query('users').whereEqual('username', 'John');           // Equal
db.query('users').whereNotEqual('role', 'guest');          // Not equal
db.query('users').whereGreaterThan('age', 18);             // Greater than
db.query('users').whereGreaterThanOrEqualTo('score', 60);  // Greater than or equal
db.query('users').whereLessThan('price', 100);             // Less than
db.query('users').whereLessThanOrEqualTo('quantity', 10);  // Less than or equal
db.query('users').whereTrue('is_active');                  // Is true
db.query('users').whereFalse('is_banned');                 // Is false
```

#### 2. Коллекция и ассортимент
Используется для проверки того, попадает ли поле в набор или диапазон.

```dart
db.query('users').whereIn('id', ['id1', 'id2']);                 // In list
db.query('users').whereNotIn('status', ['banned', 'pending']);   // Not in list
db.query('users').whereBetween('age', 18, 65);                   // In range (inclusive)
```

#### 3. Проверка нуля
Используется для проверки того, имеет ли поле значение.

```dart
db.query('users').whereNull('deleted_at');    // Is null
db.query('users').whereNotNull('email');      // Is not null
db.query('users').whereEmpty('nickname');     // Is null or empty string
db.query('users').whereNotEmpty('bio');       // Is not null and not empty
```

#### 4. Сопоставление с образцом
Поддерживает поиск по шаблонам SQL (`%` соответствует любому количеству символов, `_` соответствует одному символу).

```dart
db.query('users').whereLike('name', 'John%');                        // SQL-style pattern match
db.query('users').whereContains('bio', 'flutter');                   // Contains match (LIKE '%value%')
db.query('users').whereStartsWith('name', 'Admin');                  // Prefix match (LIKE 'value%')
db.query('users').whereEndsWith('email', '.com');                    // Suffix match (LIKE '%value')
db.query('users').whereContainsAny('tags', ['dart', 'flutter']);     // Fuzzy match against any item in the list
```

```dart
// Equivalent to: .where('age', '>', 18).where('name', 'like', '%John%')
final users = await db.query('users')
    .whereGreaterThan('age', 18)
    .whereLike('username', '%John%')
    .orderByDesc('age')
    .limit(20);
```

> [!CAUTION]
> **Руководство по производительности запросов (Индекс против полного сканирования)**
>
> В сценариях с большими данными (миллионы строк и более) следуйте этим принципам, чтобы избежать задержек в основном потоке и тайм-аутов запросов:
>
> 1. **Оптимизировано для индекса - [Рекомендуется]**:
>    *   **Семантические методы**: `whereEqual`, `whereGreaterThan`, `whereLessThan`, `whereIn`, `whereBetween`, `whereNull`, `whereTrue`, `whereFalse` и **`whereStartsWith`** (соответствие префикса).
>    *   **Операнды**: `=`, `>`, `<`, `>=`, `<=`, `IN`, `BETWEEN`, `IS null`, `LIKE 'prefix%'`.
>    *   *Пояснение: Эти операции обеспечивают сверхбыстрое позиционирование с использованием индексов. Для `whereStartsWith` / `LIKE 'abc%'` индекс все еще может выполнять сканирование диапазона префиксов.*
>
> 2. **Риски полного сканирования - [Осторожно]**:
>    *   **Неточное соответствие**: `whereContains` (`LIKE '%val%'`), `whereEndsWith` (`LIKE '%val'`), `whereContainsAny`.
>    *   **Запросы отрицания**: `whereNotEqual` (`!=`, `<>`), `whereNotIn` (`NOT IN`), `whereNotNull` (`IS NOT null`/`whereNotEmpty`).
>    *   **Несоответствие шаблона**: `NOT LIKE`.
>    *   *Пояснение: Вышеуказанные операции обычно требуют обхода всей области хранения данных, даже если индекс создан. Хотя влияние минимально на мобильных устройствах или небольших наборах данных, в сценариях распределенного анализа или данных сверхбольшого размера их следует использовать с осторожностью, сочетая с другими условиями индекса (например, сужение диапазона по ID или времени) и предложением `limit`.*

## <a id="distributed-architecture"></a>Распределенная архитектура

```dart
// Configure distributed nodes
final db = await ToStore.open(
  config: DataStoreConfig(
    distributedNodeConfig: const DistributedNodeConfig(
      enableDistributed: true,            // Enable distributed mode
      clusterId: 1,                       // Cluster ID
      centralServerUrl: 'https://127.0.0.1:8080',
      accessToken: 'b7628a4f9b4d269b98649129'
    )
  )
);

// Batch insert
await db.batchInsert('vector_data', [
  {'vector_name': 'face_2365', 'timestamp': DateTime.now()},
  {'vector_name': 'face_2366', 'timestamp': DateTime.now()},
  // ... efficient one-shot insertion of vector records
]);

// Stream and process large datasets
await for (final record in db.streamQuery('vector_data')
  .where('vector_name', '=', 'face_2366')
  .where('timestamp', '>=', DateTime.now().subtract(Duration(days: 30)))
  .stream) {
  // Process each result incrementally to avoid loading everything at once
  print(record);
}
```

Управление несколькими узлами обеспечивает ToStore Server.

## <a id="primary-key-examples"></a>Примеры первичных ключей

ToStore предоставляет несколько распределенных алгоритмов первичного ключа для различных бизнес-сценариев:

- **Последовательный первичный ключ** (`PrimaryKeyType.sequential`): `238978991`
- **Первичный ключ на основе временной метки** (`PrimaryKeyType.timestampBased`): `1306866018836946`
- **Первичный ключ с префиксом даты** (`PrimaryKeyType.datePrefixed`): `20250530182215887631`
- **Краткий первичный ключ** (`PrimaryKeyType.shortCode`): `9eXrF0qeXZ`

```dart
// Sequential primary key configuration example
await db.createTables([
  const TableSchema(
    name: 'users',
    primaryKeyConfig: PrimaryKeyConfig(
      type: PrimaryKeyType.sequential,
      sequentialConfig: SequentialIdConfig(
        initialValue: 10000,      // Starting value
        increment: 50,            // Step size
        useRandomIncrement: true, // Random step size to hide business volume
      ),
    ),
    fields: [/* field definitions */]
  ),
]);
```


## <a id="atomic-expressions"></a>Атомарные выражения

Система выражений обеспечивает типобезопасные обновления атомарных полей. Все вычисления выполняются атомарно на уровне базы данных, избегая одновременных конфликтов:

```dart
// Simple increment: balance = balance + 100
await db.update('accounts', {
  'balance': Expr.field('balance') + Expr.value(100),
}).where('id', '=', accountId);

// Complex calculation: total = price * quantity + tax
await db.update('orders', {
  'total': Expr.field('price') * Expr.field('quantity') + Expr.field('tax'),
}).where('id', '=', orderId);

// Multi-layer parentheses: finalPrice = ((price * quantity) + tax) * (1 - discount)
await db.update('orders', {
  'finalPrice': ((Expr.field('price') * Expr.field('quantity')) + Expr.field('tax')) *
                 (Expr.value(1) - Expr.field('discount')),
}).where('id', '=', orderId);

// Use functions: price = min(price, maxPrice)
await db.update('products', {
  'price': Expr.min(Expr.field('price'), Expr.field('maxPrice')),
}).where('id', '=', productId);

// Timestamp: updatedAt = now()
await db.update('users', {
  'updatedAt': Expr.now(),
}).where('id', '=', userId);
```

**Условные выражения (например, различие обновления и вставки в upsert)**: используйте `Expr.isUpdate()` / `Expr.isInsert()` вместе с `Expr.ifElse` или `Expr.when`, чтобы выражение оценивалось только при обновлении или только при вставке.

```dart
// Upsert: increment on update, set to 1 on insert
// The insert branch can use a plain literal; expressions are only evaluated on the update path
await db.upsert('counters', {
  'key': 'visits',
  'count': Expr.ifElse(
    Expr.isUpdate(),
    Expr.field('count') + Expr.value(1),
    1,
  ),
});

// Use Expr.when (single branch, otherwise null)
await db.upsert('orders', {
  'id': orderId,
  'updatedAt': Expr.when(Expr.isUpdate(), Expr.now(), otherwise: Expr.now()),
});
```

## <a id="transactions"></a>Транзакции

Транзакции обеспечивают атомарность нескольких операций: либо все завершается успешно, либо все откатывается, сохраняя согласованность данных.

**Характеристики транзакции**
- несколько операций либо все завершаются успешно, либо все откатываются
- незавершенная работа автоматически восстанавливается после сбоев
- успешные операции безопасно сохраняются

```dart
// Basic transaction - atomically commit multiple operations
final txResult = await db.transaction(() async {
  // Insert a user
  await db.insert('users', {
    'username': 'john',
    'email': 'john@example.com',
    'fans': 100,
  });

  // Atomic update using an expression
  await db.update('users', {
    'fans': Expr.field('fans') + Expr.value(50),
  }).where('username', '=', 'john');

  // If any operation fails, all changes are rolled back automatically
});

if (!txResult.hasErrors) {
  print('Транзакция успешно зафиксирована');
} else {
  print('Откат транзакции по следующим причинам:');
  for (final status in txResult.statuses) {
    if (status.type != ResultType.success) {
      print(' - [$status.codeKey}] $status.message}');
    }
  }
}

// Automatic rollback on error
final txResult2 = await db.transaction(() async {
  await db.insert('users', {
    'username': 'jane',
    'email': 'jane@example.com',
  });
  throw Exception('Business logic error'); // Trigger rollback
}, rollbackOnError: true);
```


### <a id="database-maintenance"></a>Администрирование и обслуживание

Следующие API охватывают администрирование, диагностику и обслуживание базы данных для разработки плагинов, панелей администратора и сценариев эксплуатации:

- **Управление столом**
  - `createTable(schema)`: создать одну таблицу вручную; полезно для загрузки модулей или создания таблицы времени выполнения по требованию.
  - `getTableSchema(tableName)`: получить информацию об определенной схеме; полезно для автоматической проверки или создания модели пользовательского интерфейса.
  - `getTableNames({isGlobal})`: список имён таблиц в глобальном инвентаре schema (пользовательские таблицы). Опционально `isGlobal`: `true` только глобальные, `false` только неглобальные, опустить = обе. Неглобальные схемы общие для пространств; изолируются только данные.
  - `getTableInfo(tableName)`: статистика рантайма (`totalRecordCount`, `totalTableDataSizeBytes`, `totalIndexDataSizeBytes`, `indexCount`, время создания, глобальность)
  - `clear(tableName)`: очистить все данные таблицы, безопасно сохранив схему, индексы и ограничения внутренних/внешних ключей.
  - `dropTable(tableName)`: полностью уничтожить таблицу и ее схему; не обратимый
- **Управление пространством**
  - `currentSpaceName`: узнать текущее активное пространство в реальном времени.
  - `listSpaces()`: вывести список всех выделенных пространств в текущем экземпляре базы данных.
  - `getSpaceInfo(useCache: true)`: локальные агрегаты пространства (`totalRecordCount`, размер данных таблиц/индексов). `useCache: false` для пересчёта из meta.
  - `deleteSpace(spaceName)`: удалить определенное пространство и все его данные, кроме `default` и текущего активного пространства.
- **Обнаружение экземпляров**
  - `config`: проверьте окончательный эффективный снимок `DataStoreConfig` для экземпляра.
  - `instancePath`: точно найдите каталог физического хранилища.
  - `getVersion()` / `setVersion(version)`: бизнес-определенный контроль версий для принятия решений о миграции на уровне приложения (а не версии ядра).
- **Техническое обслуживание**
  - `flush(mode: FlushMode.full)`: явно сбрасывает ожидающие записи в хранилище (**не требуется после обычных записей** — по умолчанию `RecoveryDurability.standard` уже гарантирует восстановление до возврата ответа, а при крупных изменениях схемы, `backup()` и `close()` движок управляет сбросом автоматически; используйте лишь в редких случаях, например после пакета записей `RecoveryDurability.async`). Режимы: `recovery` (самый быстрый; защита от сбоя приложения, без защиты от отключения питания), `recoveryDurable` (защита от отключения питания), `full` (по умолчанию, самый затратный; полная запись всех ожидающих данных таблиц и индексов на физическое хранилище).
  - `deleteDatabase()`: удалить все физические файлы и метаданные для текущего экземпляра; используйте с осторожностью
- **Диагностика**
  - `db.status.memory()`: проверка коэффициентов попадания в кеш, использования индексных страниц и общего распределения кучи.
  - `db.status.space()` / `db.status.table(tableName)`: проверка актуальной статистики и информации о состоянии пространств и таблиц.
  - `db.status.config()`: проверить текущий снимок конфигурации среды выполнения.
  - `db.status.migration(taskId)`: отслеживайте ход асинхронной миграции в режиме реального времени.

```dart

final spaces = await db.listSpaces();
final tableNames = await db.getTableNames();
final spaceInfo = await db.getSpaceInfo(useCache: false);
final tableSchema = await db.getTableSchema('users');
final tableInfo = await db.getTableInfo('users');

print('spaces: $spaces');
print('tables: $tableNames');
print(spaceInfo.toJson());
print(tableSchema?.toJson());
print(tableInfo?.toJson());

// Требуется только в редких случаях (например, после пакета записей с RecoveryDurability.async)
// await db.flush(mode: FlushMode.recovery);

final memoryInfo = await db.status.memory();
final configInfo = await db.status.config();
print(memoryInfo.toJson());
print(configInfo.toJson());
```


### <a id="backup-restore"></a>Резервное копирование и восстановление

Особенно полезно для однопользовательского локального импорта/экспорта, большой автономной миграции данных и отката системы после сбоя:

- **Резервное копирование (`backup`)**
  - `compress`: включать ли сжатие; рекомендуется и включено по умолчанию
  - `scope`: управляет диапазоном резервного копирования.
    - `BackupScope.database`: резервное копирование **всего экземпляра базы данных**, включая все пробелы и глобальные таблицы.
    - `BackupScope.currentSpace`: резервное копирование только **текущего активного пространства**, исключая глобальные таблицы.
    - `BackupScope.currentSpaceWithGlobal`: резервное копирование **текущего пространства и связанных с ним глобальных таблиц**, что идеально подходит для однопользовательской или однопользовательской миграции.
- **Восстановить (`restore`)**
  - `backupPath`: физический путь к пакету резервной копии.
  - `cleanupBeforeRestore`: следует ли автоматически стирать связанные текущие данные перед восстановлением; `true` рекомендуется избегать смешанных логических состояний.
  - `deleteAfterRestore`: автоматическое удаление исходного файла резервной копии после успешного восстановления.

```dart
// Example: export the full data package for the current user
final backupPath = await db.backup(
  compress: true,
  scope: BackupScope.currentSpaceWithGlobal,
);

// Example: restore from a backup package and clean up the source file automatically
final restored = await db.restore(
  backupPath,
  cleanupBeforeRestore: true,
  deleteAfterRestore: true,
);
```

### <a id="error-handling"></a>Коды состояния и обработка ошибок

В ToStore существует два канала для обратной связи по ошибкам и исключениям:

> [!NOTE]
> **Единая диагностическая база**: Независимо от того, возвращаются ли они через модель результата ответа (`statuses` в `DbResult`/`QueryResult`) или генерируются через критические исключения (`statuses` в `DbException`), все диагностические состояния единообразно основаны на структурированной системе **`ResultStatus`** и используют одни и те же коды состояния, что гарантирует согласованность.

1. Модель результата ответа (Result-based Response)
Для повседневных операций, таких как вставка, обновление, удаление, выборка, транзакции и изменение схемы таблицы во время выполнения. Эти операции **не вызывают исключений** при нарушении ограничений, сбоях валидации или недопустимых аргументах. Вместо этого ToStore упаковывает результаты с помощью `DbResult` или `QueryResult`, записывая всю диагностическую информацию в список состояний. Это гарантирует, что обычные ошибки бизнес-логики не нарушат работу базы данных.

- **`hasErrors`: Указывает, есть ли ошибки в текущей операции. В пакетных операциях или транзакциях, если присутствует хотя бы одна ошибка, это свойство принимает значение `true`.**
- **`statuses`: Подробный список всех диагностических записей `ResultStatus` для операции. Он поддерживает сопоставление порядка 1:1, что очень полезно для пакетных операций.**
- **`firstPrimaryKey`: Считывает физически сгенерированный первичный ключ напрямую во время одной операции вставки/записи без ручного разбора `statuses`.**
- **`ResultType`: Перечисление категорий состояния, удобное для ветвления кода и проверок (например, `isBusinessError`, `isDeveloperError`).**

2. Генерация исключений (Exception-based Throwing)
Для критических ошибок, вызванных невнимательностью разработчика или ошибками проектирования (например, сбой проверки схемы при `ToStore.open`, несоответствие версий движка, критическое повреждение при миграции данных и т. д.). В таких случаях ToStore генерирует `DbException` для остановки выполнения, призывая разработчика исправить проблему.

> [!WARNING]
> Рекомендации по разработке: Обычные бизнес-ошибки не должны вызывать исключений; они должны возвращаться в модели результата ответа во избежание сбоев в работе приложения.

---

### Примеры обработки ошибок и исключений

#### 1. Обработка ответа для одиночной записи

```dart
final result = await db.insert('users', {
  'username': 'john',
  'email': 'john@example.com',
});

if (result.hasErrors) {
  // Получить первый тип ошибки и описание
  print('Operation failed: [\${result.firstType.codeKey}] \${result.message}');
} else {
  print('Запись прошла успешно, первичный ключ: \${result.firstPrimaryKey}');
}
```

#### 2. Детализированная диагностика при пакетной записи

```dart
final batchResult = await db.batchInsert('users', [
  {'username': 'alice', 'email': 'alice@example.com'},
  {'username': 'bob', 'email': 'invalid-email-format'}, // Validation fails
]);

if (batchResult.hasErrors) {
  print('Пакетная операция частично завершилась ошибкой: успешно \${batchResult.successCount}, не удалось \${batchResult.failedCount}');
  
  for (final status in batchResult.statuses) {
    final int idx = status.index;
    
    if (status is ConstraintStatus) {
      print('Index [\$idx] Нарушение ограничения! Таблица! Таблица: \${status.tableName}, поля: \${status.fields}');
    } else if (status is InvalidArgumentStatus) {
      print('Index [\$idx] Ошибка аргумента! Параметр! Parameter: \${status.parameterName}, переданное значение: \${status.passedValue}');
    } else if (status.type != ResultType.success) {
      print('Index [\$idx] произошла ошибка: [\${status.codeKey}] \${status.message}');
    }
  }
}
```

#### 3. Критическая ошибка и перехват исключения инициализации (DbException)

```dart
try {
  // Initialize database with schemas that might have validation issues
  final db = await ToStore.open(schemas: appSchemas);
} on DbException catch (e) {
  print('❌ Критическое исключение базы данных! Сообщение об ошибке: \n\${e.message}');
  
  // Iterate through the detailed status list in the exception
  for (final status in e.statuses) {
    if (status is SchemaValidationStatus) {
      print('Сбой валидации схемы! Таблица! Таблица: \${status.tableName}, поле: \${status.field}, недопустимая конфигурация: \${status.wrongValue}');
    } else {
      print('Диагностическая информация: [\${status.codeKey}] \${status.message}');
    }
  }
}
```

Полный список типов ошибок, конечных кодов состояния, форматов сериализации JSON и сопоставлений полей см. в полной спецификации: [Спецификация автодиагностики и разрешения состояния ToStore ResultStatus](result_status_specification.md).

### <a id="logging-diagnostics"></a>Обратный вызов журнала и диагностика базы данных
ToStore может направлять журналы жизненного цикла базы данных обратно на бизнес-уровень через `ToStore.setLogConfig(...)`.

- Обратный вызов `onLog` получает все записи журнала `LogRecord`, которые проходят текущие фильтры `enableLog` и `logLevel`.
  - **LogLevel.error**: Произошла локальная ошибка, не влияющая на нормальную работу.
  - **LogLevel.critical**: Глобальная ошибка уровня катастрофы (например, переполнение диска, недостаток памяти, критический сбой миграции и т. д.), требующая ручного вмешательства. Рекомендуется настроить оповещения на этом уровне.
- Вызовите `ToStore.setLogConfig(...)` перед инициализацией, чтобы также были записаны журналы, созданные во время инициализации и автоматической миграции.

```dart
  // Настройка параметров журнала или обратного вызова
  ToStore.setLogConfig(
    enableLog: true,
    logLevel: debugMode ? LogLevel.debug : LogLevel.warn,
    logLabel: 'my_app_db', // Светло-серый заголовок вверху журнала для различения приложений или экземпляров баз данных,
    onLog: (log) {
      // В рабочей среде warn/error/critical можно отправлять в бэкенд или на платформу логирования
      // log.level соответствует уровню журнала (LogLevel.debug, info, warn, error, critical)
      // log.message соответствует обработанному тексту журнала
      // log.status соответствует базовому состоянию диагностики ResultStatus (содержит code и codeKey)
      if (!debugMode && (log.level == LogLevel.warn || log.level == LogLevel.error || log.level == LogLevel.critical)) {
        developer.log(log.message, name: 'my_app_db', time: log.timestamp);
      }
    },
  );

  final db = await ToStore.open();
```
## <a id="security-config"></a>Конфигурация безопасности

> [!WARNING]
> **Управление ключами**
>
> | Ключ | Назначение | Как изменить | Полная перезапись данных? |
> | :--- | :--- | :--- | :--- |
> | **`encodingKey`** | Ключ шифрования данных | Задать новое значение и снова вызвать `open` | **Да** (долго) |
> | **`encryptionKey`** | Ключ безопасности; защищает `encodingKey` | Вызвать `db.rotateEncryptionKey` во время работы | **Нет** (быстро) |
>
> Никогда не хардкодьте чувствительные ключи. Для привязки к устройству сохраните `encryptionKey` в Keychain / Keystore / защищённом анклаве ОС и передайте в движок.

```dart
final db = await ToStore.open(
  config: DataStoreConfig(
    encryptionConfig: EncryptionConfig(
      // Supported: none, xorObfuscation, chacha20Poly1305, aes256Gcm
      encryptionType: EncryptionType.chacha20Poly1305,

      // Data encryption key: encrypts table/index/log data; changing it triggers a background rewrite
      encodingKey: 'Your-Encoding-Key...',

      // Security key: protects encodingKey; rotate online via db.rotateEncryptionKey
      encryptionKey: 'Your-Secure-Encryption-Key...',

      // standard: critical table data, B-tree indexes, and log payloads
      // full: encrypts the entire engine files
      encryptionScope: EncryptionScope.standard,
    ),
    // Enable crash recovery logging (Write-Ahead Logging), enabled by default
    enableJournal: true,
    // Whether transactions force data to disk on commit; set false to reduce sync overhead
    persistRecoveryOnCommit: true,
  ),
);
```

**Изменение `encodingKey`**: задайте новое значение в `EncryptionConfig` и снова вызовите `open`. Движок обнаружит изменение и автоматически мигрирует данные в фоне — без действий со стороны приложения.

**Ротация `encryptionKey`** (периодическая смена по требованиям безопасности): без перезаписи данных; выполняется онлайн.

```dart
// If encryptionKey was never set explicitly, oldKey can be omitted
final result = await db.rotateEncryptionKey(newKey: 'new-secure-key');
// Or: await db.rotateEncryptionKey(oldKey: 'old-key', newKey: 'new-key');
if (result.hasErrors) {
  // Обработка ошибки (неверный oldKey, идёт миграция encodingKey и т.д.)
  return;
}
// Успех: конфигурация в памяти обновлена; передайте актуальный encryptionKey при следующем ToStore.open
```

### Шифрование уровня значений (ToCrypto)

Полное шифрование базы данных защищает все данные таблиц и индексов, но может повлиять на общую производительность. Если вам нужно защитить только несколько конфиденциальных значений, используйте вместо этого **ToCrypto**. Он отделен от базы данных, не требует экземпляра `db` и позволяет вашему приложению кодировать/декодировать значения перед записью или после чтения. Выходные данные — это Base64, который естественным образом помещается в столбцы JSON или TEXT.

- **`key`** (обязательно): `String` или `Uint8List`. Если он не 32-байтовый, для получения 32-байтового ключа используется SHA-256.
- **`type`** (необязательно): тип шифрования `ToCryptoType`, например `ToCryptoType.chacha20Poly1305` или `ToCryptoType.aes256Gcm`. По умолчанию `ToCryptoType.chacha20Poly1305`.
- **`aad`** (необязательно): дополнительные аутентифицированные данные типа `Uint8List`. Если они предоставлены во время кодирования, те же самые байты должны быть предоставлены и во время декодирования.

```dart
const key = 'my-secret-key';
// Encode: plaintext -> Base64 ciphertext (can be stored in DB or JSON)
final cipher = ToCrypto.encode('sensitive data', key: key);
// Decode when reading
final plain = ToCrypto.decode(cipher, key: key);

// Optional: bind contextual data with aad (must match during decode)
final aad = Uint8List.fromList(utf8.encode('users:id_number'));
final cipher2 = ToCrypto.encode('secret', key: key, aad: aad);
final plain2 = ToCrypto.decode(cipher2, key: key, aad: aad);
```


## <a id="advanced-config"></a>Объяснение расширенной конфигурации (DataStoreConfig)

> [!TIP]
> **Нулевая конфигурация**
> ToStore автоматически определяет платформу, характеристики производительности, доступную память и поведение ввода-вывода для оптимизации таких параметров, как параллелизм, размер сегмента и бюджет кэша. **В 99% распространенных бизнес-сценариев вам не нужно настраивать `DataStoreConfig` вручную.** Значения по умолчанию уже обеспечивают отличную производительность для текущей платформы.


| Параметр | По умолчанию | Цель и рекомендации |
| :--- | :--- | :--- |
| **`yieldDurationMs`** | **8 мс** | **Основная рекомендация.** Временной интервал, используемый при выполнении длительных задач. `8ms` хорошо сочетается с рендерингом со скоростью 120/60 кадров в секунду и помогает обеспечить плавность пользовательского интерфейса во время больших запросов или миграций. |
| **`maxQueryOffset`** | **10000** | **Защита запросов.** Когда `offset` превышает этот порог, возникает ошибка. Это предотвращает патологический ввод-вывод из-за глубокого смещения пагинации. |
| **`defaultQueryLimit`** | **1000** | **Защита ресурсов.** Применяется, когда в запросе не указан `limit`, что предотвращает случайную загрузку огромных наборов результатов и потенциальные проблемы OOM. |
| **`cacheMemoryBudgetMB`** | (авто) | **Детальное управление памятью.** Общий бюджет кэш-памяти. Движок использует его для автоматического восстановления LRU. |
| **`enableJournal`** | **правда** | **Самовосстановление после сбоев.** Если этот параметр включен, двигатель может автоматически восстанавливаться после сбоев или сбоев питания. |
| **`defaultRecoveryDurability`** | **`standard`** | **Гарантия восстановления при ответе.** Задает уровень самовосстановления перед возвратом результата операций записи:<br>• **`standard` (По умолчанию)**: **Защита от сбоев до ответа.** Защита от сбоев приложения, исключений и OOM.<br>• **`durable`**: **Защита от сбоев питания до ответа.** Принудительная запись на диск перед возвратом; полное восстановление даже при внезапном отключении питания.<br>• **`async`**: **Максимальная пропускная способность.** Возвращает ответ немедленно и сохраняет в фоне; для малых данных окно потери составляет лишь несколько миллисекунд после ответа. |
| **`defaultVectorReadConsistency`** | **`auto`** | **Согласованность векторного поиска по умолчанию**, если `consistency` не указан в `vectorSearch` / `matchVector`:<br>• **`auto` (по умолчанию)**: Баланс задержки и видимости — сразу после редких/небольших записей; при устойчивой высокой частоте или крупных пакетах приоритет пропускной способности поиска до фоновой синхронизации.<br>• **`strong`**: Всегда включает новейшие записи (может увеличить задержку при высокой нагрузке записи).<br>• **`eventual`**: Ищет только синхронизированные индексные данные для максимальной стабильной пропускной способности. |
| **`persistRecoveryOnCommit`** | **правда** | **Надежная гарантия долговечности.** Если этот параметр равен true, зафиксированные транзакции синхронизируются с физическим хранилищем. Если установлено значение false, очистка выполняется асинхронно в фоновом режиме для повышения скорости с небольшим риском потери небольшого количества данных в случае экстремальных сбоев. |
| **`ttlCleanupIntervalMs`** | **300000** | **Глобальный опрос TTL.** Фоновый интервал сканирования просроченных данных, когда механизм не простаивает. Более низкие значения удаляют устаревшие данные быстрее, но требуют больше накладных расходов. |
| **`kvCapacityConfig`** | **null** | **Ёмкость space KV.** Лимит FIFO/LRU для ключей пространства; не задавайте `sourceField`. См. [Вытеснение по ёмкости](#capacity-eviction). |
| **`globalKvCapacityConfig`** | **null** | **Ёмкость global KV.** Та же форма, что у `kvCapacityConfig`. |
| **`maxConcurrency`** | (авто) | **Управление параллелизмом вычислений.** Устанавливает максимальное количество параллельных рабочих процессов для интенсивных задач, таких как векторные вычисления и шифрование/дешифрование. Обычно лучше всего делать это автоматически. |

```dart
final db = await ToStore.open(
  config: DataStoreConfig(
    yieldDurationMs: 8, // Excellent for frontend UI smoothness; for servers, 50ms is often better
    defaultQueryLimit: 50, // Force a maximum result-set size
    enableJournal: true, // Ensure crash self-healing
    defaultRecoveryDurability: RecoveryDurability.standard, // Защита от сбоев до ответа
  ),
);
```

### <a id="platform-runtime"></a>Поддержка платформ и среды выполнения

Dart-реализация ToStore написана на чистом Dart без нативных бинарных зависимостей и настройки платформенных каналов — работает без конфигурации на Android, iOS, macOS, Windows, Linux, HarmonyOS, Dart-серверах и в Web (поддерживает JavaScript и WebAssembly / Wasm с постоянным хранением в IndexedDB).

### <a id="bundle-size"></a>Оптимизация размера (модули по требованию)

По умолчанию `ToStore.open()` и `ToStore.memory()` используют `ToStoreModules.all`, сразу включая структурированные таблицы, KV, векторный поиск, полнотекстовый поиск и нейросетевой разреженный поиск. Вместе векторный, текстовый и разреженный индексы добавляют всего около **1 ~ 1,3 МБ** (ориентир на одну ABI), поэтому большинству приложений достаточно конфигурации по умолчанию.

Если к размеру приложения предъявляются жесткие требования и часть поисковых возможностей не используется, передайте более компактный пресет `ToStoreModules` во **всех** точках вызова `ToStore.open()` / `ToStore.memory()` проекта. В Release-сборках на всех платформах (Android, iOS, macOS, Windows, Linux, HarmonyOS, Web) неактивные поисковые модули будут автоматически исключены из сборки:

| Пресет | Включенные возможности |
| :--- | :--- |
| `ToStoreModules.all` (по умолчанию) | Таблицы + KV + векторный + полнотекстовый + разреженный поиск |
| `ToStoreModules.core` | Только структурированные таблицы + KV (минимальный размер) |
| `ToStoreModules.vector` | Таблицы + KV + векторный поиск |
| `ToStoreModules.textSparse` | Таблицы + KV + полнотекстовый + разреженный поиск |
| `presetA + presetB` | Свободное объединение любых модулей через `+` |

```dart
// Только таблицы + KV (неиспользуемые модули поиска удаляются в Release-сборке)
final db = await ToStore.open(
  dbPath: appDbPath,
  modules: ToStoreModules.core,
);

// Или включайте и комбинируйте только нужное:
// modules: ToStoreModules.vector
// modules: ToStoreModules.textSparse
// modules: ToStoreModules.vector + ToStoreModules.textSparse
```

> **Примечание**: При попытке создать индекс, записать данные или выполнить поиск по отключенному векторному, текстовому или разреженному модулю ToStore немедленно выбросит понятное исключение `DbException` (`ResultType.devModuleNotEnabled`).

---

## <a id="performance"></a>Производительность и опыт

### Тесты

Ключевые результаты suite 100K и edge-валидации в масштабе миллиарда (3 раунда, standard durability, 2026-10-08):

| Metric | Result |
| :--- | :--- |
| Cold start | **~35 ms** (stable vs data scale) |
| PK Read (Hot Cache) | **4.5M ops/s** |
| Batch Insert | **588K ops/s** |
| Pagination (Hot Cache) | **579K ops/s** |
| ANN @ depth 1 (~91%) | **36K ops/s** |

Полные графики и все операции: **[Benchmarks](../../BENCHMARKS.md)**.

<p align="center">
  <img src="https://raw.githubusercontent.com/TowayWorld/.toway-assets/main/tostore/basic-demo.gif" alt="ToStore Basic Performance Demo" width="320" />
</p>

- **Базовая демонстрация производительности** (<a href="https://raw.githubusercontent.com/TowayWorld/.toway-assets/main/tostore/basic-demo.mp4" target="_blank" rel="noopener">basic-demo.mp4</a>): предварительный просмотр GIF может отображать не все. Пожалуйста, откройте видео для полной демонстрации. Даже на обычных мобильных устройствах запуск, подкачка и извлечение данных остаются стабильными и плавными, даже если набор данных превышает 100 миллионов записей.

<p align="center">
  <img src="https://raw.githubusercontent.com/TowayWorld/.toway-assets/main/tostore/disaster-recovery.gif" alt="ToStore Disaster Recovery Stress Test" width="320" />
</p>

- **Стресс-тест аварийного восстановления** (<a href="https://raw.githubusercontent.com/TowayWorld/.toway-assets/main/tostore/disaster-recovery.mp4" target="_blank" rel="noopener">disaster-recovery.mp4</a>): во время высокочастотной записи процесс намеренно прерывается снова и снова для имитации сбоев и сбоев питания. ToStore способен быстро восстановиться.


### Советы по опыту

- 📱 **Пример проекта**: каталог `example` содержит полное приложение Flutter.
- 🚀 **Производственные сборки**: упакуйте и протестируйте в режиме выпуска; производительность релиза выходит далеко за рамки режима отладки
- ✅ **Стандартные тесты**: основные возможности проверяются стандартизированными тестами.


Если ToStore вам поможет, поставьте нам ⭐️ — это один из лучших способов поддержать проект. Большое спасибо!

## <a id="contribute"></a>🤝 Вклад

ToStore — это постоянно развивающийся современный движок данных, и мы тепло приветствуем вклад сообщества.
Будь то исправление ошибок, улучшение документации, совершенствование архитектуры или предложение новых идей — вы можете участвовать через PR:

- 🔗 **Отправить PR**: [Pull Requests](https://github.com/TowayWorld/tostore/pulls)
- 📖 **Репозиторий**: [GitHub](https://github.com/TowayWorld/tostore)
- 📢 **Отчеты о проблемах**: [GitHub Issues](https://github.com/TowayWorld/tostore/issues)
- 💬 **Техническое обсуждение**: [GitHub Discussions](https://github.com/TowayWorld/tostore/discussions)

> Заинтересованы в наших open-source проектах? Мы рады совместному творчеству и сотрудничеству — посетите [Toway на GitHub](https://github.com/TowayWorld), чтобы связаться с нами.
